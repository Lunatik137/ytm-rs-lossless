package com.ytmrs.lossless.data

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.put
import okhttp3.FormBody
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.File
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.text.Normalizer
import java.util.concurrent.TimeUnit
import kotlin.math.abs

class LyricsEngine(
    private val http: OkHttpClient,
    private val ytm: YtmEngine? = null,
    private val cacheDir: File? = null,
    private val spotify: SpotifyEngine? = null
) {
    private val json = Json {
        ignoreUnknownKeys = true
        isLenient = true
    }

    private val fastHttp = http.newBuilder()
        .connectTimeout(4, TimeUnit.SECONDS)
        .readTimeout(6, TimeUnit.SECONDS)
        .build()

    private val bundleCache = LinkedHashMap<String, LyricsBundle>(32, 0.75f, true)
    private val translationCache = LinkedHashMap<String, Map<String, String>>(48, 0.75f, true)

    suspend fun fetch(track: TrackItem): LyricsResponse =
        fetchAll(track, AppSettings()).selected

    suspend fun fetchAll(
        track: TrackItem,
        settings: AppSettings,
        pinnedSource: LyricSourceId? = null
    ): LyricsBundle = withContext(Dispatchers.IO) {
        val cleanTitle = stripFeat(cleanTitleForSearch(track.title))
        val cleanArtist = track.artist.split(",", "&", "feat.", "ft.", " và ").firstOrNull()?.trim().orEmpty()
        if (cleanTitle.isBlank()) return@withContext LyricsBundle()

        val order = (settings.lyricsSourceOrder.distinct() + LyricSourceId.entries).distinct()
        val enabled = order.filter { it !in settings.disabledLyricsSources }.ifEmpty { order }
        val cacheKey = "${track.id}|${enabled.joinToString(",") { it.key }}"
        val cached = synchronized(bundleCache) { bundleCache[cacheKey] }
        val available = if (cached != null) {
            cached.available
        } else {
            val fetchedMap = coroutineScope {
                enabled.map { src ->
                    src to async {
                        withTimeoutOrNull(5500L) {
                            when (src) {
                                LyricSourceId.UNISON -> fetchUnison(track, cleanTitle, cleanArtist)
                                LyricSourceId.SPOTIFY -> fetchSpotify(track)
                                LyricSourceId.NETEASE -> fetchNetease(track, cleanTitle, cleanArtist)
                                LyricSourceId.LRCLIB -> fetchLrclib(track, cleanTitle, cleanArtist)
                                LyricSourceId.YOUTUBE -> fetchYoutube(track, cleanTitle, cleanArtist)
                            }
                        }
                    }
                }.mapNotNull { (src, job) ->
                    val resp = job.await()
                        ?.takeIf { it.lines.isNotEmpty() || !it.plain.isNullOrBlank() }
                        ?.let { if (it.sourceId == null) it.copy(sourceId = src) else it }
                    resp?.let { src to it }
                }.toMap()
            }
            val ordered = enabled.mapNotNull { fetchedMap[it] }
            if (ordered.isNotEmpty()) {
                synchronized(bundleCache) {
                    bundleCache[cacheKey] = LyricsBundle(selected = ordered.first(), available = ordered)
                    while (bundleCache.size > 32) bundleCache.remove(bundleCache.keys.first())
                }
            }
            ordered
        }

        if (available.isEmpty()) return@withContext LyricsBundle()
        val selected = pinnedSource?.let { pin -> available.firstOrNull { it.sourceId == pin } }
            ?: available.first()
        LyricsBundle(selected = selected, available = available)
    }

    private fun fetchUnison(track: TrackItem, cleanTitle: String, cleanArtist: String): LyricsResponse? {
        val durSec = track.effectiveDurationSec
        val url = buildString {
            append("https://unison.betterlyrics.org/lyrics?song=").append(enc(cleanTitle))
            if (!track.isSpotify && track.id.isNotBlank()) {
                append("&v=").append(enc(track.id))
            }
            if (cleanArtist.isNotBlank()) {
                append("&artist=").append(enc(cleanArtist))
            }
            if (durSec > 0) append("&duration=").append(durSec)
            if (!track.album.isNullOrBlank()) append("&album=").append(enc(track.album))
        }
        val obj = requestJsonObject(url) ?: return null
        val data = obj["data"]?.objOrNull ?: return null
        val format = data["format"]?.primOrNull?.contentOrNull?.lowercase().orEmpty()
        val raw = data["lyrics"]?.primOrNull?.contentOrNull?.takeIf { it.isNotBlank() } ?: return null
        val songDurMs = durSec * 1000L

        return when (format) {
            "ttml" -> {
                val parsed = parseTtml(raw, songDurMs)
                val wordSynced = parsed.any { it.words.size > 1 || (it.words.size == 1 && it.words[0].durMs > 0L) }
                LyricsResponse(
                    lines = parsed,
                    plain = parsed.filter { !it.instrumental }.joinToString("\n") { it.text }.takeIf { it.isNotBlank() },
                    source = if (wordSynced) "Unison · Word-Sync" else "Unison",
                    isWordSynced = wordSynced,
                    sourceId = LyricSourceId.UNISON
                )
            }
            "lrc" -> {
                val lines = LyricsParser.finalizeLines(LyricsParser.parseLrc(raw), songDurMs)
                LyricsResponse(
                    lines = lines,
                    plain = lines.filter { !it.instrumental }.joinToString("\n") { it.text }.takeIf { it.isNotBlank() },
                    source = "Unison",
                    isWordSynced = false,
                    sourceId = LyricSourceId.UNISON
                )
            }
            "plain" -> LyricsResponse(plain = raw, source = "Unison", sourceId = LyricSourceId.UNISON)
            else -> null
        }
    }

    private suspend fun fetchSpotify(track: TrackItem): LyricsResponse? {
        if (!track.isSpotify || spotify == null || !spotify.isSignedIn) return null
        return spotify.fetchTrackLyrics(track.spotifyTrackId, track.effectiveDurationSec * 1000L)
    }

    private fun fetchNetease(track: TrackItem, cleanTitle: String, cleanArtist: String): LyricsResponse? {
        val queries = listOf(
            listOf(cleanTitle, cleanArtist).filter { it.isNotBlank() }.joinToString(" "),
            if (cleanArtist.isNotBlank()) cleanTitle else ""
        ).filter { it.isNotBlank() }
        val wantTitle = norm(cleanTitle)
        val wantArtist = norm(cleanArtist)
        val wantDurMs = track.effectiveDurationSec * 1000L
        val triedIds = HashSet<String>()

        for ((qIdx, q) in queries.withIndex()) {
            val searchReq = Request.Builder()
                .url("https://music.163.com/api/cloudsearch/pc?s=${enc(q)}&type=1&limit=8")
                .header("Referer", "https://music.163.com")
                .header("User-Agent", "Mozilla/5.0")
                .build()
            val songs = runCatching {
                http.newCall(searchReq).execute().use { resp ->
                    if (!resp.isSuccessful) return@use emptyList()
                    val raw = resp.body?.string() ?: return@use emptyList()
                    json.parseToJsonElement(raw).objOrNull?.get("result")?.objOrNull?.get("songs")?.arrOrNull
                        ?.mapNotNull { it as? JsonObject }.orEmpty()
                }
            }.getOrElse { emptyList() }
            if (songs.isEmpty()) continue

            val ranked = songs.mapNotNull { s ->
                val id = s["id"]?.primOrNull?.contentOrNull ?: return@mapNotNull null
                if (id in triedIds) return@mapNotNull null
                val t = norm(s["name"]?.primOrNull?.contentOrNull.orEmpty())
                val arts = (s["ar"] ?: s["artists"])?.arrOrNull?.mapNotNull {
                    it.objOrNull?.get("name")?.primOrNull?.contentOrNull
                }.orEmpty().joinToString(" ")
                val dt = s["dt"]?.primOrNull?.contentOrNull?.toLongOrNull() ?: 0L
                val exactTitle = t == wantTitle
                val titleOk = exactTitle || (qIdx == 0 && (t.contains(wantTitle) || wantTitle.contains(t)))
                if (!titleOk) return@mapNotNull null
                val durDiff = if (wantDurMs > 0 && dt > 0) abs(wantDurMs - dt) else 0L
                if (durDiff > 15_000L) return@mapNotNull null
                val artistBonus = if (wantArtist.isBlank() || norm(arts).contains(wantArtist)) 1000L else 0L
                val titleBonus = if (exactTitle) 500L else 0L
                id to (artistBonus + titleBonus - durDiff)
            }.sortedByDescending { it.second }

            for ((songId, _) in ranked.take(3)) {
                triedIds.add(songId)
                fetchNeteaseLyric(songId, wantDurMs)?.let { return it }
            }
        }
        return null
    }

    private fun fetchNeteaseLyric(songId: String, wantDurMs: Long): LyricsResponse? {
        val lyrReq = Request.Builder()
            .url("https://music.163.com/api/song/lyric/v1?id=$songId&lv=-1&tv=-1&rv=-1&yv=-1")
            .header("Referer", "https://music.163.com")
            .header("User-Agent", "Mozilla/5.0")
            .build()
        val lyrJson = runCatching {
            http.newCall(lyrReq).execute().use { resp ->
                if (!resp.isSuccessful) return@use null
                json.parseToJsonElement(resp.body?.string() ?: return@use null).objOrNull
            }
        }.getOrNull() ?: return null

        val yrcRaw = lyrJson["yrc"]?.objOrNull?.get("lyric")?.primOrNull?.contentOrNull.orEmpty()
        val lrcRaw = lyrJson["lrc"]?.objOrNull?.get("lyric")?.primOrNull?.contentOrNull.orEmpty()
        val songDurMs = wantDurMs.takeIf { it > 0L } ?: 0L

        if (yrcRaw.isNotBlank()) {
            val yrcLines = LyricsParser.parseYrc(yrcRaw, songDurMs)
                .filter { it.instrumental || !isNeteaseCreditOrNotice(it.text) }
            if (yrcLines.any { !it.instrumental }) {
                return LyricsResponse(
                    lines = yrcLines,
                    plain = yrcLines.filter { !it.instrumental }.joinToString("\n") { it.text },
                    source = "NetEase · Word-Sync",
                    isWordSynced = true,
                    sourceId = LyricSourceId.NETEASE
                )
            }
        }
        if (lrcRaw.isNotBlank()) {
            val rawParsed = LyricsParser.parseLrc(lrcRaw).filter { !isNeteaseCreditOrNotice(it.text) }
            val lines = LyricsParser.finalizeLines(rawParsed, songDurMs)
            if (lines.any { !it.instrumental }) {
                return LyricsResponse(
                    lines = lines,
                    plain = lines.filter { !it.instrumental }.joinToString("\n") { it.text },
                    source = "NetEase",
                    isWordSynced = false,
                    sourceId = LyricSourceId.NETEASE
                )
            }
        }
        return null
    }

    internal fun isNeteaseCreditOrNotice(text: String): Boolean {
        val t = text.trim()
        if (t.isEmpty()) return true
        if (t.startsWith("{") && t.endsWith("}")) return true
        if (t.contains("纯音乐") || t.contains("无歌词") || t.contains("版权")) return true
        val creditPrefix = Regex(
            """^(?:作词|作曲|编曲|制作人|混音|母带|录音|监制|和声|吉他|贝斯|鼓|键盘|统筹|策划|出品|发行|词|曲|编|lyricist|composer|arranger|producer|mixed by|mastered by)\s*[:：]""",
            RegexOption.IGNORE_CASE
        )
        return creditPrefix.containsMatchIn(t)
    }

    private fun fetchLrclib(track: TrackItem, cleanTitle: String, cleanArtist: String): LyricsResponse? {
        val songDurMs = track.effectiveDurationSec * 1000L
        val baseGetUrl = buildString {
            append("https://lrclib.net/api/get?track_name=").append(enc(cleanTitle))
            if (cleanArtist.isNotBlank()) append("&artist_name=").append(enc(cleanArtist))
            if (track.effectiveDurationSec > 0) append("&duration=").append(track.effectiveDurationSec)
        }
        val getUrls = buildList {
            if (!track.album.isNullOrBlank()) add("$baseGetUrl&album_name=${enc(track.album)}")
            add(baseGetUrl)
        }
        for (getUrl in getUrls) {
            requestJsonObject(getUrl)?.let { obj ->
                val parsed = parseLrclibObject(obj, songDurMs)
                if (parsed.lines.isNotEmpty() || !parsed.plain.isNullOrBlank()) return parsed
            }
        }

        val wantTitle = norm(cleanTitle)
        val searchUrls = listOfNotNull(
            "https://lrclib.net/api/search?q=${enc(listOf(cleanTitle, cleanArtist).filter { it.isNotBlank() }.joinToString(" "))}",
            if (cleanArtist.isNotBlank()) "https://lrclib.net/api/search?track_name=${enc(cleanTitle)}" else null
        )
        for ((idx, searchUrl) in searchUrls.withIndex()) {
            val arr = requestJsonArray(searchUrl) ?: continue
            val list = arr.mapNotNull { it as? JsonObject }.filter { item ->
                val hasText = !item["syncedLyrics"]?.primOrNull?.contentOrNull.isNullOrBlank() ||
                    !item["plainLyrics"]?.primOrNull?.contentOrNull.isNullOrBlank()
                if (!hasText) return@filter false
                if (idx > 0) {
                    val t = norm(item["trackName"]?.primOrNull?.contentOrNull.orEmpty())
                    wantTitle.isNotEmpty() && t == wantTitle
                } else true
            }
            if (list.isEmpty()) continue
            val filtered = list.filter {
                val d = it["duration"]?.primOrNull?.contentOrNull?.toDoubleOrNull()?.times(1000)?.toLong() ?: 0L
                songDurMs <= 0L || d <= 0L || abs(d - songDurMs) <= 12_000L
            }
            val pool = filtered.ifEmpty { if (idx == 0) list else emptyList() }
            val best = pool.minByOrNull {
                val syncedMissing = if (it["syncedLyrics"]?.primOrNull?.contentOrNull.isNullOrBlank()) 1L else 0L
                val d = it["duration"]?.primOrNull?.contentOrNull?.toDoubleOrNull()?.times(1000)?.toLong() ?: 0L
                syncedMissing * 100_000L + if (songDurMs > 0L && d > 0L) abs(d - songDurMs) else 0L
            }
            if (best != null) {
                val parsed = parseLrclibObject(best, songDurMs)
                if (parsed.lines.isNotEmpty() || !parsed.plain.isNullOrBlank()) return parsed
            }
        }
        return null
    }

    private fun parseLrclibObject(obj: JsonObject, songDurMs: Long): LyricsResponse {
        val synced = obj["syncedLyrics"]?.primOrNull?.contentOrNull
        val plain = obj["plainLyrics"]?.primOrNull?.contentOrNull?.takeIf { it.isNotBlank() }
        val lines = if (!synced.isNullOrBlank()) LyricsParser.finalizeLines(LyricsParser.parseLrc(synced), songDurMs) else emptyList()
        return LyricsResponse(
            lines = lines,
            plain = plain ?: lines.filter { !it.instrumental }.takeIf { it.isNotEmpty() }?.joinToString("\n") { it.text },
            source = "LRCLIB",
            isWordSynced = false,
            sourceId = LyricSourceId.LRCLIB
        )
    }

    private suspend fun fetchYoutube(track: TrackItem, cleanTitle: String, cleanArtist: String): LyricsResponse? {
        val ytmEngine = ytm ?: return null
        val videoId = if (!track.isSpotify && track.id.isNotBlank()) {
            track.id
        } else {
            val query = listOf(cleanTitle, cleanArtist).filter { it.isNotBlank() }.joinToString(" ")
            if (query.isBlank()) return null
            val res = runCatching { ytmEngine.searchResults(query) }.getOrNull() ?: return null
            val wantTitle = norm(cleanTitle)
            val wantDur = track.effectiveDurationSec
            (res.tracks + res.videos).firstOrNull { item ->
                if (item.isSpotify || item.id.isBlank()) return@firstOrNull false
                val t = norm(stripFeat(cleanTitleForSearch(item.title)))
                val titleOk = wantTitle.isNotEmpty() && (t == wantTitle || t.contains(wantTitle) || wantTitle.contains(t))
                val durOk = wantDur <= 0 || item.effectiveDurationSec <= 0 || abs(item.effectiveDurationSec - wantDur) <= 15
                titleOk && durOk
            }?.id ?: return null
        }
        val plain = ytmEngine.fetchLyrics(videoId) ?: return null
        return LyricsResponse(
            plain = plain,
            source = "YouTube Music",
            isWordSynced = false,
            sourceId = LyricSourceId.YOUTUBE
        )
    }

    internal fun synthesizeWords(text: String, startMs: Long, endMs: Long): List<LyricWord> =
        LyricsParser.synthesizeWords(text, startMs, endMs)

    private fun finalizeLines(rawLines: List<LyricLine>, songDurMs: Long): List<LyricLine> =
        LyricsParser.finalizeLines(rawLines, songDurMs)

    private fun parseLrc(lrc: String): List<LyricLine> = LyricsParser.parseLrc(lrc)

    /** Parse NetEase `[lineStart,lineDur](wStart,wDur,0)word...` YRC format. */
    internal fun parseYrcForTest(raw: String, songDurMs: Long = 0L): List<LyricLine> = parseYrc(raw, songDurMs)

    private fun parseYrc(raw: String, songDurMs: Long): List<LyricLine> = LyricsParser.parseYrc(raw, songDurMs)

    /** Parse Apple-Music-style TTML with word-level `<span>` timings & duet agents (`v1`/`v2`). */
    internal fun parseTtmlForTest(xml: String, songDurMs: Long = 0L): List<LyricLine> = parseTtml(xml, songDurMs)

    private fun parseTtml(xml: String, songDurMs: Long): List<LyricLine> = LyricsParser.parseTtml(xml, songDurMs)

    private fun requestJsonObject(url: String): JsonObject? = runCatching {
        val req = Request.Builder()
            .url(url)
            .header("User-Agent", "ytm-rs-lossless-android/0.4.5")
            .build()
        http.newCall(req).execute().use { resp ->
            if (!resp.isSuccessful) return null
            val body = resp.body?.string() ?: return null
            json.parseToJsonElement(body).objOrNull
        }
    }.getOrNull()

    private fun requestJsonArray(url: String): JsonArray? = runCatching {
        val req = Request.Builder()
            .url(url)
            .header("User-Agent", "ytm-rs-lossless-android/0.4.5")
            .build()
        http.newCall(req).execute().use { resp ->
            if (!resp.isSuccessful) return null
            val body = resp.body?.string() ?: return null
            json.parseToJsonElement(body).arrOrNull
        }
    }.getOrNull()

    private fun cleanTitleForSearch(title: String): String =
        title
            .replace(Regex("""\s*\((?:Official|Music|Audio|Video|Lyric|Visualizer|MV).*?\)""", RegexOption.IGNORE_CASE), "")
            .replace(Regex("""\s*\[(?:Official|Audio|Video|Lyric|MV).*?\]""", RegexOption.IGNORE_CASE), "")
            .trim()

    private fun stripFeat(title: String): String =
        title.replace(Regex("""\s*[\(\[](?:feat\.?|ft\.?|featuring|with|cùng với)\b.*?[\)\]]""", RegexOption.IGNORE_CASE), "").trim()

    private fun norm(s: String): String =
        Normalizer.normalize(s, Normalizer.Form.NFD)
            .replace('đ', 'd').replace('Đ', 'D')
            .replace(Regex("""\p{Mn}+"""), "")
            .lowercase()
            .replace(Regex("""[^\p{L}\p{N}\s]"""), " ")
            .replace(Regex("""\s+"""), " ")
            .trim()

    suspend fun translateLines(
        lines: List<LyricLine>,
        targetLang: String,
        cacheKey: String = ""
    ): List<LyricLine> = withContext(Dispatchers.IO) {
        if (lines.isEmpty() || targetLang == "off") return@withContext lines
        val sungTexts = lines.filter { !it.instrumental && it.text.isNotBlank() }.map { it.text.trim() }
        if (sungTexts.isEmpty()) return@withContext lines
        val map = translateTextMap(sungTexts, targetLang, cacheKey)
        lines.map { line ->
            if (line.instrumental || line.text.isBlank()) line
            else {
                val tr = map[line.text.trim()]?.takeIf {
                    it.isNotBlank() && !it.equals(line.text.trim(), ignoreCase = true)
                }
                line.copy(translation = tr)
            }
        }
    }

    suspend fun translatePlain(
        plain: String,
        targetLang: String,
        cacheKey: String = ""
    ): String? = withContext(Dispatchers.IO) {
        if (plain.isBlank() || targetLang == "off") return@withContext null
        val rawLines = plain.lines()
        val nonEmpty = rawLines.map { it.trim() }.filter { it.isNotEmpty() && it != "♪" }
        if (nonEmpty.isEmpty()) return@withContext null
        val map = translateTextMap(nonEmpty, targetLang, "${cacheKey}_plain")
        if (map.isEmpty()) return@withContext null
        rawLines.joinToString("\n") { raw ->
            val t = raw.trim()
            if (t.isEmpty() || t == "♪") ""
            else map[t]?.takeIf { !it.equals(t, ignoreCase = true) }.orEmpty()
        }
    }

    private suspend fun translateTextMap(
        sourceLines: List<String>,
        targetLang: String,
        cacheKey: String
    ): Map<String, String> {
        val uniq = sourceLines.map { it.trim() }.filter { it.isNotEmpty() && it != "♪" }.distinct()
        if (uniq.isEmpty()) return emptyMap()

        val fullKey = if (cacheKey.isNotBlank()) "${cacheKey}_${targetLang}_${uniq.joinToString("\n").hashCode()}" else ""
        if (fullKey.isNotEmpty()) {
            synchronized(translationCache) { translationCache[fullKey] }?.let { return it }
            readDiskTranslationCache(fullKey)?.let { cached ->
                synchronized(translationCache) {
                    translationCache[fullKey] = cached
                    while (translationCache.size > 48) translationCache.remove(translationCache.keys.first())
                }
                return cached
            }
        }

        val out = LinkedHashMap<String, String>(uniq.size)

        // 1. Unison translate endpoint first (fast single request, matches PC src/translate.rs)
        val unisonRes = requestUnisonTranslate(uniq, targetLang)
        if (unisonRes != null && unisonRes.size == uniq.size) {
            for (i in uniq.indices) {
                val tr = unisonRes[i]?.trim()
                if (!tr.isNullOrEmpty() && !tr.equals(uniq[i], ignoreCase = true)) {
                    out[uniq[i]] = tr
                }
            }
        }

        // 2. Parallel Google Translate POST batches for any remaining lines
        val missing = uniq.filter { it !in out }
        if (missing.isNotEmpty()) {
            val ordered = missing.sortedBy { !hasNonLatin(it) }
            val batches = ordered.chunked(40)
            val results = coroutineScope {
                batches.map { batch ->
                    async { batch to requestGoogleTranslateBatch(batch, targetLang) }
                }.awaitAll()
            }
            for ((batch, translated) in results) {
                batch.forEachIndexed { idx, src ->
                    val tr = translated.getOrNull(idx)?.trim()
                    if (!tr.isNullOrEmpty() && !tr.equals(src, ignoreCase = true)) {
                        out[src] = tr
                    }
                }
            }
        }

        if (fullKey.isNotEmpty() && out.isNotEmpty()) {
            synchronized(translationCache) {
                translationCache[fullKey] = out
                while (translationCache.size > 48) translationCache.remove(translationCache.keys.first())
            }
            writeDiskTranslationCache(fullKey, out)
        }
        return out
    }

    private fun requestUnisonTranslate(lines: List<String>, targetLang: String): List<String?>? {
        val bodyJson = buildJsonObject {
            put("lines", buildJsonArray { lines.forEach { add(JsonPrimitive(it)) } })
            put("to", targetLang)
        }.toString()
        val req = Request.Builder()
            .url("https://unison.betterlyrics.org/translate")
            .post(bodyJson.toRequestBody("application/json; charset=utf-8".toMediaType()))
            .header("User-Agent", YtmEngine.VISIONOS_UA)
            .build()
        return runCatching {
            fastHttp.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) return@use null
                val raw = resp.body?.string() ?: return@use null
                val root = json.parseToJsonElement(raw).objOrNull ?: return@use null
                val rows = root["lines"]?.arrOrNull ?: return@use null
                if (rows.size != lines.size) return@use null
                rows.map { rowEl ->
                    val r = rowEl.objOrNull
                    val needed = r?.get("needsTranslation")?.primOrNull?.booleanOrNull ?: true
                    if (!needed) null
                    else r?.get("translation")?.primOrNull?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
                }
            }
        }.getOrNull()
    }

    private fun requestGoogleTranslateBatch(lines: List<String>, targetLang: String): List<String?> {
        if (lines.isEmpty()) return emptyList()
        val sep = "\n\n;\n\n"
        val joined = lines.joinToString(sep)
        val endpoints = listOf(
            "https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl=${enc(targetLang)}&dt=t",
            "https://clients5.google.com/translate_a/single?client=dict-chrome-ex&sl=auto&tl=${enc(targetLang)}&dt=t"
        )
        for (url in endpoints) {
            val full = callGoogleTranslatePost(url, joined) ?: continue
            val parts = splitBatchResponse(full, sep, lines.size)
            if (parts != null) return parts
            // Fallback with newline separator if Google merged the semicolon divider
            if (lines.size > 1) {
                val nlFull = callGoogleTranslatePost(url, lines.joinToString("\n"))
                if (nlFull != null) {
                    val nlParts = nlFull.split("\n").map { it.trim() }.filter { it.isNotEmpty() }
                    if (nlParts.size == lines.size) return nlParts
                }
            }
        }
        return List(lines.size) { null }
    }

    private fun callGoogleTranslatePost(url: String, text: String): String? {
        val req = Request.Builder()
            .url(url)
            .post(FormBody.Builder().add("q", text).build())
            .header("User-Agent", YtmEngine.VISIONOS_UA)
            .build()
        return runCatching {
            fastHttp.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) return@use null
                val raw = resp.body?.string() ?: return@use null
                val root = json.parseToJsonElement(raw).arrOrNull ?: return@use null
                val segments = root.firstOrNull()?.arrOrNull ?: return@use null
                segments.mapNotNull { seg ->
                    (seg as? JsonArray)?.firstOrNull()?.primOrNull?.contentOrNull
                }.joinToString("")
            }
        }.getOrNull()
    }

    private fun splitBatchResponse(text: String, sep: String, expectedCount: Int): List<String?>? {
        if (expectedCount == 1) return listOf(text.trim())
        val bySep = text.split(sep).map { it.trim() }
        if (bySep.size == expectedCount) return bySep
        val bySemi = text.split(';').map { it.trim() }.filter { it.isNotEmpty() }
        if (bySemi.size == expectedCount) return bySemi
        val byNl = text.lines().map { it.trim() }.filter { it.isNotEmpty() }
        if (byNl.size == expectedCount) return byNl
        return null
    }

    private fun hasNonLatin(s: String): Boolean = s.any { c ->
        c.isLetter() && c.code !in 0x0000..0x024F && c.code !in 0x1E00..0x1EFF
    }

    private fun diskTranslationFile(key: String): File? {
        val dir = cacheDir ?: return null
        val safe = key.map { if (it.isLetterOrDigit() || it == '-' || it == '_') it else '_' }.joinToString("")
        return File(File(dir, "lyrics_translations"), "$safe.json")
    }

    private fun readDiskTranslationCache(key: String): Map<String, String>? {
        val f = diskTranslationFile(key)?.takeIf { it.isFile } ?: return null
        return runCatching { json.decodeFromString<Map<String, String>>(f.readText()) }.getOrNull()
    }

    private fun writeDiskTranslationCache(key: String, map: Map<String, String>) {
        val f = diskTranslationFile(key) ?: return
        runCatching {
            f.parentFile?.mkdirs()
            f.writeText(json.encodeToString(map))
        }
    }

    private fun enc(s: String): String = URLEncoder.encode(s, StandardCharsets.UTF_8.toString())
}

object LyricsParser {
    private data class TtmlSpanFrame(
        val isBg: Boolean,
        val startMs: Long?,
        val endMs: Long?,
        val buf: StringBuilder = StringBuilder()
    )

    fun parseTtml(xml: String, songDurMs: Long): List<LyricLine> {
        val out = mutableListOf<LyricLine>()
        val pRegex = Regex("""<p\b([^>]*)>(.*?)</p>""", setOf(RegexOption.DOT_MATCHES_ALL, RegexOption.IGNORE_CASE))
        val tagRegex = Regex("""<(/?)([A-Za-z0-9:_-]+)([^>]*)>""", setOf(RegexOption.DOT_MATCHES_ALL))

        for (pMatch in pRegex.findAll(xml)) {
            val pAttrs = pMatch.groupValues[1]
            val pBody = pMatch.groupValues[2]
            val pStart = parseTtmlTimeMs(extractXmlAttr(pAttrs, "begin")) ?: 0L
            val pEnd = parseTtmlTimeMs(extractXmlAttr(pAttrs, "end")) ?: 0L
            val pAgent = extractXmlAttr(pAttrs, "agent")

            val pWords = mutableListOf<LyricWord>()
            val pPlainBuf = StringBuilder()
            val stack = ArrayDeque<TtmlSpanFrame>()
            var skipDepth = 0
            var cursor = 0

            fun appendTextSegment(rawSeg: String) {
                if (rawSeg.isEmpty() || skipDepth > 0) return
                val seg = decodeXmlEntities(rawSeg)
                val activeTimed = stack.lastOrNull { it.startMs != null }
                if (activeTimed != null) {
                    activeTimed.buf.append(seg)
                } else {
                    if (seg.any { it.isWhitespace() } && pWords.isNotEmpty()) {
                        val lastIdx = pWords.lastIndex
                        val last = pWords[lastIdx]
                        if (!last.text.endsWith(" ")) {
                            pWords[lastIdx] = last.copy(text = last.text + " ")
                        }
                    }
                    pPlainBuf.append(seg)
                }
            }

            for (m in tagRegex.findAll(pBody)) {
                if (m.range.first > cursor) {
                    appendTextSegment(pBody.substring(cursor, m.range.first))
                }
                cursor = m.range.last + 1

                val isClosing = m.groupValues[1] == "/"
                val tagLocal = m.groupValues[2].substringAfterLast(':').lowercase()
                val attrs = m.groupValues[3]
                val selfClosing = attrs.trimEnd().endsWith("/")

                if (tagLocal == "br") {
                    appendTextSegment(" ")
                    continue
                }
                if (tagLocal != "span") continue

                if (!isClosing) {
                    if (skipDepth > 0) {
                        if (!selfClosing) skipDepth++
                        continue
                    }
                    val role = extractXmlAttr(attrs, "role")
                    if (role.equals("x-translation", true) || role.equals("x-roman", true)) {
                        if (!selfClosing) skipDepth = 1
                        continue
                    }
                    val frameIsBg = role.equals("x-bg", true) || (stack.lastOrNull()?.isBg == true)
                    val ws = parseTtmlTimeMs(extractXmlAttr(attrs, "begin"))
                    val we = parseTtmlTimeMs(extractXmlAttr(attrs, "end"))
                    if (!selfClosing) {
                        stack.addLast(TtmlSpanFrame(isBg = frameIsBg, startMs = ws, endMs = we))
                    }
                } else {
                    if (skipDepth > 0) {
                        skipDepth--
                        continue
                    }
                    if (stack.isNotEmpty()) {
                        val popped = stack.removeLast()
                        val wTxt = popped.buf.toString()
                        val ws = popped.startMs
                        if (ws != null && wTxt.isNotEmpty()) {
                            val we = popped.endMs
                            val dur = if (we != null && we >= ws) we - ws else 250L
                            pWords.add(LyricWord(startMs = ws, durMs = dur, text = wTxt, isBg = popped.isBg))
                        } else if (wTxt.isNotEmpty()) {
                            pPlainBuf.append(wTxt)
                        }
                    }
                }
            }
            if (cursor < pBody.length) {
                appendTextSegment(pBody.substring(cursor))
            }

            val mainWords = pWords.filter { !it.isBg }
            val fullText = when {
                mainWords.isNotEmpty() -> mainWords.joinToString("") { it.text }.trim()
                pWords.isNotEmpty() -> pWords.joinToString("") { it.text }.trim()
                else -> pPlainBuf.toString().trim()
            }
            if (fullText.isNotBlank()) {
                val realStart = mainWords.firstOrNull()?.startMs?.takeIf { pStart == 0L }
                    ?: pWords.firstOrNull()?.startMs?.takeIf { pStart == 0L }
                    ?: pStart
                val realEnd = pEnd.takeIf { it > realStart }
                    ?: pWords.lastOrNull()?.let { it.startMs + it.durMs }
                    ?: 0L
                out.add(
                    LyricLine(
                        startMs = realStart,
                        endMs = realEnd,
                        text = fullText,
                        words = pWords,
                        agent = pAgent
                    )
                )
            }
        }
        return finalizeLines(out.sortedBy { it.startMs }, songDurMs)
    }

    private fun extractXmlAttr(attrs: String, localName: String): String? {
        val r = Regex("""(?:^|\s)(?:[A-Za-z0-9_-]+:)?$localName\s*=\s*(?:"([^"]*)"|'([^']*)')""", RegexOption.IGNORE_CASE)
        val m = r.find(attrs) ?: return null
        return (m.groupValues[1].ifEmpty { m.groupValues[2] }).let(::decodeXmlEntities)
    }

    private fun decodeXmlEntities(s: String): String =
        s.replace("&amp;", "&")
            .replace("&lt;", "<")
            .replace("&gt;", ">")
            .replace("&quot;", "\"")
            .replace("&apos;", "'")
            .replace("&#39;", "'")

    private fun parseTtmlTimeMs(raw: String?): Long? {
        if (raw.isNullOrBlank()) return null
        val t = raw.trim()
        if (t.endsWith("ms")) return t.removeSuffix("ms").toDoubleOrNull()?.toLong()
        if (t.endsWith("s")) return t.removeSuffix("s").toDoubleOrNull()?.times(1000.0)?.toLong()
        val parts = t.split(":")
        return when (parts.size) {
            1 -> parts[0].toDoubleOrNull()?.times(1000.0)?.toLong()
            2 -> {
                val m = parts[0].toLongOrNull() ?: return null
                val s = parts[1].toDoubleOrNull() ?: return null
                m * 60_000L + (s * 1000.0).toLong()
            }
            3 -> {
                val h = parts[0].toLongOrNull() ?: return null
                val m = parts[1].toLongOrNull() ?: return null
                val s = parts[2].toDoubleOrNull() ?: return null
                h * 3_600_000L + m * 60_000L + (s * 1000.0).toLong()
            }
            else -> null
        }
    }

    fun parseLrc(lrc: String): List<LyricLine> {
        val regex = Regex("""\[(\d{1,2}):(\d{2})(?:\.(\d{1,3}))?\]""")
        val out = mutableListOf<LyricLine>()
        for (rawLine in lrc.lines()) {
            val matches = regex.findAll(rawLine).toList()
            if (matches.isEmpty()) continue
            val text = rawLine.replace(regex, "").trim()
            if (text.isBlank()) continue
            for (m in matches) {
                val min = m.groupValues[1].toLongOrNull() ?: 0L
                val sec = m.groupValues[2].toLongOrNull() ?: 0L
                val fracRaw = m.groupValues[3]
                val msFrac = when (fracRaw.length) {
                    1 -> (fracRaw.toLongOrNull() ?: 0L) * 100L
                    2 -> (fracRaw.toLongOrNull() ?: 0L) * 10L
                    3 -> fracRaw.toLongOrNull() ?: 0L
                    else -> 0L
                }
                val startMs = (min * 60L + sec) * 1000L + msFrac
                out.add(LyricLine(startMs = startMs, text = text))
            }
        }
        return out.sortedBy { it.startMs }
    }

    fun parseYrc(raw: String, songDurMs: Long): List<LyricLine> {
        val out = mutableListOf<LyricLine>()
        val wordRegex = Regex("""\((\d+),(\d+),\d+\)([^(]*)""")
        for (lineRaw in raw.lines()) {
            val trimmed = lineRaw.trim()
            if (!trimmed.startsWith("[")) continue
            val closeIdx = trimmed.indexOf(']')
            if (closeIdx <= 1) continue
            val head = trimmed.substring(1, closeIdx)
            val body = trimmed.substring(closeIdx + 1)
            val comma = head.indexOf(',')
            if (comma <= 0) continue
            val startMs = head.substring(0, comma).toLongOrNull() ?: continue
            val durMs = head.substring(comma + 1).toLongOrNull()?.coerceAtLeast(0L) ?: continue
            if (startMs > 86_400_000L) continue

            val words = wordRegex.findAll(body).mapNotNull { m ->
                val ws = m.groupValues[1].toLongOrNull() ?: return@mapNotNull null
                val wd = m.groupValues[2].toLongOrNull() ?: 0L
                val wt = m.groupValues[3]
                if (wt.isEmpty()) null else LyricWord(startMs = ws, durMs = wd, text = wt)
            }.toList()
            val fullText = words.joinToString("") { it.text }.trim()
            if (fullText.isBlank()) continue
            out.add(
                LyricLine(
                    startMs = startMs,
                    endMs = startMs + durMs,
                    text = fullText,
                    words = words
                )
            )
        }
        return finalizeLines(out.sortedBy { it.startMs }, songDurMs)
    }

    fun finalizeLines(rawLines: List<LyricLine>, songDurMs: Long): List<LyricLine> {
        if (rawLines.isEmpty()) return emptyList()
        val withTiming = rawLines.mapIndexed { idx, line ->
            val nextStart = rawLines.getOrNull(idx + 1)?.startMs
            val effectiveEnd = when {
                line.endMs > line.startMs -> line.endMs
                nextStart != null && nextStart > line.startMs -> nextStart
                songDurMs > line.startMs -> songDurMs
                else -> line.startMs + 3600L
            }
            val words = if (line.words.isNotEmpty()) {
                line.words
            } else {
                synthesizeWords(line.text, line.startMs, effectiveEnd)
            }
            line.copy(endMs = effectiveEnd, words = words)
        }

        val out = ArrayList<LyricLine>(withTiming.size + 4)
        val firstStart = withTiming.first().startMs
        if (firstStart >= 3500L) {
            out.add(LyricLine(startMs = 0L, endMs = firstStart, instrumental = true))
        }
        for (i in withTiming.indices) {
            val cur = withTiming[i]
            out.add(cur)
            val next = withTiming.getOrNull(i + 1)
            if (next != null && next.startMs - cur.endMs > 5000L) {
                out.add(LyricLine(startMs = cur.endMs, endMs = next.startMs, instrumental = true))
            }
        }
        return out
    }

    fun synthesizeWords(text: String, startMs: Long, endMs: Long): List<LyricWord> {
        val tokens = text.split(Regex("(?<=\\s)")).filter { it.isNotEmpty() }
        if (tokens.isEmpty()) return emptyList()
        val activeSpan = (endMs - startMs).coerceAtLeast(350L).coerceAtMost(7500L)
        val totalChars = tokens.sumOf { it.trim().length.coerceAtLeast(1) }.coerceAtLeast(1)
        var cursor = startMs
        return tokens.map { tok ->
            val w = tok.trim().length.coerceAtLeast(1)
            val d = (activeSpan * w) / totalChars
            val word = LyricWord(startMs = cursor, durMs = d.coerceAtLeast(90L), text = tok)
            cursor += d
            word
        }
    }
}
