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
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import kotlinx.serialization.json.doubleOrNull
import okhttp3.FormBody
import okhttp3.RequestBody.Companion.asRequestBody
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
import kotlin.math.min
import kotlin.math.roundToLong

internal fun transcribeDownload(http: OkHttpClient, file: File, track: TrackItem?): JsonObject? = runCatching {
    val limit = if (track == null) 6L * 1024 * 1024 else 15500000L
    if (file.length() !in 1..limit) return null
    val ext = file.extension.lowercase()
    val mime = when (ext) {
        "mp3" -> "audio/mpeg"
        "m4a", "mp4" -> "audio/mp4"
        "flac" -> "audio/flac"
        "aac" -> "audio/aac"
        "webm" -> "audio/webm"
        "opus" -> "audio/ogg"
        else -> return null
    }
    val route = if (track == null) "podcast" else "lyrics"
    val body = okhttp3.MultipartBody.Builder().setType(okhttp3.MultipartBody.FORM).apply {
        if (track != null) {
            addFormDataPart("key", if (track.isSpotify) track.id else "yt:" + track.id)
            addFormDataPart("title", track.title)
            addFormDataPart("artist", track.artist)
        }
        addFormDataPart("file", "sample." + ext, file.asRequestBody(mime.toMediaType()))
    }.build()
    val request = Request.Builder().url(LyricsEngine.WORKER_BASE_URL + "/" + route + "/transcribe").post(body).build()
    http.newBuilder().readTimeout(40, TimeUnit.SECONDS).build().newCall(request).execute().use {
        if (!it.isSuccessful) return null
        Json.parseToJsonElement(it.body?.string() ?: return null).objOrNull
    }
}.getOrNull()

class LyricsEngine(
    private val http: OkHttpClient,
    private val ytm: YtmEngine? = null,
    private val cacheDir: File? = null,
    private val spotify: SpotifyEngine? = null,
    private val localAudio: (String) -> File? = { null }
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
    private val cloudLyricsCache = LinkedHashMap<String, List<LyricLine>>(64, 0.75f, true)

    companion object {
        const val WORKER_BASE_URL = "https://spotube-lyrics-worker.hoangphongbq123.workers.dev"
        private val SPECIAL_VERSION_MARKERS = listOf(
            "remix", "bootleg", "speed up", "sped up", "super sped up", "ultra sped up",
            "slowed", "super slowed", "ultra slowed", "mega slowed", "extra slowed", "extreme slowed",
            "reverb", "bass boosted", "nightcore", "live", "acoustic", "lofi", "lo fi",
            "cover", "mashup", "8d", "instrumental", "karaoke", "edm", "vinahouse",
            "parody", "nhac che", "nonstop"
        )
    }

    suspend fun fetch(track: TrackItem): LyricsResponse =
        fetchAll(track, AppSettings()).selected

    suspend fun fetchAll(
        track: TrackItem,
        settings: AppSettings,
        pinnedSource: LyricSourceId? = null,
        onSynced: ((LyricsResponse) -> Unit)? = null
    ): LyricsBundle = withContext(Dispatchers.IO) {
        val cleanTitle = stripFeat(cleanTitleForSearch(track.title))
        val cleanArtist = track.artist.split(",", "&", "feat.", "ft.", " và ").firstOrNull()?.trim().orEmpty()
        if (cleanTitle.isBlank()) return@withContext LyricsBundle()

        val order = (settings.lyricsSourceOrder.distinct() + LyricSourceId.entries).distinct()
        val enabled = order.filter { it !in settings.disabledLyricsSources }.ifEmpty { order }
        val cacheKey = settings.audioTranscription.toString() + "|" + "${track.id}|${enabled.joinToString(",") { it.key }}"
        val cached = synchronized(bundleCache) { bundleCache[cacheKey] }
        val available = if (cached != null) {
            cached.available
        } else {
            val fetchedMap = coroutineScope {
                val published = java.util.concurrent.atomic.AtomicBoolean(false)
                val baseMap = enabled.map { src ->
                    src to async {
                        val fetched = try { withTimeoutOrNull(4500L) {
                            when (src) {
                                LyricSourceId.UNISON -> fetchUnison(track, cleanTitle, cleanArtist)
                                LyricSourceId.SPOTIFY -> fetchSpotify(track)
                                LyricSourceId.NCT -> fetchNct(track, cleanTitle, cleanArtist)
                                LyricSourceId.NETEASE -> fetchNetease(track, cleanTitle, cleanArtist)
                                LyricSourceId.LRCLIB -> fetchLrclib(track, cleanTitle, cleanArtist)
                                LyricSourceId.YOUTUBE_CC -> fetchYoutubeCaptions(track, cleanTitle, cleanArtist)
                                LyricSourceId.CLOUD -> fetchCloudCachedLyrics(track)
                                LyricSourceId.YOUTUBE -> fetchYoutube(track, cleanTitle, cleanArtist)
                            }
                        } } catch (e: kotlinx.coroutines.CancellationException) {
                            throw e
                        } catch (_: Exception) { null }
                        fetched?.let { result ->
                            val response = result.copy(sourceId = result.sourceId ?: src)
                            if (onSynced != null && (pinnedSource == src ||
                                    (pinnedSource == null && response.source != "YouTube Captions")) &&
                                response.lines.count { !it.instrumental && it.startMs > 0 } >= 3 &&
                                !isSeverelyTruncated(response,track.effectiveDurationSec*1000L) &&
                                published.compareAndSet(false,true)) onSynced(response)
                            response
                        }
                    }
                }.mapNotNull { (src, job) ->
                    val resp = job.await()
                        ?.takeIf { it.lines.isNotEmpty() || !it.plain.isNullOrBlank() }
                        ?.let { if (it.sourceId == null) it.copy(sourceId = src) else it }
                    resp?.let { src to it }
                }.toMap().toMutableMap()

                val songDurMs = track.effectiveDurationSec * 1000L
                val hasGoodSynced = baseMap.values.any { resp ->
                    resp.lines.any { !it.instrumental && it.startMs > 0L } && !isSeverelyTruncated(resp, songDurMs)
                }
                if (!hasGoodSynced && LyricSourceId.LRCLIB in enabled) {
                    val retimed = withTimeoutOrNull(3000L) { fetchOriginalRetimed(track, cleanTitle, cleanArtist) }
                    if (retimed != null && retimed.lines.isNotEmpty()) {
                        baseMap[LyricSourceId.LRCLIB] = retimed
                    }
                }

                // If only ASR YouTube captions landed and CLOUD is enabled, try KV / Gemini polish once.
                val ccResp = baseMap[LyricSourceId.YOUTUBE_CC]
                val hasHumanText = baseMap.any { (id, value) ->
                    (id != LyricSourceId.YOUTUBE_CC || value.source == "YouTube Captions Manual") &&
                        (!value.plain.isNullOrBlank() || value.lines.any { !it.instrumental })
                }
                if (!hasHumanText && ccResp != null && ccResp.source == "YouTube Captions" && ccResp.lines.isNotEmpty() &&
                    LyricSourceId.CLOUD in enabled && LyricSourceId.CLOUD !in baseMap
                ) {
                    val polished = withTimeoutOrNull(14_000L) {
                        val key = if (!track.isSpotify && track.id.isNotBlank()) "yt:${track.id}" else track.id
                        polishYouTubeAsrLyrics(key, track.title, track.artist, ccResp.lines, songDurMs)
                    }
                    if (!polished.isNullOrEmpty()) {
                        val plain = polished.filter { !it.instrumental }.joinToString("\n") { it.text }
                        baseMap[LyricSourceId.CLOUD] = LyricsResponse(
                            lines = polished,
                            plain = plain.ifBlank { null },
                            source = "Cloud Lyrics",
                            isWordSynced = polished.any { it.words.size > 1 },
                            sourceId = LyricSourceId.CLOUD
                        )
                    }
                }
                if (!hasHumanText && settings.audioTranscription && LyricSourceId.CLOUD in enabled &&
                    baseMap.values.none { response -> response.lines.any { it.startMs > 0 } }) {
                    val raw = localAudio(track.id)?.let { transcribeDownload(http, it, track) }
                    raw?.let { parseWorkerLines(it, songDurMs) }?.let { lines ->
                        baseMap[LyricSourceId.CLOUD] = LyricsResponse(lines = lines, plain = lines.joinToString("\n") { it.text },
                            source = "Cloud ASR", isWordSynced = lines.any { it.words.size > 1 }, sourceId = LyricSourceId.CLOUD)
                    }
                }
                baseMap
            }
            val ordered = enabled.mapNotNull { fetchedMap[it] }
                .sortedByDescending { scoreResponse(it, track.effectiveDurationSec * 1000L) }.map { resp ->
                if (resp.lines.isEmpty() && !resp.plain.isNullOrBlank()) {
                    val synth = LyricsParser.synthesizePlainLines(resp.plain, track.effectiveDurationSec * 1000L)
                    if (synth.isNotEmpty()) resp.copy(lines = synth) else resp
                } else resp
            }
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
                if (!artistMatches(cleanArtist, obj["artistName"]?.primOrNull?.contentOrNull.orEmpty())) return@let
                val parsed = parseLrclibObject(obj, songDurMs)
                if (parsed.lines.isNotEmpty() || !parsed.plain.isNullOrBlank()) return parsed
            }
        }

        val wantTitle = norm(cleanTitle)
        val searchUrls = listOfNotNull(
            "https://lrclib.net/api/search?q=${enc(listOf(cleanTitle, cleanArtist).filter { it.isNotBlank() }.joinToString(" "))}",
            if (cleanArtist.isNotBlank()) "https://lrclib.net/api/search?track_name=${enc(cleanTitle)}" else null
        )
        for (searchUrl in searchUrls) {
            val arr = requestJsonArray(searchUrl) ?: continue
            val list = arr.mapNotNull { it as? JsonObject }.filter { item ->
                val hasText = !item["syncedLyrics"]?.primOrNull?.contentOrNull.isNullOrBlank() ||
                    !item["plainLyrics"]?.primOrNull?.contentOrNull.isNullOrBlank()
                if (!hasText) return@filter false
                val t = norm(stripFeat(item["trackName"]?.primOrNull?.contentOrNull.orEmpty()))
                wantTitle.isNotEmpty() && t == wantTitle &&
                    artistMatches(cleanArtist, item["artistName"]?.primOrNull?.contentOrNull.orEmpty())
            }
            if (list.isEmpty()) continue
            val filtered = list.filter {
                val d = it["duration"]?.primOrNull?.contentOrNull?.toDoubleOrNull()?.times(1000)?.toLong() ?: 0L
                songDurMs <= 0L || d <= 0L || abs(d - songDurMs) <= 12_000L
            }
            val best = filtered.minByOrNull {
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

    private suspend fun fetchYoutubeCaptions(track: TrackItem, cleanTitle: String, cleanArtist: String): LyricsResponse? {
        val ytmEngine = ytm ?: return null
        val songDurMs = track.effectiveDurationSec * 1000L
        val candidates = if (!track.isSpotify && track.id.isNotBlank()) {
            listOf(track.id)
        } else {
            val query = listOf(cleanTitle, cleanArtist).filter { it.isNotBlank() }.joinToString(" ")
            if (query.isBlank()) return null
            val res = runCatching { ytmEngine.searchResults(query) }.getOrNull() ?: return null
            val wantTitle = norm(cleanTitle)
            val wantDur = track.effectiveDurationSec
            (res.videos + res.tracks).filter { item ->
                if (item.isSpotify || item.id.isBlank()) return@filter false
                val t = norm(stripFeat(cleanTitleForSearch(item.title)))
                val titleOk = wantTitle.isNotEmpty() && (t == wantTitle || t.contains(wantTitle) || wantTitle.contains(t))
                val durOk = wantDur <= 0 || item.effectiveDurationSec <= 0 || abs(item.effectiveDurationSec - wantDur) <= 15
                titleOk && durOk && !hasLyricsVersionConflict(track.title, item.title)
            }.take(2).map { it.id }
        }
        for (vid in candidates) {
            val (lines, isManual) = ytmEngine.videoCaptions(vid, songDurMs)
            if (lines.any { !it.instrumental }) {
                val plain = lines.filter { !it.instrumental }.joinToString("\n") { it.text }
                return LyricsResponse(
                    lines = lines,
                    plain = plain.ifBlank { null },
                    source = if (isManual) "YouTube Captions Manual" else "YouTube Captions",
                    isWordSynced = false,
                    sourceId = LyricSourceId.YOUTUBE_CC
                )
            }
        }
        return null
    }

    private fun fetchNct(track: TrackItem, cleanTitle: String, cleanArtist: String): LyricsResponse? {
        val wantTitle = norm(cleanTitle)
        val wantArtist = norm(cleanArtist)
        val songDurMs = track.effectiveDurationSec * 1000L
        val queries = listOf(
            listOf(cleanTitle, cleanArtist).filter { it.isNotBlank() }.joinToString(" "),
            if (cleanArtist.isNotBlank()) cleanTitle else ""
        ).filter { it.isNotBlank() }
        val triedUrls = HashSet<String>()

        for ((qIdx, q) in queries.withIndex()) {
            val req = Request.Builder()
                .url("https://www.nhaccuatui.com/ajax/search?q=${enc(q)}")
                .header("User-Agent", "Mozilla/5.0")
                .header("Referer", "https://www.nhaccuatui.com/")
                .build()
            val songs = runCatching {
                fastHttp.newCall(req).execute().use { resp ->
                    if (!resp.isSuccessful) return@use emptyList()
                    val raw = resp.body?.string() ?: return@use emptyList()
                    json.parseToJsonElement(raw).objOrNull?.get("data")?.objOrNull?.get("song")?.arrOrNull
                        ?.mapNotNull { it as? JsonObject }.orEmpty()
                }
            }.getOrElse { emptyList() }
            if (songs.isEmpty()) continue

            val ranked = songs.mapNotNull { item ->
                val urlStr = item["url"]?.primOrNull?.contentOrNull ?: return@mapNotNull null
                if (!urlStr.startsWith("https://www.nhaccuatui.com/bai-hat/") || urlStr in triedUrls) return@mapNotNull null
                val rawName = item["name"]?.primOrNull?.contentOrNull.orEmpty()
                val t = norm(stripFeat(cleanTitleForSearch(rawName)))
                val titleOk = wantTitle.isNotEmpty() && (t == wantTitle || (qIdx == 0 && (t.contains(wantTitle) || wantTitle.contains(t))))
                if (!titleOk || hasLyricsVersionConflict(track.title, rawName)) return@mapNotNull null
                val singer = norm(item["singer"]?.primOrNull?.contentOrNull.orEmpty())
                val slug = norm(urlStr)
                val artistHit = wantArtist.isEmpty() || singer.contains(wantArtist) || slug.contains(wantArtist)
                val distinctiveTitle = cleanTitle.split(Regex("""\s+""")).filter { it.isNotBlank() }.size >= 4
                if (!artistHit && !(t == wantTitle && distinctiveTitle)) return@mapNotNull null
                val score = (if (t == wantTitle) 100 else 50) + (if (artistHit) 60 else 0)
                urlStr to score
            }.sortedByDescending { it.second }

            for ((songUrl, _) in ranked.take(2)) {
                triedUrls.add(songUrl)
                val html = runCatching {
                    fastHttp.newCall(Request.Builder().url(songUrl).header("User-Agent", "Mozilla/5.0").build()).execute().use { resp ->
                        if (!resp.isSuccessful) return@use null
                        resp.body?.string()
                    }
                }.getOrNull() ?: continue
                val lrcUrl = extractNctLrcUrl(html) ?: continue
                val lrcBytes = runCatching {
                    fastHttp.newCall(Request.Builder().url(lrcUrl).header("User-Agent", "Mozilla/5.0").build()).execute().use { resp ->
                        if (!resp.isSuccessful) return@use null
                        resp.body?.bytes()
                    }
                }.getOrNull() ?: continue
                val decoded = LyricsParser.decodeNctLrc(lrcBytes) ?: continue
                val parsed = LyricsParser.parseLrc(decoded)
                if (parsed.size < 4) continue
                if (songDurMs > 0L && (parsed.lastOrNull()?.startMs ?: 0L) > songDurMs + 10_000L) continue
                val lines = LyricsParser.finalizeLines(parsed, songDurMs)
                if (lines.any { !it.instrumental }) {
                    val plain = lines.filter { !it.instrumental }.joinToString("\n") { it.text }
                    return LyricsResponse(
                        lines = lines,
                        plain = plain.ifBlank { null },
                        source = "NCT",
                        isWordSynced = false,
                        sourceId = LyricSourceId.NCT
                    )
                }
            }
        }
        return null
    }

    internal fun extractNctLrcUrl(html: String): String? {
        val normalized = html.replace("\\/", "/")
        return Regex("""https://lyric\.nct\.vn/[^"'\s<>]+\.lrc""", RegexOption.IGNORE_CASE)
            .find(normalized)?.value
    }

    private fun fetchCloudCachedLyrics(track: TrackItem): LyricsResponse? {
        val key = if (!track.isSpotify && track.id.isNotBlank()) "yt:${track.id}" else track.id
        if (key.isBlank()) return null
        val songDurMs = track.effectiveDurationSec * 1000L
        val cachedMem = synchronized(cloudLyricsCache) { cloudLyricsCache[key] }
        val lines = cachedMem ?: run {
            val encoded = enc(key).replace("+", "%20")
            val req = Request.Builder()
                .url("$WORKER_BASE_URL/lyrics/$encoded")
                .header("User-Agent", "Spotube/Android")
                .build()
            val parsed = runCatching {
                fastHttp.newCall(req).execute().use { resp ->
                    if (!resp.isSuccessful) return@use null
                    val raw = resp.body?.string() ?: return@use null
                    val root = json.parseToJsonElement(raw).objOrNull ?: return@use null
                    parseWorkerLines(root, songDurMs)
                }
            }.getOrNull() ?: return null
            synchronized(cloudLyricsCache) {
                cloudLyricsCache[key] = parsed
                while (cloudLyricsCache.size > 64) cloudLyricsCache.remove(cloudLyricsCache.keys.first())
            }
            parsed
        }
        if (lines.isEmpty()) return null
        return LyricsResponse(
            lines = lines,
            plain = lines.filter { !it.instrumental }.joinToString("\n") { it.text }.ifBlank { null },
            source = "Cloud Lyrics",
            isWordSynced = lines.any { it.words.size > 1 },
            sourceId = LyricSourceId.CLOUD
        )
    }

    internal fun polishYouTubeAsrLyrics(
        key: String,
        title: String,
        artist: String,
        lines: List<LyricLine>,
        songDurMs: Long
    ): List<LyricLine>? {
        val vocalLines = lines.filter { !it.instrumental && it.text.isNotBlank() }
        if (key.isBlank() || vocalLines.isEmpty() || vocalLines.size > 300) return null
        synchronized(cloudLyricsCache) { cloudLyricsCache[key] }?.let { return it }

        val payload = buildJsonObject {
            put("key", key)
            put("title", title)
            put("artist", artist)
            put("lines", buildJsonArray {
                vocalLines.forEach { line ->
                    add(buildJsonObject {
                        put("startMs", line.startMs)
                        put("endMs", line.endMs)
                        put("text", line.text)
                        put("words", buildJsonArray {
                            line.words.forEach { w ->
                                add(buildJsonObject {
                                    put("startMs", w.startMs)
                                    put("durMs", w.durMs)
                                    put("text", w.text)
                                })
                            }
                        })
                    })
                }
            })
        }.toString()

        val req = Request.Builder()
            .url("$WORKER_BASE_URL/lyrics/polish")
            .post(payload.toRequestBody("application/json; charset=utf-8".toMediaType()))
            .header("User-Agent", "Spotube/Android")
            .build()
        val parsed = runCatching {
            http.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) return@use null
                val raw = resp.body?.string() ?: return@use null
                val root = json.parseToJsonElement(raw).objOrNull ?: return@use null
                parseWorkerLines(root, songDurMs)
            }
        }.getOrNull() ?: return null
        synchronized(cloudLyricsCache) {
            cloudLyricsCache[key] = parsed
            while (cloudLyricsCache.size > 64) cloudLyricsCache.remove(cloudLyricsCache.keys.first())
        }
        return parsed
    }

    private fun parseWorkerLines(root: JsonObject, songDurMs: Long): List<LyricLine>? {
        val rawLines = root["lines"]?.arrOrNull?.mapNotNull { el ->
            val item = el.objOrNull ?: return@mapNotNull null
            val text = item["text"]?.primOrNull?.contentOrNull?.trim().orEmpty()
            if (text.isEmpty()) return@mapNotNull null
            val startMs = item["startMs"]?.primOrNull?.longOrNull ?: 0L
            val endMs = maxOf(startMs + 300L, item["endMs"]?.primOrNull?.longOrNull ?: (startMs + 1000L))
            val words = item["words"]?.arrOrNull?.mapNotNull { wel ->
                val w = wel.objOrNull ?: return@mapNotNull null
                val wt = w["text"]?.primOrNull?.contentOrNull?.trim().orEmpty()
                if (wt.isEmpty()) return@mapNotNull null
                val ws = w["startMs"]?.primOrNull?.longOrNull ?: startMs
                val wd = (w["durMs"]?.primOrNull?.longOrNull ?: 120L).coerceAtLeast(1L)
                LyricWord(startMs = ws, durMs = wd, text = wt)
            }.orEmpty()
            LyricLine(startMs = startMs, endMs = endMs, text = text, words = words)
        }.orEmpty()
        if (rawLines.isEmpty()) return null
        return LyricsParser.finalizeLines(rawLines, songDurMs)
    }

    private fun fetchOriginalRetimed(track: TrackItem, cleanTitle: String, cleanArtist: String): LyricsResponse? {
        val editDurSec = track.effectiveDurationSec.toDouble()
        if (editDurSec < 30.0 || cleanArtist.isBlank()) return null
        val (origTitle, edit) = LyricsSpeedEdit.parseOriginalTitle(cleanTitle) ?: return null
        val query = listOf(origTitle, cleanArtist).filter { it.isNotBlank() }.joinToString(" ")
        if (query.isBlank()) return null
        val arr = requestJsonArray("https://lrclib.net/api/search?q=${enc(query)}") ?: return null

        val wantTitle = norm(origTitle)
        data class Cand(val durSec: Double, val lines: List<LyricLine>, val plain: String)
        val cands = mutableListOf<Cand>()
        for (el in arr) {
            val item = el as? JsonObject ?: continue
            if (item["instrumental"]?.primOrNull?.booleanOrNull == true) continue
            val synced = item["syncedLyrics"]?.primOrNull?.contentOrNull?.takeIf { it.isNotBlank() } ?: continue
            val candTitle = norm(item["trackName"]?.primOrNull?.contentOrNull.orEmpty())
            if (candTitle != wantTitle) continue
            if (!artistMatches(cleanArtist,item["artistName"]?.primOrNull?.contentOrNull.orEmpty())) continue
            val origDurSec = item["duration"]?.primOrNull?.doubleOrNull ?: continue
            if (origDurSec < 30.0 || edit.ratio(editDurSec, origDurSec) == null) continue
            val origDurMs = (origDurSec * 1000.0).roundToLong()
            val finalized = LyricsParser.finalizeLines(LyricsParser.parseLrc(synced), origDurMs)
            if (finalized.none { !it.instrumental }) continue
            val plain = finalized.filter { !it.instrumental }.joinToString("\n") { it.text }
            val probe = LyricsResponse(lines = finalized, plain = plain, source = "Original · Retimed", sourceId = LyricSourceId.LRCLIB)
            if (isSeverelyTruncated(probe, origDurMs)) continue
            cands.add(Cand(origDurSec, finalized, plain))
        }
        if (cands.isEmpty()) return null
        val bestCenter = cands.asReversed().maxByOrNull { a ->
            cands.count { abs(it.durSec - a.durSec) <= 1.0 }
        }?.durSec ?: cands.first().durSec
        val chosen = cands.firstOrNull { abs(it.durSec - bestCenter) <= 1.0 } ?: cands.first()
        val ratio = edit.ratio(editDurSec, chosen.durSec) ?: return null
        val scaled = LyricsSpeedEdit.scaleLines(chosen.lines, ratio)
        return LyricsResponse(
            lines = scaled,
            plain = chosen.plain,
            source = "Original · Retimed",
            isWordSynced = false,
            sourceId = LyricSourceId.LRCLIB
        )
    }

    internal fun artistMatches(expected: String, candidate: String): Boolean {
        val key = norm(expected)
        if (key.isBlank()) return true
        return norm(candidate) == key || candidate.split(",", ";", "&", "、", " feat. ", " ft. ", " x ", ignoreCase=true)
            .any { norm(it) == key }
    }

    internal fun scoreResponse(resp: LyricsResponse, songDurMs: Long = 0L): Int {
        val vocalLines = resp.lines.filter { !it.instrumental }
        val tier = when {
            resp.isWordSynced && vocalLines.isNotEmpty() -> 300
            vocalLines.any { it.startMs > 0L } -> when (resp.source) {
                "YouTube Captions Manual" -> 250
                  "YouTube Captions" -> 70
                else -> 200
            }
            else -> 100
        }
        val bias = when {
            resp.source?.startsWith("Unison") == true -> 30
            resp.source == "Spotify" -> 25
            resp.source == "NCT" -> 22
            resp.source == "Cloud Lyrics" -> 28
            resp.source?.startsWith("NetEase") == true -> 20
            resp.source == "YouTube Music" -> 40
            resp.source?.startsWith("YouTube Captions") == true -> 15
            resp.source == "Original · Retimed" -> 8
            else -> 10
        }
        val penalty = if (isSeverelyTruncated(resp, songDurMs)) 300 else 0
        return tier + bias - penalty
    }

    internal fun isSeverelyTruncated(resp: LyricsResponse, songDurMs: Long): Boolean {
        if (songDurMs < 75_000L) return false
        val vocalLines = resp.lines.filter { !it.instrumental }
        if (vocalLines.size < 3 || vocalLines.none { it.startMs > 0L }) return false
        val lastStart = vocalLines.lastOrNull()?.startMs ?: return false
        val coverage = lastStart.toDouble() / songDurMs.toDouble()
        return (vocalLines.size < 16 && coverage < 0.55) || coverage < 0.48
    }

    private fun hasLyricsVersionConflict(lhs: String, rhs: String): Boolean {
        val a = " ${norm(lhs)} "
        val b = " ${norm(rhs)} "
        return SPECIAL_VERSION_MARKERS.any { marker ->
            val needle = " $marker "
            a.contains(needle) != b.contains(needle)
        }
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
            val wordCount = line.text.split(Regex("""\s+""")).count { it.isNotBlank() }.coerceAtLeast(1)
            val charCount = line.text.length.coerceAtLeast(1)
            val estimatedVocalMs = (wordCount * 380L + charCount * 45L).coerceIn(1_400L, 6_200L)
            val hasExplicitEnd = line.endMs > line.startMs
            val effectiveEnd: Long
            val wordSweepEnd: Long
            if (hasExplicitEnd) {
                effectiveEnd = line.endMs
                wordSweepEnd = line.endMs
            } else if (nextStart != null && nextStart > line.startMs) {
                val gap = nextStart - line.startMs
                if (gap > estimatedVocalMs + 5_000L) {
                    effectiveEnd = line.startMs + estimatedVocalMs
                    wordSweepEnd = effectiveEnd
                } else {
                    effectiveEnd = nextStart
                    val pacedSpan = minOf(estimatedVocalMs, maxOf((gap * 0.86).roundToLong(), minOf(gap, 800L)))
                    wordSweepEnd = minOf(nextStart, line.startMs + pacedSpan)
                }
            } else if (songDurMs > line.startMs) {
                effectiveEnd = minOf(songDurMs, line.startMs + estimatedVocalMs)
                wordSweepEnd = effectiveEnd
            } else {
                effectiveEnd = line.startMs + estimatedVocalMs
                wordSweepEnd = effectiveEnd
            }
            val words = if (line.words.isNotEmpty()) {
                line.words
            } else {
                synthesizeWords(line.text, line.startMs, wordSweepEnd)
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

    /** Decode NhacCuaTui LRC payload (plain text or hex-encoded RC4 with key `"Lyr1cjust4nct"`). */
    fun decodeNctLrc(data: ByteArray): String? {
        if (data.isEmpty()) return null
        val raw = data.toString(Charsets.UTF_8)
        val trimmed = raw.trim()
        if (trimmed.contains('[') && trimmed.contains(']')) return trimmed
        val hex = trimmed.filterNot { it.isWhitespace() }
        if (hex.length < 8 || hex.length % 2 != 0) return null
        val bytes = ByteArray(hex.length / 2)
        for (i in bytes.indices) {
            val hi = hex[i * 2].digitToIntOrNull(16) ?: return null
            val lo = hex[i * 2 + 1].digitToIntOrNull(16) ?: return null
            bytes[i] = ((hi shl 4) or lo).toByte()
        }
        val key = "Lyr1cjust4nct".toByteArray(Charsets.UTF_8)
        val s = IntArray(256) { it }
        var j = 0
        for (i in 0 until 256) {
            j = (j + s[i] + (key[i % key.size].toInt() and 0xFF)) and 0xFF
            val tmp = s[i]; s[i] = s[j]; s[j] = tmp
        }
        val out = ByteArray(bytes.size)
        var i = 0
        j = 0
        for (k in bytes.indices) {
            i = (i + 1) and 0xFF
            j = (j + s[i]) and 0xFF
            val tmp = s[i]; s[i] = s[j]; s[j] = tmp
            val t = (s[i] + s[j]) and 0xFF
            out[k] = ((bytes[k].toInt() and 0xFF) xor s[t]).toByte()
        }
        return out.toString(Charsets.UTF_8)
    }

    /** Distribute plain (unsynced) lyrics cleanly across track duration, skipping source footer lines. */
    fun synthesizePlainLines(plain: String, songDurMs: Long): List<LyricLine> {
        val rows = plain.replace("\r\n", "\n").replace('\r', '\n').split('\n')
        data class Entry(val text: String, val weight: Double, val gapBefore: Double)
        val entries = mutableListOf<Entry>()
        var pendingGap = 0.0
        for (raw in rows) {
            val t = raw.trim()
            if (t.isEmpty()) {
                if (entries.isNotEmpty()) pendingGap = min(pendingGap + 18.0, 36.0)
                continue
            }
            val lower = t.lowercase()
            if (lower.startsWith("nguồn:") || lower.startsWith("source:")) continue
            val weight = 12.0 + min(t.length, 50).toDouble()
            entries.add(Entry(t, weight, pendingGap))
            pendingGap = 0.0
        }
        if (entries.isEmpty()) return emptyList()

        val effectiveDurMs = if (songDurMs > 10_000L) songDurMs else maxOf(120_000L, entries.size * 3_500L)
        val introMs = if (effectiveDurMs > 25_000L) minOf(8_000L, effectiveDurMs / 18L) else 0L
        val outroMs = if (effectiveDurMs > 25_000L) effectiveDurMs - minOf(6_000L, effectiveDurMs / 24L) else effectiveDurMs
        val spanMs = maxOf(entries.size * 1_000L, outroMs - introMs)
        val totalWeight = entries.sumOf { it.weight + it.gapBefore }.coerceAtLeast(1.0)

        var cursor = 0.0
        val built = ArrayList<LyricLine>(entries.size)
        for (item in entries) {
            cursor += item.gapBefore
            val startMs = introMs + ((spanMs * (cursor / totalWeight)).roundToLong())
            cursor += item.weight
            val endMs = maxOf(startMs + 600L, introMs + ((spanMs * (cursor / totalWeight)).roundToLong()))
            built.add(LyricLine(startMs = startMs, endMs = minOf(endMs, effectiveDurMs), text = item.text))
        }
        return finalizeLines(built, effectiveDurMs)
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

enum class LyricsSpeedEdit {
    SLOWED,
    SPED_UP;

    fun ratio(editDurationSec: Double, originalDurationSec: Double): Double? {
        if (editDurationSec <= 0.0 || originalDurationSec <= 0.0) return null
        val r = editDurationSec / originalDurationSec
        val ok = if (this == SLOWED) r in 1.02..2.2 else r in 0.45..0.98
        return if (ok) r else null
    }

    companion object {
        private val BRACKETS = listOf(
            '(' to ')', '[' to ']', '{' to '}', '<' to '>',
            '（' to '）', '［' to '］', '｛' to '｝', '＜' to '＞',
            '【' to '】', '「' to '」', '『' to '』'
        )

        fun fromMarker(raw: String): LyricsSpeedEdit? {
            var marker = Normalizer.normalize(raw, Normalizer.Form.NFD)
                .replace(Regex("""\p{Mn}+"""), "")
                .replace('-', ' ').replace('_', ' ')
                .lowercase()
                .split(Regex("""\s+""")).filter { it.isNotEmpty() }.joinToString(" ")
            for (sep in listOf(" + ", "+", " & ", " and ")) {
                val idx = marker.indexOf(sep)
                if (idx >= 0) {
                    val tail = marker.substring(idx + sep.length).trim()
                    if (tail == "reverb" || tail == "bass boosted") {
                        marker = marker.substring(0, idx).trim()
                        break
                    }
                }
            }
            return when (marker) {
                "slowed down", "slowed", "super slowed", "ultra slowed", "mega slowed",
                "extra slowed", "extreme slowed", "daycore" -> SLOWED
                "sped up", "speed up", "super sped up", "ultra sped up", "nightcore" -> SPED_UP
                else -> null
            }
        }

        fun parseOriginalTitle(title: String): Pair<String, LyricsSpeedEdit>? {
            for (i in title.indices) {
                val pair = BRACKETS.firstOrNull { it.first == title[i] } ?: continue
                val closeIdx = title.indexOf(pair.second, i + 1)
                if (closeIdx > i) {
                    val edit = fromMarker(title.substring(i + 1, closeIdx)) ?: continue
                    val before = title.substring(0, i).trim()
                    val after = title.substring(closeIdx + 1).trim()
                    val orig = listOf(before, after).filter { it.isNotEmpty() }.joinToString(" ")
                    if (orig.isNotEmpty()) return orig to edit
                }
            }
            for (dash in listOf(" - ", " – ", " — ", "-", "–", "—")) {
                val idx = title.indexOf(dash)
                if (idx > 0) {
                    val lead = title.substring(0, idx).trim()
                    val tail = title.substring(idx + dash.length).trim()
                    if (lead.isNotEmpty() && tail.isNotEmpty()) {
                        fromMarker(lead)?.let { return tail to it }
                        fromMarker(tail)?.let { return lead to it }
                    }
                }
            }
            return null
        }

        fun scaleLines(lines: List<LyricLine>, ratio: Double): List<LyricLine> {
            fun sc(ms: Long): Long = (ms.toDouble() * ratio).roundToLong()
            return lines.map { line ->
                val st = sc(line.startMs).coerceAtLeast(0L)
                val en = maxOf(st + 1L, sc(line.endMs))
                val ws = line.words.map { w ->
                    w.copy(startMs = sc(w.startMs).coerceAtLeast(0L), durMs = maxOf(1L, sc(w.durMs)))
                }
                line.copy(startMs = st, endMs = en, words = ws)
            }
        }
    }
}
