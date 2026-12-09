package com.ytmrs.lossless.data

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.OkHttpClient
import okhttp3.Request
import java.net.URLEncoder
import java.nio.charset.StandardCharsets

class LyricsEngine(private val http: OkHttpClient) {
    private val json = Json {
        ignoreUnknownKeys = true
        isLenient = true
    }

    suspend fun fetch(track: TrackItem): LyricsResponse = withContext(Dispatchers.IO) {
        val cleanTitle = cleanTitleForSearch(track.title)
        val cleanArtist = track.artist.split(",", "&", "feat.", "ft.", "x ").firstOrNull()?.trim().orEmpty()
        if (cleanTitle.isBlank()) return@withContext LyricsResponse()

        // 1. Exact LRCLIB /api/get
        val getUrl = buildString {
            append("https://lrclib.net/api/get?track_name=")
            append(enc(cleanTitle))
            if (cleanArtist.isNotBlank()) {
                append("&artist_name=")
                append(enc(cleanArtist))
            }
            if (!track.album.isNullOrBlank()) {
                append("&album_name=")
                append(enc(track.album))
            }
            if (track.effectiveDurationSec > 0) {
                append("&duration=")
                append(track.effectiveDurationSec)
            }
        }
        requestJsonObject(getUrl)?.let { obj ->
            val parsed = parseLrclibObject(obj)
            if (parsed.lines.isNotEmpty() || !parsed.plain.isNullOrBlank()) {
                return@withContext parsed
            }
        }

        // 2. Fallback /api/search
        val query = listOf(cleanTitle, cleanArtist).filter { it.isNotBlank() }.joinToString(" ")
        val searchUrl = "https://lrclib.net/api/search?q=${enc(query)}"
        requestJsonArray(searchUrl)?.let { arr ->
            val firstSynced = arr.mapNotNull { it as? JsonObject }.firstOrNull {
                !it["syncedLyrics"]?.jsonPrimitive?.contentOrNull.isNullOrBlank()
            } ?: arr.firstOrNull() as? JsonObject
            if (firstSynced != null) {
                return@withContext parseLrclibObject(firstSynced)
            }
        }

        LyricsResponse()
    }

    private fun parseLrclibObject(obj: JsonObject): LyricsResponse {
        val synced = obj["syncedLyrics"]?.jsonPrimitive?.contentOrNull
        val plain = obj["plainLyrics"]?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotBlank() }
        val lines = if (!synced.isNullOrBlank()) parseLrc(synced) else emptyList()
        return LyricsResponse(
            lines = lines,
            plain = plain ?: lines.takeIf { it.isNotEmpty() }?.joinToString("\n") { it.text },
            source = "LRCLIB"
        )
    }

    private fun parseLrc(lrc: String): List<LyricLine> {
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

    suspend fun translateLines(lines: List<LyricLine>, targetLang: String): List<LyricLine> =
        withContext(Dispatchers.IO) {
            if (lines.isEmpty() || targetLang == "off") return@withContext lines
            val chunkSize = 18
            val translatedTexts = ArrayList<String?>(lines.size)
            for (chunk in lines.chunked(chunkSize)) {
                val joined = chunk.joinToString("\n") { it.text }
                val batch = requestTranslateBatch(joined, targetLang, chunk.size)
                translatedTexts.addAll(batch)
            }
            lines.mapIndexed { idx, line ->
                val tr = translatedTexts.getOrNull(idx)?.takeIf {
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
