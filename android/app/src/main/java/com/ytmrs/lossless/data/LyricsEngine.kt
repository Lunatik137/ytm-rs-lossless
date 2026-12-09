package com.ytmrs.lossless.data

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.OkHttpClient
import okhttp3.Request
import org.xmlpull.v1.XmlPullParser
import org.xmlpull.v1.XmlPullParserFactory
import java.io.StringReader
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.text.Normalizer
import kotlin.math.abs

class LyricsEngine(private val http: OkHttpClient) {
    private val json = Json {
        ignoreUnknownKeys = true
        isLenient = true
    }

    suspend fun fetch(track: TrackItem): LyricsResponse = withContext(Dispatchers.IO) {
        val cleanTitle = stripFeat(cleanTitleForSearch(track.title))
        val cleanArtist = track.artist.split(",", "&", "feat.", "ft.", " và ").firstOrNull()?.trim().orEmpty()
        if (cleanTitle.isBlank()) return@withContext LyricsResponse()

        coroutineScope {
            val unisonJob = async { withTimeoutOrNull(4500L) { fetchUnison(track, cleanTitle, cleanArtist) } }
            val neteaseJob = async { withTimeoutOrNull(4500L) { fetchNetease(track, cleanTitle, cleanArtist) } }
            val lrclibJob = async { withTimeoutOrNull(4500L) { fetchLrclib(track, cleanTitle, cleanArtist) } }

            val candidates = listOfNotNull(
                unisonJob.await(),
                neteaseJob.await(),
                lrclibJob.await()
            ).filter { it.lines.isNotEmpty() || !it.plain.isNullOrBlank() }

            if (candidates.isEmpty()) return@coroutineScope LyricsResponse()

            // Prioritize: Word-synced > Line-synced > Unsynced, then Unison > NetEase > LRCLIB
            candidates.maxByOrNull { resp ->
                val tierScore = when {
                    resp.isWordSynced && resp.lines.any { !it.instrumental } -> 300
                    resp.lines.any { !it.instrumental && it.startMs > 0L } -> 200
                    else -> 100
                }
                val providerBias = when {
                    resp.source?.startsWith("Unison") == true -> 30
                    resp.source?.startsWith("NetEase") == true -> 20
                    else -> 10
                }
                tierScore + providerBias
            } ?: LyricsResponse()
        }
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
        val data = obj["data"]?.jsonObject ?: return null
        val format = data["format"]?.jsonPrimitive?.contentOrNull?.lowercase().orEmpty()
        val raw = data["lyrics"]?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotBlank() } ?: return null
        val songDurMs = durSec * 1000L

        return when (format) {
            "ttml" -> {
                val parsed = parseTtml(raw, songDurMs)
                val wordSynced = parsed.any { it.words.size > 1 || (it.words.size == 1 && it.words[0].durMs > 0L) }
                LyricsResponse(
                    lines = parsed,
                    plain = parsed.filter { !it.instrumental }.joinToString("\n") { it.text }.takeIf { it.isNotBlank() },
                    source = if (wordSynced) "Unison · Word-Sync" else "Unison",
                    isWordSynced = wordSynced
                )
            }
            "lrc" -> {
                val lines = LyricsParser.finalizeLines(LyricsParser.parseLrc(raw), songDurMs)
                LyricsResponse(
                    lines = lines,
                    plain = lines.filter { !it.instrumental }.joinToString("\n") { it.text }.takeIf { it.isNotBlank() },
                    source = "Unison",
                    isWordSynced = false
                )
            }
            "plain" -> LyricsResponse(plain = raw, source = "Unison")
            else -> null
        }
    }

    private fun fetchNetease(track: TrackItem, cleanTitle: String, cleanArtist: String): LyricsResponse? {
        val q = listOf(cleanTitle, cleanArtist).filter { it.isNotBlank() }.joinToString(" ")
        if (q.isBlank()) return null
        val searchReq = Request.Builder()
            .url("https://music.163.com/api/cloudsearch/pc?s=${enc(q)}&type=1&limit=8")
            .header("Referer", "https://music.163.com")
            .header("User-Agent", "Mozilla/5.0")
            .build()
        val songs = runCatching {
            http.newCall(searchReq).execute().use { resp ->
                if (!resp.isSuccessful) return@use emptyList()
                val raw = resp.body?.string() ?: return@use emptyList()
                json.parseToJsonElement(raw).jsonObject["result"]?.jsonObject?.get("songs")?.jsonArray
                    ?.mapNotNull { it as? JsonObject }.orEmpty()
            }
        }.getOrElse { emptyList() }
        if (songs.isEmpty()) return null

        val wantTitle = norm(cleanTitle)
        val wantArtist = norm(cleanArtist)
        val wantDurMs = track.effectiveDurationSec * 1000L

        val bestId = songs.mapNotNull { s ->
            val id = s["id"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            val t = norm(s["name"]?.jsonPrimitive?.contentOrNull.orEmpty())
            val arts = (s["ar"] ?: s["artists"])?.jsonArray?.mapNotNull {
                it.jsonObject["name"]?.jsonPrimitive?.contentOrNull
            }.orEmpty().joinToString(" ")
            val dt = s["dt"]?.jsonPrimitive?.contentOrNull?.toLongOrNull() ?: 0L
            val titleOk = t == wantTitle || t.contains(wantTitle) || wantTitle.contains(t)
            if (!titleOk) return@mapNotNull null
            val durDiff = if (wantDurMs > 0 && dt > 0) abs(wantDurMs - dt) else 0L
            if (durDiff > 12_000L) return@mapNotNull null
            val artistBonus = if (wantArtist.isBlank() || norm(arts).contains(wantArtist)) 1000L else 0L
            id to (artistBonus - durDiff)
        }.maxByOrNull { it.second }?.first ?: return null

        val lyrReq = Request.Builder()
            .url("https://music.163.com/api/song/lyric/v1?id=$bestId&lv=-1&tv=-1&rv=-1&yv=-1")
            .header("Referer", "https://music.163.com")
            .header("User-Agent", "Mozilla/5.0")
            .build()
        val lyrJson = runCatching {
            http.newCall(lyrReq).execute().use { resp ->
                if (!resp.isSuccessful) return@use null
                json.parseToJsonElement(resp.body?.string() ?: return@use null).jsonObject
            }
        }.getOrNull() ?: return null

        val yrcRaw = lyrJson["yrc"]?.jsonObject?.get("lyric")?.jsonPrimitive?.contentOrNull.orEmpty()
        val lrcRaw = lyrJson["lrc"]?.jsonObject?.get("lyric")?.jsonPrimitive?.contentOrNull.orEmpty()
        val songDurMs = wantDurMs.takeIf { it > 0L } ?: 0L

        if (yrcRaw.isNotBlank()) {
            val yrcLines = LyricsParser.parseYrc(yrcRaw, songDurMs)
            if (yrcLines.any { !it.instrumental }) {
                return LyricsResponse(
                    lines = yrcLines,
                    plain = yrcLines.filter { !it.instrumental }.joinToString("\n") { it.text },
                    source = "NetEase · Word-Sync",
                    isWordSynced = true
                )
            }
        }
        if (lrcRaw.isNotBlank()) {
            val lines = LyricsParser.finalizeLines(LyricsParser.parseLrc(lrcRaw), songDurMs)
            if (lines.isNotEmpty()) {
                return LyricsResponse(
                    lines = lines,
                    plain = lines.filter { !it.instrumental }.joinToString("\n") { it.text },
                    source = "NetEase",
                    isWordSynced = false
                )
            }
        }
        return null
    }

    private fun fetchLrclib(track: TrackItem, cleanTitle: String, cleanArtist: String): LyricsResponse? {
        val songDurMs = track.effectiveDurationSec * 1000L
        val getUrl = buildString {
            append("https://lrclib.net/api/get?track_name=").append(enc(cleanTitle))
            if (cleanArtist.isNotBlank()) append("&artist_name=").append(enc(cleanArtist))
            if (!track.album.isNullOrBlank()) append("&album_name=").append(enc(track.album))
            if (track.effectiveDurationSec > 0) append("&duration=").append(track.effectiveDurationSec)
        }
        requestJsonObject(getUrl)?.let { obj ->
            val parsed = parseLrclibObject(obj, songDurMs)
            if (parsed.lines.isNotEmpty() || !parsed.plain.isNullOrBlank()) return parsed
        }

        val query = listOf(cleanTitle, cleanArtist).filter { it.isNotBlank() }.joinToString(" ")
        val searchUrl = "https://lrclib.net/api/search?q=${enc(query)}"
        requestJsonArray(searchUrl)?.let { arr ->
            val list = arr.mapNotNull { it as? JsonObject }
            val best = list
                .filter {
                    val d = it["duration"]?.jsonPrimitive?.contentOrNull?.toDoubleOrNull()?.times(1000)?.toLong() ?: 0L
                    songDurMs <= 0L || d <= 0L || abs(d - songDurMs) <= 8000L
                }
                .sortedBy {
                    val syncedMissing = if (it["syncedLyrics"]?.jsonPrimitive?.contentOrNull.isNullOrBlank()) 1 else 0
                    val d = it["duration"]?.jsonPrimitive?.contentOrNull?.toDoubleOrNull()?.times(1000)?.toLong() ?: 0L
                    syncedMissing * 100_000L + if (songDurMs > 0 && d > 0) abs(d - songDurMs) else 0L
                }
                .firstOrNull()
                ?: list.firstOrNull()
            if (best != null) {
                return parseLrclibObject(best, songDurMs)
            }
        }
        return null
    }

    private fun parseLrclibObject(obj: JsonObject, songDurMs: Long): LyricsResponse {
        val synced = obj["syncedLyrics"]?.jsonPrimitive?.contentOrNull
        val plain = obj["plainLyrics"]?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotBlank() }
        val lines = if (!synced.isNullOrBlank()) LyricsParser.finalizeLines(LyricsParser.parseLrc(synced), songDurMs) else emptyList()
        return LyricsResponse(
            lines = lines,
            plain = plain ?: lines.filter { !it.instrumental }.takeIf { it.isNotEmpty() }?.joinToString("\n") { it.text },
            source = "LRCLIB",
            isWordSynced = false
        )
    }

    internal fun synthesizeWords(text: String, startMs: Long, endMs: Long): List<LyricWord> =
        LyricsParser.synthesizeWords(text, startMs, endMs)

    internal fun finalizeLines(rawLines: List<LyricLine>, songDurMs: Long): List<LyricLine> =
        LyricsParser.finalizeLines(rawLines, songDurMs)

    private fun parseLrc(lrc: String): List<LyricLine> = LyricsParser.parseLrc(lrc)

    /** Parse NetEase `[lineStart,lineDur](wStart,wDur,0)word...` YRC format. */
    internal fun parseYrcForTest(raw: String, songDurMs: Long = 0L): List<LyricLine> = parseYrc(raw, songDurMs)

    private fun parseYrc(raw: String, songDurMs: Long): List<LyricLine> = LyricsParser.parseYrc(raw, songDurMs)

    /** Parse Apple-Music-style TTML with word-level `<span>` timings & duet agents (`v1`/`v2`). */
    internal fun parseTtmlForTest(xml: String, songDurMs: Long = 0L): List<LyricLine> = parseTtml(xml, songDurMs)

    private fun parseTtml(xml: String, songDurMs: Long): List<LyricLine> {
        val out = mutableListOf<LyricLine>()
        runCatching {
            val factory = XmlPullParserFactory.newInstance().apply { isNamespaceAware = true }
            val parser = factory.newPullParser()
            parser.setInput(StringReader(xml))

            var inP = false
            var pStart = 0L
            var pEnd = 0L
            var pAgent: String? = null
            var pWords = mutableListOf<LyricWord>()
            var pPlainBuf = StringBuilder()

            var spanDepth = 0
            var curSpanStart: Long? = null
            var curSpanEnd: Long? = null
            var curSpanIsBg = false
            var curSpanBuf = StringBuilder()

            var event = parser.eventType
            while (event != XmlPullParser.END_DOCUMENT) {
                when (event) {
                    XmlPullParser.START_TAG -> {
                        val name = parser.name?.lowercase().orEmpty()
                        if (name == "p") {
                            inP = true
                            pStart = parseTtmlTimeMs(parser.getAttributeValue(null, "begin")) ?: 0L
                            pEnd = parseTtmlTimeMs(parser.getAttributeValue(null, "end")) ?: 0L
                            pAgent = attrByLocalName(parser, "agent")
                            pWords = mutableListOf()
                            pPlainBuf = StringBuilder()
                        } else if (inP && name == "span") {
                            val role = attrByLocalName(parser, "role")
                            if (role.equals("x-translation", true) || role.equals("x-roman", true)) {
                                // Skip embedded metadata spans
                                skipSubtree(parser)
                                event = parser.eventType
                                continue
                            }
                            spanDepth++
                            if (spanDepth == 1) {
                                curSpanStart = parseTtmlTimeMs(parser.getAttributeValue(null, "begin"))
                                curSpanEnd = parseTtmlTimeMs(parser.getAttributeValue(null, "end"))
                                curSpanIsBg = role.equals("x-bg", true)
                                curSpanBuf = StringBuilder()
                            }
                        }
                    }

                    XmlPullParser.TEXT -> {
                        val txt = parser.text.orEmpty()
                        if (inP) {
                            if (spanDepth > 0) {
                                curSpanBuf.append(txt)
                            } else {
                                pPlainBuf.append(txt)
                            }
                        }
                    }

                    XmlPullParser.END_TAG -> {
                        val name = parser.name?.lowercase().orEmpty()
                        if (inP && name == "span" && spanDepth > 0) {
                            if (spanDepth == 1) {
                                val wTxt = curSpanBuf.toString()
                                val ws = curSpanStart
                                val we = curSpanEnd
                                if (wTxt.isNotEmpty()) {
                                    if (ws != null) {
                                        val dur = if (we != null && we >= ws) we - ws else 250L
                                        pWords.add(LyricWord(startMs = ws, durMs = dur, text = wTxt, isBg = curSpanIsBg))
                                    } else {
                                        pPlainBuf.append(wTxt)
                                    }
                                }
                            }
                            spanDepth--
                        } else if (inP && name == "p") {
                            val fullText = if (pWords.isNotEmpty()) {
                                pWords.joinToString("") { it.text }.trim()
                            } else {
                                pPlainBuf.toString().trim()
                            }
                            if (fullText.isNotBlank()) {
                                val realStart = pWords.firstOrNull()?.startMs?.takeIf { pStart == 0L } ?: pStart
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
                            inP = false
                        }
                    }
                }
                event = parser.next()
            }
        }
        return LyricsParser.finalizeLines(out.sortedBy { it.startMs }, songDurMs)
    }

    private fun skipSubtree(parser: XmlPullParser) {
        var depth = 1
        while (depth > 0) {
            when (parser.next()) {
                XmlPullParser.START_TAG -> depth++
                XmlPullParser.END_TAG -> depth--
                XmlPullParser.END_DOCUMENT -> return
            }
        }
    }

    private fun attrByLocalName(parser: XmlPullParser, local: String): String? {
        for (i in 0 until parser.attributeCount) {
            if (parser.getAttributeName(i).substringAfterLast(':').equals(local, ignoreCase = true)) {
                return parser.getAttributeValue(i)
            }
        }
        return null
    }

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

    /**
     * Finalize lines matching PC `karaoke.rs` & `lyrics.rs`:
     * 1. Fill missing `endMs` using next line's `startMs`.
     * 2. Synthesize character-proportioned `words` for line-synced lyrics so sweep & word wave run smoothly.
     * 3. Insert explicit `instrumental = true` rows for intro >= 3.5s or breaks > 5.0s.
     */
    internal fun finalizeLines(rawLines: List<LyricLine>, songDurMs: Long): List<LyricLine> {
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

    internal fun synthesizeWords(text: String, startMs: Long, endMs: Long): List<LyricWord> {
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

    private fun requestJsonObject(url: String): JsonObject? = runCatching {
        val req = Request.Builder()
            .url(url)
            .header("User-Agent", "ytm-rs-lossless-android/0.4.4")
            .build()
        http.newCall(req).execute().use { resp ->
            if (!resp.isSuccessful) return null
            val body = resp.body?.string() ?: return null
            json.parseToJsonElement(body).jsonObject
        }
    }.getOrNull()

    private fun requestJsonArray(url: String): JsonArray? = runCatching {
        val req = Request.Builder()
            .url(url)
            .header("User-Agent", "ytm-rs-lossless-android/0.4.4")
            .build()
        http.newCall(req).execute().use { resp ->
            if (!resp.isSuccessful) return null
            val body = resp.body?.string() ?: return null
            json.parseToJsonElement(body).jsonArray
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

    suspend fun translateLines(lines: List<LyricLine>, targetLang: String): List<LyricLine> =
        withContext(Dispatchers.IO) {
            if (lines.isEmpty() || targetLang == "off") return@withContext lines
            val sungIndices = lines.indices.filter { !lines[it].instrumental && lines[it].text.isNotBlank() }
            if (sungIndices.isEmpty()) return@withContext lines

            val translatedMap = HashMap<Int, String?>()
            for (chunk in sungIndices.chunked(18)) {
                val joined = chunk.joinToString("\n") { lines[it].text }
                val batch = requestTranslateBatch(joined, targetLang, chunk.size)
                chunk.forEachIndexed { pos, lineIdx ->
                    translatedMap[lineIdx] = batch.getOrNull(pos)
                }
            }
            lines.mapIndexed { idx, line ->
                val tr = translatedMap[idx]?.takeIf {
                    !it.isNullOrBlank() && !it.equals(line.text, ignoreCase = true)
                }
                line.copy(translation = tr)
            }
        }

    private fun requestTranslateBatch(text: String, targetLang: String, expectedCount: Int): List<String?> {
        val url =
            "https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl=${enc(targetLang)}&dt=t&q=${enc(text)}"
        val req = Request.Builder()
            .url(url)
            .header("User-Agent", YtmEngine.VISIONOS_UA)
            .build()
        val full = runCatching {
            http.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) return@use null
                val raw = resp.body?.string() ?: return@use null
                val root = json.parseToJsonElement(raw).jsonArray
                val segments = root.firstOrNull()?.jsonArray ?: return@use null
                segments.mapNotNull { seg ->
                    (seg as? JsonArray)?.firstOrNull()?.jsonPrimitive?.contentOrNull
                }.joinToString("")
            }
        }.getOrNull() ?: return List(expectedCount) { null }

        val split = full.split("\n")
        return List(expectedCount) { i -> split.getOrNull(i)?.trim() }
    }

    private fun enc(s: String): String = URLEncoder.encode(s, StandardCharsets.UTF_8.toString())
}

object LyricsParser {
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
