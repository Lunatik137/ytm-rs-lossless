package com.ytmrs.lossless.data

import android.net.Uri
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import java.net.URI
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.text.Normalizer
import java.util.concurrent.TimeUnit
import kotlin.math.abs

class LosslessResolver(
    private val ytm: YtmEngine,
    private val downloads: DownloadManager,
    baseHttp: OkHttpClient
) {
    private val fastHttp = baseHttp.newBuilder()
        .connectTimeout(4000, TimeUnit.MILLISECONDS)
        .readTimeout(5000, TimeUnit.MILLISECONDS)
        .build()

    private val json = Json {
        ignoreUnknownKeys = true
        isLenient = true
    }

    suspend fun resolve(
        track: TrackItem,
        settings: AppSettings,
        preferredSource: AudioSourceId = AudioSourceId.AUTO
    ): ResolveResult = withContext(Dispatchers.IO) {
        val t0 = System.currentTimeMillis()

        // 1. Offline local file check (0ms)
        if (preferredSource == AudioSourceId.OFFLINE || preferredSource == AudioSourceId.AUTO) {
            downloads.getLocalFile(track.id)?.let { file ->
                val ext = file.extension.uppercase().ifBlank { "AUDIO" }
                val audio = ResolvedAudio(
                    url = Uri.fromFile(file).toString(),
                    codec = ext,
                    lossless = ext == "FLAC",
                    sourceLabel = "Offline",
                    sourceId = AudioSourceId.OFFLINE,
                    durationMs = track.effectiveDurationSec * 1000L,
                    isLocal = true,
                    sizeBytes = file.length(),
                    streamHost = "local",
                    resolveMs = 0L
                )
                return@withContext ResolveResult(
                    selected = audio,
                    candidates = listOf(audio),
                    trace = listOf(ResolveTraceEntry(AudioSourceId.OFFLINE, "Offline", 0L, true, "File cục bộ (${ext})")),
                    totalMs = 0L
                )
            }
            if (preferredSource == AudioSourceId.OFFLINE) {
                error("Bài hát chưa được tải về máy")
            }
        }

        // 2. Explicit pinned source selection (hot-switch from player/details)
        if (preferredSource != AudioSourceId.AUTO) {
            val res = probeSingleSource(track, preferredSource)
            val audio = res.first ?: error("Không tìm thấy luồng từ ${preferredSource.label}: ${res.second.outcome}")
            return@withContext ResolveResult(
                selected = audio,
                candidates = listOf(audio),
                trace = listOf(res.second),
                totalMs = System.currentTimeMillis() - t0
            )
        }

        if (settings.qualityMode == AudioQualityMode.YTM_ONLY) {
            val ytRes = probeSingleSource(track, AudioSourceId.YOUTUBE)
            val yt = ytRes.first ?: error(ytRes.second.outcome)
            return@withContext ResolveResult(
                selected = yt,
                candidates = listOf(yt),
                trace = listOf(ytRes.second),
                totalMs = System.currentTimeMillis() - t0
            )
        }

        // 3. Parallel race across Qobuz Hi-Res (24-bit), Monochrome (Tidal), NetEase, JioSaavn + YTM Direct
        coroutineScope {
            val qobuzJob = if (settings.sourceQobuzHiRes) async { probeSingleSource(track, AudioSourceId.QOBUZ_HIRES) } else null
            val monoJob = if (settings.sourceMonochrome) async { probeSingleSource(track, AudioSourceId.MONOCHROME) } else null
            val neteaseJob = if (settings.sourceNetease) async { probeSingleSource(track, AudioSourceId.NETEASE) } else null
            val saavnJob = if (settings.sourceJiosaavn) async { probeSingleSource(track, AudioSourceId.JIOSAAVN) } else null
            val ytmJob = async { probeSingleSource(track, AudioSourceId.YOUTUBE) }

            val collected = mutableListOf<ResolvedAudio>()
            val trace = mutableListOf<ResolveTraceEntry>()

            fun record(pair: Pair<ResolvedAudio?, ResolveTraceEntry>?) {
                if (pair == null) return
                trace.add(pair.second)
                pair.first?.let(collected::add)
            }

            // Wait up to 4.5s for Qobuz Hi-Res (24-bit) first
            val qobuzRes = qobuzJob?.let { j ->
                withTimeoutOrNull(4500L) { j.await() }
                    ?: null to ResolveTraceEntry(AudioSourceId.QOBUZ_HIRES, "Qobuz Hi-Res", 4500L, false, "Quá thời gian chờ")
            }
            record(qobuzRes)
            if (qobuzRes?.first?.lossless == true) {
                val quickOthers = listOfNotNull(monoJob, neteaseJob, saavnJob, ytmJob)
                quickOthers.forEach { if (it.isCompleted) record(runCatching { it.getCompleted() }.getOrNull()) else it.cancel() }
                return@coroutineScope ResolveResult(
                    selected = qobuzRes.first!!,
                    candidates = collected.toList(),
                    trace = trace,
                    totalMs = System.currentTimeMillis() - t0
                )
            }

            val monoRes = monoJob?.let { j ->
                withTimeoutOrNull(4000L) { j.await() }
                    ?: null to ResolveTraceEntry(AudioSourceId.MONOCHROME, "Monochrome", 4000L, false, "Quá thời gian chờ")
            }
            record(monoRes)
            if (monoRes?.first?.lossless == true) {
                listOfNotNull(neteaseJob, saavnJob, ytmJob).forEach {
                    if (it.isCompleted) record(runCatching { it.getCompleted() }.getOrNull()) else it.cancel()
                }
                return@coroutineScope ResolveResult(
                    selected = monoRes.first!!,
                    candidates = collected.toList(),
                    trace = trace,
                    totalMs = System.currentTimeMillis() - t0
                )
            }

            val neteaseRes = neteaseJob?.let { j ->
                withTimeoutOrNull(3500L) { j.await() }
                    ?: null to ResolveTraceEntry(AudioSourceId.NETEASE, "NetEase", 3500L, false, "Quá thời gian chờ")
            }
            record(neteaseRes)
            if (neteaseRes?.first?.lossless == true) {
                listOfNotNull(saavnJob, ytmJob).forEach {
                    if (it.isCompleted) record(runCatching { it.getCompleted() }.getOrNull()) else it.cancel()
                }
                return@coroutineScope ResolveResult(
                    selected = neteaseRes.first!!,
                    candidates = collected.toList(),
                    trace = trace,
                    totalMs = System.currentTimeMillis() - t0
                )
            }

            // Prefer 320k HQ (NetEase / JioSaavn) over standard YTM when FLAC is unavailable
            if (neteaseRes?.first != null) {
                saavnJob?.let { if (it.isCompleted) record(runCatching { it.getCompleted() }.getOrNull()) else it.cancel() }
                ytmJob.let { if (it.isCompleted) record(runCatching { it.getCompleted() }.getOrNull()) else it.cancel() }
                return@coroutineScope ResolveResult(
                    selected = neteaseRes.first!!,
                    candidates = collected.toList(),
                    trace = trace,
                    totalMs = System.currentTimeMillis() - t0
                )
            }

            val saavnRes = saavnJob?.let { j ->
                withTimeoutOrNull(3500L) { j.await() }
                    ?: null to ResolveTraceEntry(AudioSourceId.JIOSAAVN, "JioSaavn", 3500L, false, "Quá thời gian chờ")
            }
            record(saavnRes)
            if (saavnRes?.first != null) {
                if (ytmJob.isCompleted) record(runCatching { ytmJob.getCompleted() }.getOrNull()) else ytmJob.cancel()
                return@coroutineScope ResolveResult(
                    selected = saavnRes.first!!,
                    candidates = collected.toList(),
                    trace = trace,
                    totalMs = System.currentTimeMillis() - t0
                )
            }

            val ytRes = ytmJob.await()
            record(ytRes)
            val yt = ytRes.first ?: error(ytRes.second.outcome)
            ResolveResult(
                selected = yt,
                candidates = collected.toList(),
                trace = trace,
                totalMs = System.currentTimeMillis() - t0
            )
        }
    }

    /** Probe all enabled sources concurrently so Source Switcher / Track Details shows exact live formats. */
    suspend fun probeAllSources(track: TrackItem, settings: AppSettings): ResolveResult = withContext(Dispatchers.IO) {
        val t0 = System.currentTimeMillis()
        val sources = mutableListOf(
            AudioSourceId.QOBUZ_HIRES,
            AudioSourceId.MONOCHROME,
            AudioSourceId.NETEASE,
            AudioSourceId.JIOSAAVN,
            AudioSourceId.YOUTUBE
        )
        val pairs = coroutineScope {
            sources.map { sid ->
                async {
                    val enabled = when (sid) {
                        AudioSourceId.QOBUZ_HIRES -> settings.sourceQobuzHiRes
                        AudioSourceId.MONOCHROME -> settings.sourceMonochrome
                        AudioSourceId.NETEASE -> settings.sourceNetease
                        AudioSourceId.JIOSAAVN -> settings.sourceJiosaavn
                        else -> true
                    }
                    if (!enabled) {
                        null to ResolveTraceEntry(sid, sid.label, 0L, false, "Đã tắt trong Cài đặt")
                    } else {
                        withTimeoutOrNull(5500L) { probeSingleSource(track, sid) }
                            ?: (null to ResolveTraceEntry(sid, sid.label, 5500L, false, "Hết thời gian chờ"))
                    }
                }
            }.awaitAll()
        }
        val candidates = pairs.mapNotNull { it.first }
        val trace = pairs.map { it.second }
        val selected = candidates.firstOrNull { it.lossless }
            ?: candidates.firstOrNull()
            ?: ResolvedAudio(sourceId = AudioSourceId.YOUTUBE, sourceLabel = "Không tìm thấy")
        ResolveResult(
            selected = selected,
            candidates = candidates,
            trace = trace,
            totalMs = System.currentTimeMillis() - t0
        )
    }

    private suspend fun probeSingleSource(
        track: TrackItem,
        sourceId: AudioSourceId
    ): Pair<ResolvedAudio?, ResolveTraceEntry> {
        val t0 = System.currentTimeMillis()
        val result = runCatching {
            when (sourceId) {
                AudioSourceId.QOBUZ_HIRES -> tryQobuzHiRes(track)
                AudioSourceId.MONOCHROME -> tryMonochromeFlac(track)
                AudioSourceId.NETEASE -> tryNeteaseLosslessOrHq(track)
                AudioSourceId.JIOSAAVN -> tryJioSaavnHq(track)
                AudioSourceId.YOUTUBE -> {
                    val videoId = resolveYtmVideoId(track)
                    ytm.resolveAudioStream(videoId)
                }
                AudioSourceId.OFFLINE -> downloads.getLocalFile(track.id)?.let { file ->
                    val ext = file.extension.uppercase().ifBlank { "FLAC" }
                    ResolvedAudio(
                        url = Uri.fromFile(file).toString(),
                        codec = ext,
                        lossless = ext == "FLAC",
                        sourceLabel = "Offline",
                        sourceId = AudioSourceId.OFFLINE,
                        durationMs = track.effectiveDurationSec * 1000L,
                        isLocal = true,
                        sizeBytes = file.length(),
                        streamHost = "local"
                    )
                }
                AudioSourceId.AUTO -> null
            }
        }
        val elapsed = System.currentTimeMillis() - t0
        val audio = result.getOrNull()?.copy(resolveMs = elapsed)
        val outcome = when {
            audio != null -> "${audio.qualityBadge()} (${audio.streamHost ?: audio.sourceLabel})"
            result.isFailure -> result.exceptionOrNull()?.message?.take(64) ?: "Lỗi kết nối"
            else -> "Không khớp bản ghi"
        }
        return audio to ResolveTraceEntry(
            sourceId = sourceId,
            sourceName = sourceId.label,
            elapsedMs = elapsed,
            matched = audio != null,
            outcome = outcome
        )
    }

    private suspend fun resolveYtmVideoId(track: TrackItem): String {
        if (!track.isSpotify && track.id.isNotBlank() && !track.id.startsWith("sp:")) {
            return track.id
        }
        val bare = stripFeaturing(cleanTitle(track.title))
        val query = listOf(bare, firstArtist(track.artist))
            .filter { it.isNotBlank() }
            .joinToString(" ")
        val res = ytm.search(query)
        val best = res.tracks.maxByOrNull { LosslessMatching.scoreMatch(track, it.title, it.artist, it.effectiveDurationSec) }
            ?: res.tracks.firstOrNull()
        return best?.id ?: error("Không tìm thấy trên YouTube Music: '${track.title}'")
    }

    /**
     * Qobuz Hi-Res 24-bit/192kHz via Arcod (`https://arcod.xyz`) — matches PC's lossless extensions
     * (verified 24-bit / 48 kHz FLAC on SECRET & major catalog).
     */
    private fun tryQobuzHiRes(track: TrackItem): ResolvedAudio? {
        val queries = buildQueries(track)
        if (queries.isEmpty()) return null

        val rankedAll = mutableListOf<Triple<String, Double, Triple<Int, Int, Int>>>()
        val seenIds = HashSet<String>()

        for (q in queries.take(2)) {
            val searchReq = Request.Builder()
                .url("https://arcod.xyz/api/search?q=${enc(q)}&limit=10")
                .header("User-Agent", YtmEngine.VISIONOS_UA)
                .header("Accept", "application/json")
                .build()

            val items = runCatching {
                fastHttp.newCall(searchReq).execute().use { resp ->
                    if (!resp.isSuccessful) return@use emptyList()
                    val raw = resp.body?.string() ?: return@use emptyList()
                    val root = json.parseToJsonElement(raw).jsonObject
                    root["data"]?.jsonObject?.get("tracks")?.jsonObject?.get("items")?.jsonArray
                        ?.mapNotNull { it as? JsonObject }
                        ?: emptyList()
                }
            }.getOrElse { emptyList() }

            for (obj in items) {
                val id = obj["id"]?.jsonPrimitive?.contentOrNull ?: continue
                if (!seenIds.add(id)) continue
                val baseTitle = obj["title"]?.jsonPrimitive?.contentOrNull.orEmpty()
                val version = obj["version"]?.jsonPrimitive?.contentOrNull
                val fullTitle = if (!version.isNullOrBlank()) "$baseTitle ($version)" else baseTitle
                val artist = obj["performer"]?.jsonObject?.get("name")?.jsonPrimitive?.contentOrNull
                    ?: obj["artist"]?.jsonPrimitive?.contentOrNull
                    ?: obj["composer"]?.jsonObject?.get("name")?.jsonPrimitive?.contentOrNull
                    ?: ""
                val dur = LosslessMatching.normalizeDurationSec(obj["duration"]?.jsonPrimitive?.intOrNull ?: 0)
                val candIsrc = obj["isrc"]?.jsonPrimitive?.contentOrNull
                val sc = LosslessMatching.scoreMatch(track, fullTitle, artist, dur, candIsrc)
                if (sc >= 0.56) {
                    val catBits = obj["maximum_bit_depth"]?.jsonPrimitive?.intOrNull ?: 16
                    val catRateKhz = obj["maximum_sampling_rate"]?.jsonPrimitive?.contentOrNull?.toDoubleOrNull() ?: 44.1
                    val catRateHz = if (catRateKhz < 1000.0) (catRateKhz * 1000.0).toInt() else catRateKhz.toInt()
                    rankedAll.add(Triple(id, sc + (if (catBits >= 24) 0.05 else 0.0), Triple(dur, catBits, catRateHz)))
                }
            }
            if (rankedAll.any { it.second >= 0.90 }) break
        }

        val sorted = rankedAll.sortedByDescending { it.second }
        for ((id, _, meta) in sorted.take(2)) {
            for (qTier in listOf("27", "7", "6")) {
                val streamReq = Request.Builder()
                    .url("https://arcod.xyz/api/player/stream/$id?quality=$qTier")
                    .header("User-Agent", YtmEngine.VISIONOS_UA)
                    .header("Accept", "application/json")
                    .build()
                val streamData = runCatching {
                    fastHttp.newCall(streamReq).execute().use { resp ->
                        if (!resp.isSuccessful) return@use null
                        val raw = resp.body?.string() ?: return@use null
                        val root = json.parseToJsonElement(raw).jsonObject
                        root["data"]?.jsonObject ?: root
                    }
                }.getOrNull() ?: continue

                if (streamData["sample"]?.jsonPrimitive?.booleanOrNull == true ||
                    streamData["preview"]?.jsonPrimitive?.booleanOrNull == true ||
                    streamData["encrypted"]?.jsonPrimitive?.booleanOrNull == true
                ) continue

                val url = streamData["url"]?.jsonPrimitive?.contentOrNull
                    ?: streamData["streamUrl"]?.jsonPrimitive?.contentOrNull
                    ?: streamData["downloadUrl"]?.jsonPrimitive?.contentOrNull
                    ?: continue
                if (!url.startsWith("https://") || url.contains(".mpd", ignoreCase = true)) continue

                val probed = probeFlacHeader(
                    url = url,
                    fallbackBits = meta.second,
                    fallbackRate = meta.third,
                    durSec = meta.first.takeIf { it > 0 } ?: track.effectiveDurationSec,
                    sourceId = AudioSourceId.QOBUZ_HIRES,
                    sourceLabel = "Qobuz Hi-Res"
                )
                if (probed != null) return probed
            }
        }
        return null
    }

    private fun tryMonochromeFlac(track: TrackItem): ResolvedAudio? {
        val queries = buildQueries(track)
        if (queries.isEmpty()) return null

        val seenIds = HashSet<String>()
        val rankedAll = mutableListOf<Triple<String, Double, Int>>()

        for (q in queries.take(2)) {
            val searchReq = Request.Builder()
                .url("https://tracks.monochrome.st/search/tracks?q=${enc(q)}&limit=10")
                .header("User-Agent", YtmEngine.VISIONOS_UA)
                .build()

            val candidates = runCatching {
                fastHttp.newCall(searchReq).execute().use { resp ->
                    if (!resp.isSuccessful) return@use emptyList()
                    val raw = resp.body?.string() ?: return@use emptyList()
                    val el = json.parseToJsonElement(raw)
                    when (el) {
                        is JsonObject -> (el["tracks"] ?: el["items"] ?: el["data"] ?: el["results"])?.jsonArray?.mapNotNull { it as? JsonObject }.orEmpty()
                        else -> runCatching { el.jsonArray.mapNotNull { it as? JsonObject } }.getOrElse { emptyList() }
                    }
                }
            }.getOrElse { emptyList() }

            for (obj in candidates) {
                if (obj["playable"]?.jsonPrimitive?.booleanOrNull == false) continue
                val id = obj["id"]?.jsonPrimitive?.contentOrNull
                    ?: obj["trackId"]?.jsonPrimitive?.contentOrNull
                    ?: obj["track_id"]?.jsonPrimitive?.contentOrNull.orEmpty()
                if (id.isBlank() || !seenIds.add(id)) continue

                val title = obj["title"]?.jsonPrimitive?.contentOrNull.orEmpty()
                val artist = obj["artist"]?.jsonPrimitive?.contentOrNull
                    ?: (obj["artists"] as? JsonArray)?.firstOrNull()?.jsonObject?.get("name")?.jsonPrimitive?.contentOrNull
                    ?: (obj["artistNames"] as? JsonArray)?.mapNotNull { it.jsonPrimitive.contentOrNull }?.joinToString(", ")
                    ?: obj["artistName"]?.jsonPrimitive?.contentOrNull.orEmpty()
                val rawDur = obj["duration"]?.jsonPrimitive?.intOrNull
                    ?: obj["duration_sec"]?.jsonPrimitive?.intOrNull
                    ?: 0
                val dur = LosslessMatching.normalizeDurationSec(rawDur)
                val candIsrc = obj["isrc"]?.jsonPrimitive?.contentOrNull
                val sc = LosslessMatching.scoreMatch(track, title, artist, dur, candIsrc)
                if (sc >= 0.54) {
                    rankedAll.add(Triple(id, sc, dur))
                }
            }
            if (rankedAll.any { it.second >= 0.90 }) break
        }

        val ranked = rankedAll.sortedByDescending { it.second }
        for ((id, _, durSec) in ranked.take(2)) {
            val streamUrl = "https://tracks.monochrome.st/track/$id"
            val probed = probeFlacHeader(
                url = streamUrl,
                fallbackBits = 16,
                fallbackRate = 44100,
                durSec = if (durSec > 0) durSec else track.effectiveDurationSec,
                sourceId = AudioSourceId.MONOCHROME,
                sourceLabel = "Monochrome FLAC"
            )
            if (probed != null) return probed
        }
        return null
    }

    private fun probeFlacHeader(
        url: String,
        fallbackBits: Int,
        fallbackRate: Int,
        durSec: Int,
        sourceId: AudioSourceId,
        sourceLabel: String
    ): ResolvedAudio? {
        val probeReq = Request.Builder()
            .url(url)
            .header("Range", "bytes=0-63")
            .header("User-Agent", YtmEngine.VISIONOS_UA)
            .build()
        return runCatching {
            fastHttp.newCall(probeReq).execute().use { resp ->
                if (!resp.isSuccessful && resp.code != 206) return@use null
                val finalUrl = resp.request.url.toString()
                val ctype = resp.header("Content-Type").orEmpty()
                val sizeBytes = parseTotalBytesFromHeaders(resp.header("Content-Range"), resp.header("Content-Length"))
                val head = resp.body?.bytes() ?: ByteArray(0)
                val hasFlacMagic = head.size >= 4 &&
                    head[0] == 'f'.code.toByte() &&
                    head[1] == 'L'.code.toByte() &&
                    head[2] == 'a'.code.toByte() &&
                    head[3] == 'C'.code.toByte()
                if (!hasFlacMagic && !ctype.contains("flac", true)) return@use null

                var sampleRate = fallbackRate.coerceIn(8000, 384000)
                var bitDepth = fallbackBits.coerceIn(16, 32)
                var channels = 2
                if (hasFlacMagic && head.size >= 22) {
                    val b18 = head[18].toInt() and 0xFF
                    val b19 = head[19].toInt() and 0xFF
                    val b20 = head[20].toInt() and 0xFF
                    val b21 = head[21].toInt() and 0xFF
                    val parsedSr = (b18 shl 12) or (b19 shl 4) or (b20 ushr 4)
                    val parsedCh = ((b20 ushr 1) and 0x07) + 1
                    val parsedBps = (((b20 and 0x01) shl 4) or (b21 ushr 4)) + 1
                    if (parsedSr in 8000..384000) sampleRate = parsedSr
                    if (parsedCh in 1..8) channels = parsedCh
                    if (parsedBps in 8..32) bitDepth = parsedBps
                }
                ResolvedAudio(
                    url = finalUrl,
                    codec = "FLAC",
                    lossless = true,
                    bitDepth = bitDepth,
                    sampleRate = sampleRate,
                    sourceLabel = sourceLabel,
                    sourceId = sourceId,
                    durationMs = durSec * 1000L,
                    sizeBytes = sizeBytes,
                    channels = channels,
                    streamHost = hostOf(finalUrl)
                )
            }
        }.getOrNull()
    }

    private fun tryNeteaseLosslessOrHq(track: TrackItem): ResolvedAudio? {
        val queries = buildQueries(track)
        if (queries.isEmpty()) return null

        val rankedAll = mutableListOf<Triple<String, Double, Int>>()
        val seenIds = HashSet<String>()

        for (q in queries.take(2)) {
            val searchReq = Request.Builder()
                .url("https://music-api.gdstudio.xyz/api.php?types=search&source=netease&name=${enc(q)}&count=8&pages=1")
                .header("User-Agent", YtmEngine.VISIONOS_UA)
                .build()

            val candidates = runCatching {
                fastHttp.newCall(searchReq).execute().use { resp ->
                    if (!resp.isSuccessful) return@use emptyList()
                    val raw = resp.body?.string() ?: return@use emptyList()
                    json.parseToJsonElement(raw).jsonArray.mapNotNull { it as? JsonObject }
                }
            }.getOrElse { emptyList() }

            for (obj in candidates) {
                val id = obj["id"]?.jsonPrimitive?.contentOrNull.orEmpty()
                if (id.isBlank() || !seenIds.add(id)) continue
                val title = obj["name"]?.jsonPrimitive?.contentOrNull.orEmpty()
                val artists = (obj["artist"] as? JsonArray)
                    ?.mapNotNull { it.jsonPrimitive.contentOrNull }
                    ?.joinToString(", ").orEmpty()
                val sc = LosslessMatching.scoreMatch(track, title, artists, 0)
                if (sc >= 0.56) rankedAll.add(Triple(id, sc, 0))
            }
            if (rankedAll.any { it.second >= 0.88 }) break
        }

        val bestId = rankedAll.maxByOrNull { it.second }?.first ?: return null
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
                    val size = obj["size"]?.jsonPrimitive?.longOrNull ?: 0L
                    if (size in 1L..600_000L) return@use null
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
                            sourceId = AudioSourceId.NETEASE,
                            durationMs = track.effectiveDurationSec * 1000L,
                            sizeBytes = size.takeIf { it > 0L },
                            streamHost = hostOf(url)
                        )
                    } else {
                        ResolvedAudio(
                            url = url,
                            codec = "MP3",
                            lossless = false,
                            bitrateKbps = if (actualBr > 0) actualBr else 320,
                            sourceLabel = "NetEase HQ",
                            sourceId = AudioSourceId.NETEASE,
                            durationMs = track.effectiveDurationSec * 1000L,
                            sizeBytes = size.takeIf { it > 0L },
                            streamHost = hostOf(url)
                        )
                    }
                }
            }.getOrNull()
            if (resolved != null) return resolved
        }
        return null
    }

    private fun tryJioSaavnHq(track: TrackItem): ResolvedAudio? {
        val q = buildQueries(track).firstOrNull() ?: return null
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
                id to LosslessMatching.scoreMatch(track, title, artists, 0)
            }
            .filter { it.first.isNotBlank() && it.second >= 0.62 }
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
                val size = obj["size"]?.jsonPrimitive?.longOrNull ?: 0L
                if (size in 1L..600_000L) return@use null
                ResolvedAudio(
                    url = url,
                    codec = "AAC",
                    lossless = false,
                    bitrateKbps = 320,
                    sourceLabel = "JioSaavn HQ",
                    sourceId = AudioSourceId.JIOSAAVN,
                    durationMs = track.effectiveDurationSec * 1000L,
                    sizeBytes = size.takeIf { it > 0L },
                    streamHost = hostOf(url)
                )
            }
        }.getOrNull()
    }

    internal fun buildQueries(track: TrackItem): List<String> = LosslessMatching.buildQueries(track)

    private fun parseTotalBytesFromHeaders(contentRange: String?, contentLength: String?): Long? {
        if (!contentRange.isNullOrBlank()) {
            val total = contentRange.substringAfter("/", "").trim().toLongOrNull()
            if (total != null && total > 0L) return total
        }
        return contentLength?.trim()?.toLongOrNull()?.takeIf { it > 0L }
    }

    private fun hostOf(url: String): String? =
        runCatching { URI(url).host?.lowercase() }.getOrNull()

    private fun enc(s: String): String = URLEncoder.encode(s, StandardCharsets.UTF_8.toString())
}

object LosslessMatching {
    fun buildQueries(track: TrackItem): List<String> {
        val bare = stripFeaturing(cleanTitle(track.title))
        if (bare.isBlank()) return emptyList()
        val mainArtist = firstArtist(track.artist)
        val featArtist = extractFeaturedArtist(track.title)
        val list = LinkedHashSet<String>()
        if (mainArtist.isNotBlank()) list.add("$bare $mainArtist")
        if (featArtist.isNotBlank() && !featArtist.equals(mainArtist, ignoreCase = true)) {
            list.add("$bare $featArtist")
        }
        list.add(bare)
        return list.toList()
    }

    fun scoreMatch(
        target: TrackItem,
        candTitle: String,
        candArtist: String,
        candDurSec: Int,
        candIsrc: String? = null
    ): Double {
        if (!target.isrc.isNullOrBlank() && !candIsrc.isNullOrBlank() &&
            target.isrc.equals(candIsrc, ignoreCase = true)
        ) {
            return 1.0
        }

        val tTarget = norm(stripFeaturing(cleanTitle(target.title)))
        val tCand = norm(stripFeaturing(cleanTitle(candTitle)))
        if (tTarget.isEmpty() || tCand.isEmpty()) return 0.0

        val titleScore = when {
            tTarget == tCand -> 1.0
            tCand.contains(tTarget) || tTarget.contains(tCand) -> 0.88
            else -> {
                val w1 = tTarget.split(" ").filter { it.isNotEmpty() }.toSet()
                val w2 = tCand.split(" ").filter { it.isNotEmpty() }.toSet()
                val inter = w1.intersect(w2).size.toDouble()
                val union = w1.union(w2).size.coerceAtLeast(1).toDouble()
                (inter / union) * 0.82
            }
        }
        if (titleScore < 0.50) return 0.0

        val artistPool = buildList {
            if (target.artist.isNotBlank()) add(target.artist)
            extractFeaturedArtist(target.title).takeIf { it.isNotBlank() }?.let(::add)
        }.map { norm(firstArtist(it)) }.filter { it.isNotEmpty() }

        val aCand = norm(candArtist)
        val artistScore = when {
            artistPool.isEmpty() || aCand.isEmpty() -> 0.55
            artistPool.any { a -> aCand.contains(a) || a.contains(aCand) } -> 1.0
            else -> {
                val cTokens = aCand.split(" ").filter { it.length >= 2 }.toSet()
                val tTokens = artistPool.flatMap { it.split(" ") }.filter { it.length >= 2 }.toSet()
                if (cTokens.intersect(tTokens).isNotEmpty()) 0.72 else 0.10
            }
        }

        val targetDur = target.effectiveDurationSec
        val normCandDur = normalizeDurationSec(candDurSec)
        val durPenalty = if (targetDur > 0 && normCandDur > 0) {
            val diff = abs(targetDur - normCandDur)
            when {
                diff <= 3 -> 0.0
                diff <= 10 -> 0.08
                diff <= 16 -> 0.25
                else -> 0.55
            }
        } else 0.0

        return (titleScore * 0.65 + artistScore * 0.35 - durPenalty).coerceIn(0.0, 1.0)
    }

    fun normalizeDurationSec(raw: Int): Int =
        if (raw > 5400) (raw + 500) / 1000 else raw

    fun cleanTitle(t: String): String =
        t.replace(Regex("""\s*\((?:Official|Music|Audio|Video|Lyric|Visualizer|MV).*?\)""", RegexOption.IGNORE_CASE), "")
            .replace(Regex("""\s*\[(?:Official|Audio|Video|Lyric|MV).*?\]""", RegexOption.IGNORE_CASE), "")
            .trim()

    fun stripFeaturing(t: String): String =
        t.replace(Regex("""\s*[\(\[](?:feat\.?|ft\.?|featuring|with|cùng với)\b.*?[\)\]]""", RegexOption.IGNORE_CASE), "")
            .replace(Regex("""\s+(?:feat\.?|ft\.?)\s+.*$""", RegexOption.IGNORE_CASE), "")
            .trim()

    private fun extractFeaturedArtist(t: String): String {
        val m = Regex("""[\(\[](?:feat\.?|ft\.?|featuring|with|cùng với)\s+([^\]\)]+)[\)\]]""", RegexOption.IGNORE_CASE).find(t)
            ?: return ""
        return m.groupValues[1].split(",", "&", " và ").firstOrNull()?.trim().orEmpty()
    }

    private fun firstArtist(a: String): String =
        a.split(",", "&", "feat.", "ft.", " và ").firstOrNull()?.trim().orEmpty()

    fun norm(s: String): String {
        val nfd = Normalizer.normalize(s, Normalizer.Form.NFD)
            .replace('đ', 'd')
            .replace('Đ', 'D')
        return nfd.replace(Regex("""\p{Mn}+"""), "")
            .lowercase()
            .replace(Regex("""[^\p{L}\p{N}\s]"""), " ")
            .replace(Regex("""\s+"""), " ")
            .trim()
    }
}
