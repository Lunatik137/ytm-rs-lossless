package com.ytmrs.lossless.data

import android.net.Uri
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.withContext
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
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.util.concurrent.TimeUnit
import kotlin.math.abs

class LosslessResolver(
    private val ytm: YtmEngine,
    private val downloads: DownloadManager,
    baseHttp: OkHttpClient
) {
    private val fastHttp = baseHttp.newBuilder()
        .connectTimeout(3200, TimeUnit.MILLISECONDS)
        .readTimeout(4000, TimeUnit.MILLISECONDS)
        .build()

    private val json = Json {
        ignoreUnknownKeys = true
        isLenient = true
    }

    suspend fun resolve(track: TrackItem, settings: AppSettings): ResolvedAudio =
        withContext(Dispatchers.IO) {
            // 1. Offline local file check (0ms)
            downloads.getLocalFile(track.id)?.let { file ->
                val ext = file.extension.uppercase().ifBlank { "AUDIO" }
                return@withContext ResolvedAudio(
                    url = Uri.fromFile(file).toString(),
                    codec = ext,
                    lossless = ext == "FLAC",
                    sourceLabel = "Offline",
                    durationMs = track.effectiveDurationSec * 1000L,
                    isLocal = true
                )
            }

            if (settings.qualityMode == AudioQualityMode.YTM_ONLY) {
                val videoId = resolveYtmVideoId(track)
                return@withContext ytm.resolveAudioStream(videoId)
            }

            // 2. Race enabled external Lossless/HQ providers + YTM direct fallback IN PARALLEL!
            // External providers have a tight 3.5s socket budget, while YTM resolves concurrently (~1.2s),
            // eliminating the 10-14s stall when external hosts don't carry the song.
            coroutineScope {
                val monoJob = if (settings.sourceMonochrome) {
                    async { runCatching { tryMonochromeFlac(track) }.getOrNull() }
                } else null
                val neteaseJob = if (settings.sourceNetease) {
                    async { runCatching { tryNeteaseLosslessOrHq(track) }.getOrNull() }
                } else null
                val saavnJob = if (settings.sourceJiosaavn) {
                    async { runCatching { tryJioSaavnHq(track) }.getOrNull() }
                } else null
                val ytmJob = async {
                    runCatching {
                        val videoId = resolveYtmVideoId(track)
                        ytm.resolveAudioStream(videoId)
                    }
                }

                val mono = monoJob?.await()
                if (mono != null && mono.lossless) {
                    ytmJob.cancel()
                    neteaseJob?.cancel()
                    saavnJob?.cancel()
                    return@coroutineScope mono
                }

                val netease = neteaseJob?.await()
                if (netease != null && netease.lossless) {
                    ytmJob.cancel()
                    saavnJob?.cancel()
                    return@coroutineScope netease
                }

                // Prefer 320k HQ (NetEase / JioSaavn) over 128-160k YTM when FLAC unavailable
                if (netease != null) {
                    ytmJob.cancel()
                    saavnJob?.cancel()
                    return@coroutineScope netease
                }
                val saavn = saavnJob?.await()
                if (saavn != null) {
                    ytmJob.cancel()
                    return@coroutineScope saavn
                }

                ytmJob.await().getOrThrow()
            }
        }

    private suspend fun resolveYtmVideoId(track: TrackItem): String {
        if (!track.isSpotify && track.id.isNotBlank() && !track.id.startsWith("sp:")) {
            return track.id
        }
        val query = listOf(cleanTitle(track.title), firstArtist(track.artist))
            .filter { it.isNotBlank() }
            .joinToString(" ")
        val res = ytm.search(query)
        val best = res.tracks.maxByOrNull { scoreMatch(track, it.title, it.artist, it.effectiveDurationSec) }
            ?: res.tracks.firstOrNull()
        return best?.id ?: error("No YouTube Music match found for '${track.title}'")
    }

    private fun tryMonochromeFlac(track: TrackItem): ResolvedAudio? {
        val q = listOf(cleanTitle(track.title), firstArtist(track.artist))
            .filter { it.isNotBlank() }
            .joinToString(" ")
        if (q.isBlank()) return null

        val searchReq = Request.Builder()
            .url("https://tracks.monochrome.st/search/tracks?q=${enc(q)}&limit=8")
            .header("User-Agent", YtmEngine.VISIONOS_UA)
            .build()

        val candidates = fastHttp.newCall(searchReq).execute().use { resp ->
            if (!resp.isSuccessful) return null
            val raw = resp.body?.string() ?: return null
            val el = json.parseToJsonElement(raw)
            when (el) {
                is JsonObject -> (el["tracks"] ?: el["items"] ?: el["data"] ?: el["results"])?.jsonArray?.mapNotNull { it as? JsonObject }.orEmpty()
                else -> runCatching { el.jsonArray.mapNotNull { it as? JsonObject } }.getOrElse { emptyList() }
            }
        }

        val ranked = candidates
            .map { obj ->
                val title = obj["title"]?.jsonPrimitive?.contentOrNull.orEmpty()
                val artist = obj["artist"]?.jsonPrimitive?.contentOrNull
                    ?: (obj["artists"] as? JsonArray)?.firstOrNull()?.jsonObject?.get("name")?.jsonPrimitive?.contentOrNull
                    ?: (obj["artistNames"] as? JsonArray)?.firstOrNull()?.jsonPrimitive?.contentOrNull
                    ?: obj["artistName"]?.jsonPrimitive?.contentOrNull.orEmpty()
                val dur = obj["duration"]?.jsonPrimitive?.intOrNull
                    ?: obj["duration_sec"]?.jsonPrimitive?.intOrNull
                    ?: 0
                val id = obj["id"]?.jsonPrimitive?.contentOrNull
                    ?: obj["trackId"]?.jsonPrimitive?.contentOrNull
                    ?: obj["track_id"]?.jsonPrimitive?.contentOrNull.orEmpty()
                Triple(id, scoreMatch(track, title, artist, dur), dur)
            }
            .filter { it.first.isNotBlank() && it.second >= 0.55 }
            .sortedByDescending { it.second }

        for ((id, _, durSec) in ranked.take(2)) {
            val streamUrl = "https://tracks.monochrome.st/track/$id"
            val probeReq = Request.Builder()
                .url(streamUrl)
                .header("Range", "bytes=0-63")
                .header("User-Agent", YtmEngine.VISIONOS_UA)
                .build()
            val probed = runCatching {
                fastHttp.newCall(probeReq).execute().use { resp ->
                    if (!resp.isSuccessful && resp.code != 206) return@use null
                    val finalUrl = resp.request.url.toString()
                    val ctype = resp.header("Content-Type").orEmpty()
                    val head = resp.body?.bytes() ?: ByteArray(0)
                    val hasFlacMagic = head.size >= 4 &&
                        head[0] == 'f'.code.toByte() &&
                        head[1] == 'L'.code.toByte() &&
                        head[2] == 'a'.code.toByte() &&
                        head[3] == 'C'.code.toByte()
                    if (!hasFlacMagic && !ctype.contains("flac", true)) return@use null

                    var sampleRate = 44100
                    var bitDepth = 16
                    if (hasFlacMagic && head.size >= 22) {
                        val b18 = head[18].toInt() and 0xFF
                        val b19 = head[19].toInt() and 0xFF
                        val b20 = head[20].toInt() and 0xFF
                        val b21 = head[21].toInt() and 0xFF
                        val parsedSr = (b18 shl 12) or (b19 shl 4) or (b20 ushr 4)
                        val parsedBps = (((b20 and 0x01) shl 4) or (b21 ushr 4)) + 1
                        if (parsedSr in 8000..384000) sampleRate = parsedSr
                        if (parsedBps in 8..32) bitDepth = parsedBps
                    }
                    ResolvedAudio(
                        url = finalUrl,
                        codec = "FLAC",
                        lossless = true,
                        bitDepth = bitDepth,
                        sampleRate = sampleRate,
                        sourceLabel = "Monochrome FLAC",
                        durationMs = if (durSec > 0) durSec * 1000L else track.effectiveDurationSec * 1000L
                    )
                }
            }.getOrNull()
            if (probed != null) return probed
        }
        return null
    }

    private fun tryNeteaseLosslessOrHq(track: TrackItem): ResolvedAudio? {
        val q = listOf(cleanTitle(track.title), firstArtist(track.artist))
            .filter { it.isNotBlank() }
            .joinToString(" ")
        if (q.isBlank()) return null

        val searchReq = Request.Builder()
            .url("https://music-api.gdstudio.xyz/api.php?types=search&source=netease&name=${enc(q)}&count=6&pages=1")
            .header("User-Agent", YtmEngine.VISIONOS_UA)
            .build()

        val candidates = fastHttp.newCall(searchReq).execute().use { resp ->
            if (!resp.isSuccessful) return null
            val raw = resp.body?.string() ?: return null
            json.parseToJsonElement(raw).jsonArray.mapNotNull { it as? JsonObject }
        }

        val ranked = candidates
            .map { obj ->
                val title = obj["name"]?.jsonPrimitive?.contentOrNull.orEmpty()
                val artists = (obj["artist"] as? JsonArray)
                    ?.mapNotNull { it.jsonPrimitive.contentOrNull }
                    ?.joinToString(", ").orEmpty()
                val id = obj["id"]?.jsonPrimitive?.contentOrNull.orEmpty()
                id to scoreMatch(track, title, artists, 0)
            }
            .filter { it.first.isNotBlank() && it.second >= 0.6 }
            .sortedByDescending { it.second }

        val bestId = ranked.firstOrNull()?.first ?: return null
        for (br in listOf(999, 320)) {
            val urlReq = Request.Builder()
                .url("https://music-api.gdstudio.xyz/api.php?types=url&source=netease&id=$bestId&br=$br")
                .header("User-Agent", YtmEngine.VISIONOS_UA)
                .build()
            val resolved = runCatching {
                fastHttp.newCall(urlReq).execute().use { resp ->
                    if (!resp.isSuccessful) return@use null
                    val raw = resp.body?.string() ?: return@use null
                    val obj = json.parseToJsonElement(raw).jsonObject
                    val url = obj["url"]?.jsonPrimitive?.contentOrNull ?: return@use null
                    if (!url.startsWith("http")) return@use null
                    val size = obj["size"]?.jsonPrimitive?.intOrNull ?: 0
                    if (size in 1..600_000) return@use null
                    val actualBr = obj["br"]?.jsonPrimitive?.intOrNull ?: br
                    val isFlac = url.contains(".flac", true) || actualBr >= 740
                    if (isFlac) {
                        ResolvedAudio(
                            url = url,
                            codec = "FLAC",
                            lossless = true,
                            bitDepth = 16,
                            sampleRate = 44100,
                            sourceLabel = "NetEase FLAC",
                            durationMs = track.effectiveDurationSec * 1000L
                        )
                    } else {
                        ResolvedAudio(
                            url = url,
                            codec = "MP3",
                            lossless = false,
                            bitrateKbps = if (actualBr > 0) actualBr else 320,
                            sourceLabel = "NetEase HQ",
                            durationMs = track.effectiveDurationSec * 1000L
                        )
                    }
                }
            }.getOrNull()
            if (resolved != null) return resolved
        }
        return null
    }

    private fun tryJioSaavnHq(track: TrackItem): ResolvedAudio? {
        val q = listOf(cleanTitle(track.title), firstArtist(track.artist))
            .filter { it.isNotBlank() }
            .joinToString(" ")
        if (q.isBlank()) return null

        val searchReq = Request.Builder()
            .url("https://music-api.gdstudio.xyz/api.php?types=search&source=jiosaavn&name=${enc(q)}&count=5&pages=1")
            .header("User-Agent", YtmEngine.VISIONOS_UA)
            .build()

        val candidates = fastHttp.newCall(searchReq).execute().use { resp ->
            if (!resp.isSuccessful) return null
            val raw = resp.body?.string() ?: return null
            json.parseToJsonElement(raw).jsonArray.mapNotNull { it as? JsonObject }
        }
        val ranked = candidates
            .map { obj ->
                val title = obj["name"]?.jsonPrimitive?.contentOrNull.orEmpty()
                val artists = (obj["artist"] as? JsonArray)
                    ?.mapNotNull { it.jsonPrimitive.contentOrNull }
                    ?.joinToString(", ").orEmpty()
                val id = obj["id"]?.jsonPrimitive?.contentOrNull.orEmpty()
                id to scoreMatch(track, title, artists, 0)
            }
            .filter { it.first.isNotBlank() && it.second >= 0.65 }
            .sortedByDescending { it.second }

        val bestId = ranked.firstOrNull()?.first ?: return null
        val urlReq = Request.Builder()
            .url("https://music-api.gdstudio.xyz/api.php?types=url&source=jiosaavn&id=$bestId&br=320")
            .header("User-Agent", YtmEngine.VISIONOS_UA)
            .build()
        return runCatching {
            fastHttp.newCall(urlReq).execute().use { resp ->
                if (!resp.isSuccessful) return@use null
                val raw = resp.body?.string() ?: return@use null
                val obj = json.parseToJsonElement(raw).jsonObject
                val url = obj["url"]?.jsonPrimitive?.contentOrNull ?: return@use null
                if (!url.startsWith("http")) return@use null
                val size = obj["size"]?.jsonPrimitive?.intOrNull ?: 0
                if (size in 1..600_000) return@use null
                ResolvedAudio(
                    url = url,
                    codec = "AAC",
                    lossless = false,
                    bitrateKbps = 320,
                    sourceLabel = "JioSaavn HQ",
                    durationMs = track.effectiveDurationSec * 1000L
                )
            }
        }.getOrNull()
    }

    private fun scoreMatch(target: TrackItem, candTitle: String, candArtist: String, candDurSec: Int): Double {
        val tTarget = norm(cleanTitle(target.title))
        val tCand = norm(cleanTitle(candTitle))
        if (tTarget.isEmpty() || tCand.isEmpty()) return 0.0

        val titleScore = when {
            tTarget == tCand -> 1.0
            tCand.contains(tTarget) || tTarget.contains(tCand) -> 0.85
            else -> {
                val w1 = tTarget.split(" ").toSet()
                val w2 = tCand.split(" ").toSet()
                val inter = w1.intersect(w2).size.toDouble()
                val union = w1.union(w2).size.coerceAtLeast(1).toDouble()
                (inter / union) * 0.8
            }
        }
        if (titleScore < 0.45) return 0.0

        val aTarget = norm(firstArtist(target.artist))
        val aCand = norm(candArtist)
        val artistScore = when {
            aTarget.isEmpty() || aCand.isEmpty() -> 0.5
            aCand.contains(aTarget) || aTarget.contains(aCand) -> 1.0
            else -> 0.0
        }

        val durPenalty = if (target.effectiveDurationSec > 0 && candDurSec > 0) {
            val diff = abs(target.effectiveDurationSec - candDurSec)
            if (diff > 15) 0.45 else 0.0
        } else 0.0

        return (titleScore * 0.65 + artistScore * 0.35 - durPenalty).coerceIn(0.0, 1.0)
    }

    private fun cleanTitle(t: String): String =
        t.replace(Regex("""\s*\((?:Official|Music|Audio|Video|Lyric|Visualizer|MV).*?\)""", RegexOption.IGNORE_CASE), "")
            .replace(Regex("""\s*\[(?:Official|Audio|Video|Lyric|MV).*?\]""", RegexOption.IGNORE_CASE), "")
            .trim()

    private fun firstArtist(a: String): String =
        a.split(",", "&", "feat.", "ft.").firstOrNull()?.trim().orEmpty()

    private fun norm(s: String): String =
        s.lowercase().replace(Regex("""[^\p{L}\p{N}\s]"""), " ").replace(Regex("""\s+"""), " ").trim()

    private fun enc(s: String): String = URLEncoder.encode(s, StandardCharsets.UTF_8.toString())
}
