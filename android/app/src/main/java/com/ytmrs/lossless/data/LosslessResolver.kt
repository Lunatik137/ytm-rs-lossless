package com.ytmrs.lossless.data

import android.net.Uri
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.net.URI
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.text.Normalizer
import java.util.Base64
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.Cipher
import javax.crypto.spec.SecretKeySpec
import kotlin.math.abs

internal data class FlacFormat(val sampleRate: Int, val channels: Int, val bitDepth: Int, val totalSamples: Long = 0)

internal fun flacStreamInfo(head: ByteArray): FlacFormat? {
    if (head.size < 42 || head[0] != 0x66.toByte() || head[1] != 0x4c.toByte() ||
        head[2] != 0x61.toByte() || head[3] != 0x43.toByte() || head[4].toInt() and 127 != 0 ||
        head[5].toInt() != 0 || head[6].toInt() != 0 || head[7].toInt() != 34) return null
    fun byte(i: Int) = head[i].toInt() and 255
    val rate = (byte(18) shl 12) or (byte(19) shl 4) or (byte(20) ushr 4)
    val bits = (((byte(20) and 1) shl 4) or (byte(21) ushr 4)) + 1
    if (rate == 0 || bits !in 4..32) return null
    var totalSamples = (byte(21) and 15).toLong()
    for (i in 22..25) totalSamples = (totalSamples shl 8) or byte(i).toLong()
    return FlacFormat(rate, ((byte(20) ushr 1) and 7) + 1, bits, totalSamples)
}

internal fun streamCacheDeadline(url: String, resolvedAt: Long): Long {
    val parsed = url.toHttpUrlOrNull() ?: return resolvedAt
    var deadline = resolvedAt + TimeUnit.MINUTES.toMillis(10)
    fun cap(expiry: Long) { deadline = minOf(deadline, expiry - 60_000L) }
    for (key in listOf("expire", "expires", "Expires", "exp")) {
        val value = parsed.queryParameter(key)?.toLongOrNull() ?: continue
        when (value) {
            in 1_000_000_000L..9_999_999_999L -> cap(value * 1000L)
            in 1_000_000_000_000L..9_999_999_999_999L -> cap(value)
        }
    }
    for (prefix in listOf("X-Amz-", "X-Goog-")) {
        val lifetime = parsed.queryParameter(prefix + "Expires") ?: continue
        val seconds = lifetime.toLongOrNull()?.takeIf { it in 0..604800 } ?: return resolvedAt
        val timestamp = parsed.queryParameter(prefix + "Date") ?: return resolvedAt
        val signedAt = runCatching {
            java.time.LocalDateTime.parse(timestamp, java.time.format.DateTimeFormatter.ofPattern("yyyyMMdd'T'HHmmss'Z'"))
                .toInstant(java.time.ZoneOffset.UTC).toEpochMilli()
        }.getOrNull() ?: return resolvedAt
        cap(signedAt + seconds * 1000)
    }
    return deadline
}

class LosslessResolver(
    private val ytm: YtmEngine,
    private val downloads: DownloadManager,
    baseHttp: OkHttpClient,
    private val nct: NctFlow? = null
) {
    private val fastHttp = baseHttp.newBuilder()
        .connectTimeout(3500, TimeUnit.MILLISECONDS)
        .readTimeout(5000, TimeUnit.MILLISECONDS)
        .build()

    private val json = Json {
        ignoreUnknownKeys = true
        isLenient = true
    }

    private data class CacheKey(
        val id: String,
        val title: String, val artist: String, val durationSec: Int, val isrc: String?,
        val source: AudioSourceId,
        val quality: AudioQualityMode,
        val pinned: AudioSourceId?,
        val sources: List<Boolean>
    )
    private data class Cached(val result: ResolveResult, val expires: Long)
    private val cache = LinkedHashMap<CacheKey, Cached>(32, 0.75f, true)
    private var cacheGeneration = 0L
    private val qobuzRetryAtMs = AtomicLong()

    fun clearCache() = synchronized(cache) {
        cache.clear()
        cacheGeneration++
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
                val audio = offlineAudio(track, file)
                if (audio != null) {
                    return@withContext ResolveResult(
                        selected = audio,
                        candidates = listOf(audio),
                        trace = listOf(ResolveTraceEntry(AudioSourceId.OFFLINE, "Offline", 0L, true, "File cục bộ (${audio.codec})")),
                        totalMs = 0L
                    )
                }
                if (preferredSource == AudioSourceId.OFFLINE) {
                    error("Thời lượng tệp đã tải không khớp với bài hát đã chọn")
                }
            }
            if (preferredSource == AudioSourceId.OFFLINE) {
                error("Bài hát chưa được tải về máy")
            }
        }

        if (track.youtubeVideoOnly) {
            return@withContext resolveNetwork(track, settings, AudioSourceId.YOUTUBE, t0)
        }

        val key = CacheKey(
            track.id, track.title, track.artist, track.effectiveDurationSec, track.isrc,
            preferredSource,
            settings.qualityMode,
            settings.pinnedSource,
            listOf(
                nct?.connected == true,
                settings.sourceQobuzHiRes,
                settings.sourceMonochrome,
                settings.sourceNetease,
                settings.sourceQqMusic,
                settings.sourceJiosaavn
            )
        )
        val generation = synchronized(cache) {
            cache[key]?.takeIf { it.expires > t0 }?.let { return@withContext it.result.copy(totalMs = 0L) }
            cacheGeneration
        }
        val result = resolveNetwork(track, settings, preferredSource, t0)
        val cacheLifetimeMs = if (result.selected.lossless || settings.qualityMode == AudioQualityMode.YTM_ONLY) 600_000L else 30_000L
        val expires = result.candidates.fold(t0 + cacheLifetimeMs) { limit, candidate ->
            minOf(limit, streamCacheDeadline(candidate.url, t0))
        }
        synchronized(cache) {
            if (generation == cacheGeneration && expires > System.currentTimeMillis()) {
                cache[key] = Cached(result, expires)
                while (cache.size > 48) cache.remove(cache.keys.first())
            }
        }
        result
    }

    private fun offlineAudio(track: TrackItem, file: java.io.File): ResolvedAudio? {
        val ext = file.extension.uppercase().ifBlank { "AUDIO" }
        val format = if (ext == "FLAC") file.inputStream().buffered().use { input ->
            val head = ByteArray(42)
            if (input.read(head) == head.size) flacStreamInfo(head) else null
        } else null
        val expectedMs = track.effectiveDurationSec * 1000L
        val measuredMs = format?.let { it.totalSamples * 1000L / it.sampleRate } ?: 0L
        if (expectedMs > 0 && measuredMs > 0 && abs(expectedMs - measuredMs) > 10_000L) return null
        return ResolvedAudio(
            url = Uri.fromFile(file).toString(),
            bitDepth = format?.bitDepth,
            sampleRate = format?.sampleRate,
            channels = format?.channels,
            codec = ext,
            lossless = format != null,
            sourceLabel = "Offline",
            sourceId = AudioSourceId.OFFLINE,
            durationMs = track.effectiveDurationSec * 1000L,
            isLocal = true,
            sizeBytes = file.length(),
            streamHost = "local",
            resolveMs = 0L
        )
    }

    private suspend fun resolveNetwork(
        track: TrackItem, settings: AppSettings, preferredSource: AudioSourceId, t0: Long
    ): ResolveResult = coroutineScope network@{
        suspend fun resolvePinnedWithFallback(pinned: AudioSourceId): ResolveResult {
            val res = probeSingleSource(track, pinned)
            res.first?.let { audio ->
                return ResolveResult(
                    selected = audio,
                    candidates = listOf(audio),
                    trace = listOf(res.second),
                    totalMs = System.currentTimeMillis() - t0
                )
            }
            if (pinned == AudioSourceId.YOUTUBE) {
                error("Không tìm thấy luồng từ ${pinned.label}: ${res.second.outcome}")
            }
            val ytRes = probeSingleSource(track, AudioSourceId.YOUTUBE)
            val yt = ytRes.first ?: error("Không tìm thấy luồng từ ${pinned.label}: ${res.second.outcome}")
            return ResolveResult(
                selected = yt,
                candidates = listOf(yt),
                trace = listOf(res.second, ytRes.second),
                totalMs = System.currentTimeMillis() - t0
            )
        }

        // 2. Explicit pinned source selection (hot-switch from player/details)
        if (preferredSource != AudioSourceId.AUTO) {
            return@network resolvePinnedWithFallback(preferredSource)
        }

        if (settings.qualityMode == AudioQualityMode.YTM_ONLY) {
            val ytRes = probeSingleSource(track, AudioSourceId.YOUTUBE)
            val yt = ytRes.first ?: error(ytRes.second.outcome)
            return@network ResolveResult(
                selected = yt,
                candidates = listOf(yt),
                trace = listOf(ytRes.second),
                totalMs = System.currentTimeMillis() - t0
            )
        }

        val pinned = settings.pinnedSource?.takeIf {
            it != AudioSourceId.AUTO && it != AudioSourceId.OFFLINE && it != AudioSourceId.YOUTUBE
        }
        if (pinned != null) {
            return@network resolvePinnedWithFallback(pinned)
        }

        // 3. Event-driven parallel race across NCT, Qobuz Hi-Res, Monochrome, NetEase, QQ Music, JioSaavn + YTM Direct
        coroutineScope {
            val channel = Channel<Pair<AudioSourceId, Pair<ResolvedAudio?, ResolveTraceEntry>>>(Channel.UNLIMITED)
            val jobs = linkedMapOf<AudioSourceId, kotlinx.coroutines.Job>()
            val pending = linkedSetOf<AudioSourceId>()
            val losslessSources = setOf(
                AudioSourceId.NCT,
                AudioSourceId.QOBUZ_HIRES,
                AudioSourceId.MONOCHROME,
                AudioSourceId.NETEASE,
                AudioSourceId.QQ_MUSIC
            )
            val otherLosslessSources = setOf(
                AudioSourceId.QOBUZ_HIRES,
                AudioSourceId.MONOCHROME,
                AudioSourceId.NETEASE,
                AudioSourceId.QQ_MUSIC
            )

            fun launchSource(id: AudioSourceId) {
                pending.add(id)
                jobs[id] = launch {
                    val res = probeSingleSource(track, id)
                    channel.trySend(id to res)
                }
            }

            if (nct?.connected == true) launchSource(AudioSourceId.NCT)
            if (settings.sourceQobuzHiRes) launchSource(AudioSourceId.QOBUZ_HIRES)
            if (settings.sourceMonochrome) launchSource(AudioSourceId.MONOCHROME)
            if (settings.sourceNetease) launchSource(AudioSourceId.NETEASE)
            if (settings.sourceQqMusic) launchSource(AudioSourceId.QQ_MUSIC)
            if (settings.sourceJiosaavn) launchSource(AudioSourceId.JIOSAAVN)
            launchSource(AudioSourceId.YOUTUBE)

            val collected = mutableListOf<ResolvedAudio>()
            val trace = mutableListOf<ResolveTraceEntry>()
            val recordedIds = mutableSetOf<AudioSourceId>()

            fun record(id: AudioSourceId, pair: Pair<ResolvedAudio?, ResolveTraceEntry>) {
                if (!recordedIds.add(id)) return
                trace.add(pair.second)
                pair.first?.let(collected::add)
            }

            fun finishWith(selected: ResolvedAudio): ResolveResult {
                while (true) {
                    val extra = channel.tryReceive().getOrNull() ?: break
                    pending.remove(extra.first)
                    record(extra.first, extra.second)
                }
                for (id in pending.toList()) {
                    jobs[id]?.cancel()
                    if (recordedIds.add(id)) {
                        val elapsed = (System.currentTimeMillis() - t0).coerceAtLeast(1L)
                        trace.add(ResolveTraceEntry(id, id.label, elapsed, false, "Timeout"))
                    }
                }
                pending.clear()
                return ResolveResult(selected, collected.toList(), trace, System.currentTimeMillis() - t0)
            }

            fun pickBestLossless(): ResolvedAudio? = collected.filter { it.lossless }.maxWithOrNull(
                compareBy<ResolvedAudio>(
                    { it.sourceId == AudioSourceId.NCT },
                    { if ((it.bitDepth ?: 16) >= 24) 2 else 1 },
                    { it.sampleRate ?: 44100 },
                    { sourceTierPriority(it.sourceId) }
                )
            )

            fun pickBestHq(): ResolvedAudio? = collected.filter { (it.bitrateKbps ?: 0) >= 256 }.maxWithOrNull(
                compareBy<ResolvedAudio>(
                    { it.bitrateKbps ?: 0 },
                    { sourceTierPriority(it.sourceId) }
                )
            )

            val nctPriorityDeadline = t0 + 1500L
            val losslessDeadline = t0 + 1900L
            val hqDeadline = t0 + 2300L
            var graceDeadline: Long? = null
            var saavnGraceDeadline: Long? = null
            var ytmAudio: ResolvedAudio? = null
            var ytmError: String? = null

            try {
                while (pending.isNotEmpty()) {
                    val now = System.currentTimeMillis()

                    // 1. NCT lossless always wins immediately.
                    collected.firstOrNull { it.sourceId == AudioSourceId.NCT && it.lossless }?.let {
                        return@coroutineScope finishWith(it)
                    }

                    // 2. Evaluate lossless once NCT finished or its priority window elapsed.
                    if (AudioSourceId.NCT !in pending || now >= nctPriorityDeadline) {
                        pickBestLossless()?.let { bestLossless ->
                            val otherLosslessPending = pending.any { it in otherLosslessSources }
                            val isHiRes = (bestLossless.bitDepth ?: 16) >= 24
                            if (isHiRes || !otherLosslessPending || (graceDeadline != null && now >= graceDeadline) || now >= losslessDeadline) {
                                return@coroutineScope finishWith(bestLossless)
                            }
                            if (graceDeadline == null) {
                                graceDeadline = minOf(losslessDeadline, now + 220L)
                            }
                        }
                    }

                    // 3. Evaluate HQ / YouTube once lossless sources finished or deadline elapsed.
                    val losslessPending = pending.any { it in losslessSources }
                    if (!losslessPending || now >= losslessDeadline) {
                        pickBestLossless()?.let { return@coroutineScope finishWith(it) }
                        val bestHq = pickBestHq()
                        if (bestHq != null && (AudioSourceId.JIOSAAVN !in pending || now >= hqDeadline)) {
                            return@coroutineScope finishWith(bestHq)
                        }
                        if (AudioSourceId.YOUTUBE !in pending) {
                            if (AudioSourceId.JIOSAAVN !in pending || now >= hqDeadline ||
                                (saavnGraceDeadline != null && now >= saavnGraceDeadline)
                            ) {
                                val chosen = bestHq ?: ytmAudio ?: collected.firstOrNull()
                                if (chosen != null) return@coroutineScope finishWith(chosen)
                                // Do NOT abort early with ytmError while lossless/NCT/HQ sources are still in flight:
                                // if YouTube failed to match, let remaining pending sources finish (each has HTTP timeouts).
                            } else if (saavnGraceDeadline == null) {
                                saavnGraceDeadline = minOf(hqDeadline, now + 250L)
                            }
                        }
                    }

                    // Compute earliest active deadline so we wake promptly without polling.
                    val nextDeadline = buildList {
                        if (AudioSourceId.NCT in pending && now < nctPriorityDeadline) add(nctPriorityDeadline)
                        if (losslessPending && now < losslessDeadline) add(losslessDeadline)
                        graceDeadline?.takeIf { now < it }?.let(::add)
                        if (AudioSourceId.JIOSAAVN in pending && now < hqDeadline) add(hqDeadline)
                        saavnGraceDeadline?.takeIf { now < it }?.let(::add)
                    }.minOrNull()

                    val item = if (nextDeadline != null) {
                        val waitMs = (nextDeadline - System.currentTimeMillis()).coerceAtLeast(1L)
                        withTimeoutOrNull(waitMs) { channel.receive() }
                    } else {
                        channel.receive()
                    } ?: continue

                    val (id, res) = item
                    pending.remove(id)
                    record(id, res)
                    if (id == AudioSourceId.YOUTUBE) {
                        ytmAudio = res.first
                        if (res.first == null) ytmError = res.second.outcome
                    }
                }

                val selected = pickBestLossless() ?: pickBestHq() ?: ytmAudio ?: collected.firstOrNull()
                    ?: error(ytmError ?: "Không tìm thấy luồng phát")
                return@coroutineScope finishWith(selected)
            } finally {
                for (job in jobs.values) {
                    if (job.isActive) job.cancel()
                }
                channel.close()
            }
        }
    }

    private fun sourceTierPriority(id: AudioSourceId): Int = when (id) {
        AudioSourceId.NCT -> 6
        AudioSourceId.QOBUZ_HIRES -> 5
        AudioSourceId.MONOCHROME -> 4
        AudioSourceId.NETEASE -> 3
        AudioSourceId.QQ_MUSIC -> 2
        AudioSourceId.JIOSAAVN -> 1
        else -> 0
    }

    /** Probe all enabled sources concurrently so Source Switcher / Track Details shows exact live formats. */
    suspend fun probeAllSources(track: TrackItem, settings: AppSettings): ResolveResult = withContext(Dispatchers.IO) {
        val t0 = System.currentTimeMillis()
        val sources = listOf(
            AudioSourceId.NCT,
            AudioSourceId.QOBUZ_HIRES,
            AudioSourceId.MONOCHROME,
            AudioSourceId.NETEASE,
            AudioSourceId.QQ_MUSIC,
            AudioSourceId.JIOSAAVN,
            AudioSourceId.YOUTUBE
        )
        val pairs = coroutineScope {
            sources.map { sid ->
                async {
                    val enabled = when (sid) {
                        AudioSourceId.NCT -> nct?.connected == true
                        AudioSourceId.QOBUZ_HIRES -> settings.sourceQobuzHiRes
                        AudioSourceId.MONOCHROME -> settings.sourceMonochrome
                        AudioSourceId.NETEASE -> settings.sourceNetease
                        AudioSourceId.QQ_MUSIC -> settings.sourceQqMusic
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
        val selected = candidates.filter { it.lossless }.maxWithOrNull(compareBy<ResolvedAudio>(
            { it.sourceId == AudioSourceId.NCT },
            { it.bitDepth ?: 16 },
            { it.sampleRate ?: 44100 },
            { sourceTierPriority(it.sourceId) }
        )) ?: candidates.firstOrNull()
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
                AudioSourceId.NCT -> nct?.resolve(track)
                AudioSourceId.QOBUZ_HIRES -> tryQobuzHiRes(track)
                AudioSourceId.MONOCHROME -> tryMonochromeFlac(track)
                AudioSourceId.NETEASE -> tryNeteaseLosslessOrHq(track)
                AudioSourceId.QQ_MUSIC -> tryQqMusic(track)
                AudioSourceId.JIOSAAVN -> tryJioSaavnHq(track)
                AudioSourceId.YOUTUBE -> {
                    val videoId = resolveYtmVideoId(track)
                    ytm.resolveAudioStream(videoId)
                }
                AudioSourceId.OFFLINE -> downloads.getLocalFile(track.id)?.let { file ->
                    offlineAudio(track, file)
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
        val primaryQueries = LosslessMatching.buildQueries(track).take(2)
        val seenCandidates = LinkedHashMap<String, TrackItem>()

        // Tier 1: Exact recording match (check Songs tab first so long videos don't push the official song out).
        for (query in primaryQueries) {
            val songsResp = runCatching { ytm.search(query, songsOnly = true) }.getOrNull()
            val allResp = runCatching { ytm.search(query, songsOnly = false) }.getOrNull()
            val pool = buildList {
                if (songsResp != null) addAll(songsResp.tracks)
                if (allResp != null) {
                    addAll(allResp.tracks)
                    addAll(allResp.videos)
                }
            }.filter { it.id.isNotBlank() && !it.id.startsWith("sp:") }
            for (cand in pool) seenCandidates.putIfAbsent(cand.id, cand)

            val exact = pool
                .map { it to LosslessMatching.scoreMatch(track, it.title, it.artist, it.effectiveDurationSec, it.isrc) }
                .filter { it.second > 0.0 }
                .maxByOrNull { it.second }
            if (exact != null) return exact.first.id
        }

        // Tier 2: Relaxed YouTube fallback (handles multi-artist, acronyms, remix/version suffixes) across already fetched + extra queries.
        val fallbackQueries = LosslessMatching.buildYouTubeFallbackQueries(track)
            .filterNot { q -> primaryQueries.any { it.equals(q, ignoreCase = true) } }
            .take(3)
        for (query in fallbackQueries) {
            val resp = runCatching { ytm.search(query, songsOnly = false) }.getOrNull() ?: continue
            for (cand in (resp.tracks + resp.videos)) {
                if (cand.id.isNotBlank() && !cand.id.startsWith("sp:")) {
                    seenCandidates.putIfAbsent(cand.id, cand)
                }
            }
        }
        val fallbackBest = seenCandidates.values
            .map { it to LosslessMatching.scoreYouTubeFallback(track, it.title, it.artist, it.effectiveDurationSec) }
            .filter { it.second > 0.0 }
            .maxByOrNull { it.second }
        if (fallbackBest != null) return fallbackBest.first.id

        error("Không tìm thấy bản thu khớp với «${track.title}» trên YouTube Music")
    }

    /**
     * Qobuz Hi-Res 24-bit/192kHz via Arcod (`https://arcod.xyz`) — matches PC's lossless extensions
     * (verified 24-bit / 48 kHz FLAC on SECRET & major catalog).
     */
    private fun tryQobuzHiRes(track: TrackItem): ResolvedAudio? {
        checkQobuzRateLimit()
        val queries = buildList {
            track.isrc?.trim()?.takeIf { it.isNotBlank() }?.let(::add)
            addAll(buildQueries(track).take(3))
        }.distinct()
        if (queries.isEmpty()) return null

        val rankedAll = mutableListOf<Triple<String, Double, Int>>()
        val seenIds = HashSet<String>()

        for (q in queries) {
            val searchReq = Request.Builder()
                .url("https://arcod.xyz/api/search?q=${enc(q)}&limit=20")
                .header("User-Agent", YtmEngine.VISIONOS_UA)
                .header("Accept", "application/json")
                .build()

            val items = runCatching {
                fastHttp.newCall(searchReq).execute().use { resp ->
                    recordQobuzRateLimit(resp)
                    if (!resp.isSuccessful) return@use emptyList()
                    val raw = resp.body?.string() ?: return@use emptyList()
                    val root = json.parseToJsonElement(raw).objOrNull ?: return@use emptyList()
                    root["data"]?.objOrNull?.get("tracks")?.objOrNull?.get("items")?.arrOrNull
                        ?.mapNotNull { it as? JsonObject }
                        ?: emptyList()
                }
            }.getOrElse { emptyList() }

            checkQobuzRateLimit()
            for (obj in items) {
                val id = obj["id"]?.primOrNull?.contentOrNull?.removePrefix("tidal:") ?: continue
                if (id.isBlank() || !seenIds.add(id)) continue
                val baseTitle = obj["title"]?.primOrNull?.contentOrNull.orEmpty()
                val version = obj["version"]?.primOrNull?.contentOrNull
                val fullTitle = if (!version.isNullOrBlank()) "$baseTitle ($version)" else baseTitle
                val artist = obj["performer"]?.objOrNull?.get("name")?.primOrNull?.contentOrNull
                    ?: obj["artist"]?.objOrNull?.get("name")?.primOrNull?.contentOrNull
                    ?: obj["artist"]?.primOrNull?.contentOrNull
                    ?: obj["composer"]?.objOrNull?.get("name")?.primOrNull?.contentOrNull
                    ?: ""
                val dur = LosslessMatching.normalizeDurationSec(obj["duration"]?.primOrNull?.intOrNull ?: 0)
                val candIsrc = obj["isrc"]?.primOrNull?.contentOrNull
                val sc = LosslessMatching.scoreMatch(track, fullTitle, artist, dur, candIsrc)
                if (sc >= 0.56) {
                    val catBits = obj["maximum_bit_depth"]?.primOrNull?.intOrNull ?: 16
                    rankedAll.add(Triple(id, sc + (if (catBits >= 24) 0.05 else 0.0), dur))
                }
            }
            if (rankedAll.any { it.second >= 0.90 }) break
        }

        val sorted = rankedAll.sortedByDescending { it.second }
        for ((id, _, meta) in sorted.take(3)) {
            for (qTier in listOf("27", "7", "6")) {
                val streamReq = Request.Builder()
                    .url("https://arcod.xyz/api/player/stream/$id?quality=$qTier")
                    .header("User-Agent", YtmEngine.VISIONOS_UA)
                    .header("Accept", "application/json")
                    .build()
                val streamData = runCatching {
                    fastHttp.newCall(streamReq).execute().use { resp ->
                        recordQobuzRateLimit(resp)
                        if (!resp.isSuccessful) return@use null
                        val raw = resp.body?.string() ?: return@use null
                        val root = json.parseToJsonElement(raw).objOrNull ?: return@use null
                        root["data"]?.objOrNull ?: root
                    }
                }.getOrNull()
                checkQobuzRateLimit()
                if (streamData == null) continue

                if (streamData["sample"]?.primOrNull?.booleanOrNull == true ||
                    streamData["preview"]?.primOrNull?.booleanOrNull == true ||
                    streamData["encrypted"]?.primOrNull?.booleanOrNull == true
                ) continue

                val url = streamData["url"]?.primOrNull?.contentOrNull
                    ?: streamData["streamUrl"]?.primOrNull?.contentOrNull
                    ?: streamData["downloadUrl"]?.primOrNull?.contentOrNull
                    ?: continue
                if (!url.startsWith("https://") || url.contains(".mpd", ignoreCase = true)) continue

                val probed = probeFlacHeader(
                    url = url,
                    durSec = meta.takeIf { it > 0 } ?: track.effectiveDurationSec,
                    sourceId = AudioSourceId.QOBUZ_HIRES,
                    sourceLabel = "Qobuz Hi-Res"
                )
                if (probed != null) return probed
            }
        }
        return null
    }

    private fun recordQobuzRateLimit(response: okhttp3.Response) {
        if (response.code != 429) return
        val elapsed = android.os.SystemClock.elapsedRealtime()
        val waitMs = response.header("Retry-After")?.trim()?.toLongOrNull()?.coerceIn(1, (Long.MAX_VALUE - elapsed) / 1000)?.times(1000)
            ?: response.headers.getDate("Retry-After")?.let { (it.time - System.currentTimeMillis()).coerceAtLeast(1000) }
            ?: 60_000L
        val retryAt = elapsed + waitMs
        qobuzRetryAtMs.updateAndGet { maxOf(it, retryAt) }
    }

    private fun checkQobuzRateLimit() {
        if (android.os.SystemClock.elapsedRealtime() < qobuzRetryAtMs.get()) {
            error("Qobuz đang giới hạn yêu cầu (HTTP 429)")
        }
    }

    private fun tryMonochromeFlac(track: TrackItem): ResolvedAudio? {
        val queries = buildQueries(track)
        if (queries.isEmpty()) return null

        val bases = listOf("https://apiv2.monochrome.st/default", "https://tracks.monochrome.st")
        for (base in bases) {
            val seenIds = HashSet<String>()
            val rankedAll = mutableListOf<Triple<String, Double, Int>>()

            for (q in queries.take(2)) {
                val searchReq = Request.Builder()
                    .url("$base/search/tracks?q=${enc(q)}&limit=12")
                    .header("User-Agent", YtmEngine.VISIONOS_UA)
                    .header("Accept", "application/json")
                    .build()

                val candidates = runCatching {
                    fastHttp.newCall(searchReq).execute().use { resp ->
                        if (!resp.isSuccessful) return@use emptyList()
                        val raw = resp.body?.string() ?: return@use emptyList()
                        val el = json.parseToJsonElement(raw)
                        when (el) {
                            is JsonObject -> (el["tracks"] ?: el["items"] ?: el["data"] ?: el["results"])?.arrOrNull
                                ?.mapNotNull { it as? JsonObject }.orEmpty()
                            else -> el.arrOrNull?.mapNotNull { it as? JsonObject }.orEmpty()
                        }
                    }
                }.getOrElse { emptyList() }

                for (obj in candidates) {
                    if (obj["playable"]?.primOrNull?.booleanOrNull == false) continue
                    val id = obj["id"]?.primOrNull?.contentOrNull
                        ?: obj["trackId"]?.primOrNull?.contentOrNull
                        ?: obj["track_id"]?.primOrNull?.contentOrNull.orEmpty()
                    if (id.isBlank() || !seenIds.add(id)) continue

                    val title = obj["title"]?.primOrNull?.contentOrNull.orEmpty()
                    val artist = obj["artist"]?.primOrNull?.contentOrNull
                        ?: (obj["artists"] as? JsonArray)?.firstOrNull()?.objOrNull?.get("name")?.primOrNull?.contentOrNull
                        ?: (obj["artistNames"] as? JsonArray)?.mapNotNull { it.primOrNull?.contentOrNull }?.joinToString(", ")
                        ?: obj["artistName"]?.primOrNull?.contentOrNull.orEmpty()
                    val rawDur = obj["duration"]?.primOrNull?.intOrNull
                        ?: obj["duration_sec"]?.primOrNull?.intOrNull
                        ?: 0
                    val dur = LosslessMatching.normalizeDurationSec(rawDur)
                    val candIsrc = obj["isrc"]?.primOrNull?.contentOrNull
                    val sc = LosslessMatching.scoreMatch(track, title, artist, dur, candIsrc)
                    if (sc >= 0.54) rankedAll.add(Triple(id, sc, dur))
                }
                if (rankedAll.any { it.second >= 0.90 }) break
            }

            val ranked = rankedAll.sortedByDescending { it.second }
            for ((id, _, durSec) in ranked.take(2)) {
                val trackUrl = "$base/track/$id"
                val direct = probeFlacHeader(
                    url = trackUrl,
                    durSec = if (durSec > 0) durSec else track.effectiveDurationSec,
                    sourceId = AudioSourceId.MONOCHROME,
                    sourceLabel = "Monochrome FLAC"
                )
                if (direct != null) return direct

                // Handle JSON redirect payload if Monochrome endpoint returns JSON instead of raw stream
                val jsonStreamUrl = runCatching {
                    val req = Request.Builder()
                        .url(trackUrl)
                        .header("User-Agent", YtmEngine.VISIONOS_UA)
                        .header("Accept", "application/json")
                        .build()
                    fastHttp.newCall(req).execute().use { resp ->
                        if (!resp.isSuccessful) return@use null
                        val raw = resp.body?.string() ?: return@use null
                        val root = json.parseToJsonElement(raw).objOrNull ?: return@use null
                        val dataObj = root["data"]?.objOrNull ?: root
                        dataObj["url"]?.primOrNull?.contentOrNull
                            ?: dataObj["streamUrl"]?.primOrNull?.contentOrNull
                            ?: dataObj["downloadUrl"]?.primOrNull?.contentOrNull
                    }
                }.getOrNull()
                if (!jsonStreamUrl.isNullOrBlank() && jsonStreamUrl.startsWith("http")) {
                    val probed = probeFlacHeader(
                        url = jsonStreamUrl,
                        durSec = if (durSec > 0) durSec else track.effectiveDurationSec,
                        sourceId = AudioSourceId.MONOCHROME,
                        sourceLabel = "Monochrome FLAC"
                    )
                    if (probed != null) return probed
                }
            }
        }
        return null
    }

    private fun probeFlacHeader(
        url: String,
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
                val sizeBytes = parseTotalBytesFromHeaders(resp.header("Content-Range"), resp.header("Content-Length"))
                val format = flacStreamInfo(resp.peekBody(42).bytes()) ?: return@use null
                val measuredMs = format.totalSamples * 1000 / format.sampleRate
                if (durSec > 0 && measuredMs > 0 && abs(measuredMs - durSec * 1000L) > 10_000L) {
                    return@use null
                }
                ResolvedAudio(
                    url = finalUrl,
                    codec = "FLAC",
                    lossless = true,
                    bitDepth = format.bitDepth,
                    sampleRate = format.sampleRate,
                    sourceLabel = sourceLabel,
                    sourceId = sourceId,
                    durationMs = measuredMs.takeIf { it > 0 } ?: (durSec * 1000L),
                    sizeBytes = sizeBytes,
                    channels = format.channels,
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

        // 1. Primary fast catalog search: music.163.com cloudsearch (~430ms)
        for (q in queries.take(2)) {
            val searchReq = Request.Builder()
                .url("https://music.163.com/api/cloudsearch/pc?s=${enc(q)}&type=1&limit=10&offset=0")
                .header("User-Agent", YtmEngine.VISIONOS_UA)
                .header("Referer", "https://music.163.com/")
                .header("Accept", "application/json")
                .build()

            val songs = runCatching {
                fastHttp.newCall(searchReq).execute().use { resp ->
                    if (!resp.isSuccessful) return@use emptyList()
                    val raw = resp.body?.string() ?: return@use emptyList()
                    val root = json.parseToJsonElement(raw).objOrNull ?: return@use emptyList()
                    root["result"]?.objOrNull?.get("songs")?.arrOrNull
                        ?.mapNotNull { it as? JsonObject }.orEmpty()
                }
            }.getOrElse { emptyList() }

            for (obj in songs) {
                val id = obj["id"]?.primOrNull?.contentOrNull.orEmpty()
                if (id.isBlank() || !seenIds.add(id)) continue
                val title = obj["name"]?.primOrNull?.contentOrNull.orEmpty()
                val artists = ((obj["ar"] as? JsonArray) ?: (obj["artists"] as? JsonArray))
                    ?.mapNotNull { it.objOrNull?.get("name")?.primOrNull?.contentOrNull }
                    ?.joinToString(", ").orEmpty()
                val durSec = LosslessMatching.normalizeDurationSec(
                    obj["dt"]?.primOrNull?.intOrNull ?: obj["duration"]?.primOrNull?.intOrNull ?: 0
                )
                val sc = LosslessMatching.scoreMatch(track, title, artists, durSec)
                if (sc >= 0.56) rankedAll.add(Triple(id, sc, durSec))
            }
            if (rankedAll.any { it.second >= 0.88 }) break
        }

        // 2. Fallback catalog search via GDStudio if direct NetEase returned nothing
        if (rankedAll.isEmpty()) {
            for (q in queries.take(2)) {
                val searchReq = Request.Builder()
                    .url("https://music-api.gdstudio.xyz/api.php?types=search&source=netease&name=${enc(q)}&count=8&pages=1")
                    .header("User-Agent", YtmEngine.VISIONOS_UA)
                    .build()

                val candidates = runCatching {
                    fastHttp.newCall(searchReq).execute().use { resp ->
                        if (!resp.isSuccessful) return@use emptyList()
                        val raw = resp.body?.string() ?: return@use emptyList()
                        json.parseToJsonElement(raw).arrOrNull?.mapNotNull { it as? JsonObject }.orEmpty()
                    }
                }.getOrElse { emptyList() }

                for (obj in candidates) {
                    val id = obj["id"]?.primOrNull?.contentOrNull.orEmpty()
                    if (id.isBlank() || !seenIds.add(id)) continue
                    val title = obj["name"]?.primOrNull?.contentOrNull.orEmpty()
                    val artists = (obj["artist"] as? JsonArray)
                        ?.mapNotNull { it.primOrNull?.contentOrNull }
                        ?.joinToString(", ").orEmpty()
                    val sc = LosslessMatching.scoreMatch(track, title, artists, 0)
                    if (sc >= 0.56) rankedAll.add(Triple(id, sc, 0))
                }
                if (rankedAll.any { it.second >= 0.88 }) break
            }
        }

        val topCandidates = rankedAll.sortedByDescending { it.second }.take(2)
        var lossyFallback: ResolvedAudio? = null
        for (br in listOf(999, 320)) {
            for ((bestId, _, candDurSec) in topCandidates) {
                val durSec = candDurSec.takeIf { it > 0 } ?: track.effectiveDurationSec
                val urlReq = Request.Builder()
                    .url("https://music-api.gdstudio.xyz/api.php?types=url&source=netease&id=$bestId&br=$br")
                    .header("User-Agent", YtmEngine.VISIONOS_UA)
                    .build()
                val resolved = runCatching {
                    fastHttp.newCall(urlReq).execute().use { resp ->
                        if (!resp.isSuccessful) return@use null
                        val raw = resp.body?.string() ?: return@use null
                        val obj = json.parseToJsonElement(raw).objOrNull ?: return@use null
                        val url = obj["url"]?.primOrNull?.contentOrNull?.replace("^http://".toRegex(RegexOption.IGNORE_CASE), "https://")
                            ?: return@use null
                        if (!url.startsWith("https://")) return@use null
                        val size = obj["size"]?.primOrNull?.longOrNull ?: 0L
                        val actualBr = obj["br"]?.primOrNull?.intOrNull ?: br
                        // Guard against 30s VIP preview clips
                        if (size in 1L..600_000L) return@use null
                        if (durSec > 65 && size > 0L && actualBr > 0) {
                            val estSec = (size * 8.0) / (actualBr * 1000.0)
                            if (estSec < 48.0) return@use null
                        }
                        val flacHint = url.contains(".flac", true) || actualBr >= 740
                        val flac = if (br == 999 || flacHint) probeFlacHeader(
                            url = url,
                            durSec = durSec,
                            sourceId = AudioSourceId.NETEASE,
                            sourceLabel = "NetEase FLAC"
                        ) else null
                        if (flac != null || flacHint) {
                            flac
                        } else {
                            if (!probeDirectAudioUrl(url)) return@use null
                            ResolvedAudio(
                                url = url,
                                codec = "MP3",
                                lossless = false,
                                bitrateKbps = if (actualBr > 0) actualBr else 320,
                                sourceLabel = "NetEase HQ",
                                sourceId = AudioSourceId.NETEASE,
                                durationMs = durSec * 1000L,
                                sizeBytes = size.takeIf { it > 0L },
                                streamHost = hostOf(url)
                            )
                        }
                    }
                }.getOrNull()
                if (resolved?.lossless == true) return resolved
                if ((resolved?.bitrateKbps ?: 0) > (lossyFallback?.bitrateKbps ?: 0)) lossyFallback = resolved
            }
        }
        return lossyFallback
    }

    private fun tryQqMusic(track: TrackItem): ResolvedAudio? {
        val queries = buildQueries(track)
        val q = queries.firstOrNull() ?: return null
        val jsonMedia = "application/json; charset=utf-8".toMediaType()
        val guid = "7890123456"

        val searchBody = buildJsonObject {
            putJsonObject("comm") {
                put("ct", 24)
                put("cv", 0)
            }
            putJsonObject("req") {
                put("module", "music.search.SearchCgiService")
                put("method", "DoSearchForQQMusicDesktop")
                putJsonObject("param") {
                    put("grp", 1)
                    put("num_per_page", 10)
                    put("page_num", 1)
                    put("query", q)
                    put("search_type", 0)
                }
            }
        }.toString()

        val searchReq = Request.Builder()
            .url("https://u.y.qq.com/cgi-bin/musicu.fcg")
            .post(searchBody.toRequestBody(jsonMedia))
            .header("User-Agent", YtmEngine.VISIONOS_UA)
            .header("Referer", "https://y.qq.com/")
            .header("Origin", "https://y.qq.com")
            .build()

        val songList = runCatching {
            fastHttp.newCall(searchReq).execute().use { resp ->
                if (!resp.isSuccessful) return@use emptyList()
                val raw = resp.body?.string() ?: return@use emptyList()
                val root = json.parseToJsonElement(raw).objOrNull ?: return@use emptyList()
                root["req"]?.objOrNull?.get("data")?.objOrNull?.get("body")?.objOrNull
                    ?.get("song")?.objOrNull?.get("list")?.arrOrNull
                    ?.mapNotNull { it as? JsonObject }.orEmpty()
            }
        }.getOrElse { emptyList() }

        val ranked = songList.mapNotNull { obj ->
            val mid = obj["mid"]?.primOrNull?.contentOrNull.orEmpty()
            if (mid.isBlank()) return@mapNotNull null
            val mediaMid = obj["file"]?.objOrNull?.get("media_mid")?.primOrNull?.contentOrNull ?: mid
            val baseTitle = obj["title"]?.primOrNull?.contentOrNull
                ?: obj["name"]?.primOrNull?.contentOrNull.orEmpty()
            val subTitle = obj["subtitle"]?.primOrNull?.contentOrNull?.takeIf { it.isNotBlank() }
            val fullTitle = if (subTitle != null) "$baseTitle ($subTitle)" else baseTitle
            val singers = (obj["singer"] as? JsonArray)
                ?.mapNotNull { it.objOrNull?.get("name")?.primOrNull?.contentOrNull }
                ?.joinToString(", ").orEmpty()
            val durSec = LosslessMatching.normalizeDurationSec(obj["interval"]?.primOrNull?.intOrNull ?: 0)
            val sc = LosslessMatching.scoreMatch(track, fullTitle, singers, durSec)
            if (sc >= 0.56) Triple(Triple(mid, mediaMid, durSec), sc, fullTitle) else null
        }.sortedByDescending { it.second }

        val picked = ranked.firstOrNull()?.first ?: return null
        val (mid, mediaMid, durSec) = picked

        val tiers = listOf(
            Triple("F000", ".flac", true),
            Triple("M800", ".mp3", false),
            Triple("C400", ".m4a", false)
        )
        val filenames = tiers.map { (prefix, ext, _) -> "$prefix$mediaMid$ext" }

        val vkeyBody = buildJsonObject {
            putJsonObject("comm") {
                put("ct", 24)
                put("cv", 0)
            }
            putJsonObject("req_0") {
                put("module", "music.vkey.GetVkey")
                put("method", "UrlGetVkey")
                putJsonObject("param") {
                    put("uin", "0")
                    put("guid", guid)
                    put("songmid", buildJsonArray { repeat(filenames.size) { add(kotlinx.serialization.json.JsonPrimitive(mid)) } })
                    put("filename", buildJsonArray { filenames.forEach { add(kotlinx.serialization.json.JsonPrimitive(it)) } })
                    put("songtype", buildJsonArray { repeat(filenames.size) { add(kotlinx.serialization.json.JsonPrimitive(0)) } })
                    put("ctx", 0)
                    put("loginflag", 1)
                    put("platform", "20")
                }
            }
        }.toString()

        val vkeyReq = Request.Builder()
            .url("https://u.y.qq.com/cgi-bin/musicu.fcg")
            .post(vkeyBody.toRequestBody(jsonMedia))
            .header("User-Agent", YtmEngine.VISIONOS_UA)
            .header("Referer", "https://y.qq.com/")
            .header("Origin", "https://y.qq.com")
            .build()

        val vData = runCatching {
            fastHttp.newCall(vkeyReq).execute().use { resp ->
                if (!resp.isSuccessful) return@use null
                val raw = resp.body?.string() ?: return@use null
                val root = json.parseToJsonElement(raw).objOrNull ?: return@use null
                root["req_0"]?.objOrNull?.get("data")?.objOrNull
            }
        }.getOrNull() ?: return null

        val midUrlInfo = vData["midurlinfo"]?.arrOrNull ?: return null
        val rawSip = (vData["sip"] as? JsonArray)?.firstOrNull()?.primOrNull?.contentOrNull
            ?.trimEnd('/')?.replace("^http://".toRegex(RegexOption.IGNORE_CASE), "https://")
        val hostBase = rawSip?.takeIf { it.startsWith("https://") } ?: "https://isure.stream.qqmusic.qq.com"

        for (i in 0 until minOf(midUrlInfo.size, tiers.size)) {
            val purl = midUrlInfo[i].objOrNull?.get("purl")?.primOrNull?.contentOrNull.orEmpty()
            if (purl.isBlank()) continue
            if (Regex("""\.(?:mflac|mgg|mmp4|mnac)""", RegexOption.IGNORE_CASE).containsMatchIn(purl)) continue
            val (_, ext, isFlacTier) = tiers[i]
            val fullUrl = if (purl.startsWith("http", ignoreCase = true)) {
                purl.replace("^http://".toRegex(RegexOption.IGNORE_CASE), "https://")
            } else {
                "$hostBase/${purl.trimStart('/')}"
            }
            val effDur = if (durSec > 0) durSec else track.effectiveDurationSec
            if (isFlacTier) {
                val probed = probeFlacHeader(
                    url = fullUrl,
                    durSec = effDur,
                    sourceId = AudioSourceId.QQ_MUSIC,
                    sourceLabel = "QQ Music FLAC"
                )
                if (probed != null) return probed
            } else if (probeDirectAudioUrl(fullUrl)) {
                return ResolvedAudio(
                    url = fullUrl,
                    codec = if (ext == ".m4a") "AAC" else "MP3",
                    lossless = false,
                    bitrateKbps = if (ext == ".mp3") 320 else 192,
                    sourceLabel = "QQ Music HQ",
                    sourceId = AudioSourceId.QQ_MUSIC,
                    durationMs = effDur * 1000L,
                    streamHost = hostOf(fullUrl)
                )
            }
        }
        return null
    }

    private fun tryJioSaavnHq(track: TrackItem): ResolvedAudio? {
        val queries = buildQueries(track)
        if (queries.isEmpty()) return null

        // 1. Direct JioSaavn API + DES-ECB decrypt (works even if gdstudio mirror is down)
        for (q in queries.take(2)) {
            val directReq = Request.Builder()
                .url("https://www.jiosaavn.com/api.php?__call=search.getResults&_format=json&_marker=0&api_version=4&ctx=web6dot0&p=1&n=10&q=${enc(q)}")
                .header("User-Agent", YtmEngine.VISIONOS_UA)
                .header("Accept", "application/json")
                .build()

            val items = runCatching {
                fastHttp.newCall(directReq).execute().use { resp ->
                    if (!resp.isSuccessful) return@use emptyList()
                    val raw = resp.body?.string() ?: return@use emptyList()
                    val root = json.parseToJsonElement(raw).objOrNull ?: return@use emptyList()
                    root["results"]?.arrOrNull?.mapNotNull { it as? JsonObject }.orEmpty()
                }
            }.getOrElse { emptyList() }

            val best = items.mapNotNull { obj ->
                val title = obj["title"]?.primOrNull?.contentOrNull
                    ?: obj["song"]?.primOrNull?.contentOrNull.orEmpty()
                val more = obj["more_info"]?.objOrNull
                val encUrl = more?.get("encrypted_media_url")?.primOrNull?.contentOrNull
                    ?: obj["encrypted_media_url"]?.primOrNull?.contentOrNull.orEmpty()
                if (title.isBlank() || encUrl.isBlank()) return@mapNotNull null

                val artist = (more?.get("artistMap")?.objOrNull?.get("primary_artists") as? JsonArray)
                    ?.mapNotNull { it.objOrNull?.get("name")?.primOrNull?.contentOrNull }
                    ?.joinToString(", ")
                    ?.takeIf { it.isNotBlank() }
                    ?: obj["primary_artists"]?.primOrNull?.contentOrNull
                    ?: obj["subtitle"]?.primOrNull?.contentOrNull?.substringBefore(" - ")
                    ?: ""
                val durSec = LosslessMatching.normalizeDurationSec(
                    more?.get("duration")?.primOrNull?.contentOrNull?.toIntOrNull()
                        ?: obj["duration"]?.primOrNull?.contentOrNull?.toIntOrNull()
                        ?: 0
                )
                val is320 = more?.get("320kbps")?.primOrNull?.contentOrNull.equals("true", ignoreCase = true) ||
                    obj["320kbps"]?.primOrNull?.contentOrNull.equals("true", ignoreCase = true)
                val sc = LosslessMatching.scoreMatch(track, title, artist, durSec)
                if (sc >= 0.62) Triple(Triple(encUrl, is320, durSec), sc, title) else null
            }.maxByOrNull { it.second }?.first

            if (best != null) {
                val (encUrl, is320, durSec) = best
                val decrypted = LosslessMatching.saavnDecryptUrl(encUrl)
                if (!decrypted.isNullOrBlank()) {
                    val urlsToTry = buildList {
                        if (is320) add(decrypted.replace(Regex("""_(?:96|160)\.(mp4|m4a)""", RegexOption.IGNORE_CASE), "_320.$1"))
                        add(decrypted.replace(Regex("""_96\.(mp4|m4a)""", RegexOption.IGNORE_CASE), "_160.$1"))
                        add(decrypted)
                    }.distinct()
                    for ((idx, candUrl) in urlsToTry.withIndex()) {
                        if (probeDirectAudioUrl(candUrl)) {
                            val kbps = when {
                                candUrl.contains("_320.") || (is320 && idx == 0) -> 320
                                candUrl.contains("_160.") -> 160
                                else -> 128
                            }
                            return ResolvedAudio(
                                url = candUrl,
                                codec = "AAC",
                                lossless = false,
                                bitrateKbps = kbps,
                                sourceLabel = "JioSaavn Direct HQ",
                                sourceId = AudioSourceId.JIOSAAVN,
                                durationMs = (durSec.takeIf { it > 0 } ?: track.effectiveDurationSec) * 1000L,
                                streamHost = hostOf(candUrl)
                            )
                        }
                    }
                }
            }
        }

        // 2. Fallback via GDStudio mirror if direct JioSaavn missed
        val q = queries.first()
        val searchReq = Request.Builder()
            .url("https://music-api.gdstudio.xyz/api.php?types=search&source=jiosaavn&name=${enc(q)}&count=5&pages=1")
            .header("User-Agent", YtmEngine.VISIONOS_UA)
            .build()

        val candidates = runCatching {
            fastHttp.newCall(searchReq).execute().use { resp ->
                if (!resp.isSuccessful) return@use emptyList()
                val raw = resp.body?.string() ?: return@use emptyList()
                json.parseToJsonElement(raw).arrOrNull?.mapNotNull { it as? JsonObject }.orEmpty()
            }
        }.getOrElse { emptyList() }
        val ranked = candidates
            .map { obj ->
                val title = obj["name"]?.primOrNull?.contentOrNull.orEmpty()
                val artists = (obj["artist"] as? JsonArray)
                    ?.mapNotNull { it.primOrNull?.contentOrNull }
                    ?.joinToString(", ").orEmpty()
                val id = obj["id"]?.primOrNull?.contentOrNull.orEmpty()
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
                val obj = json.parseToJsonElement(raw).objOrNull ?: return@use null
                val url = obj["url"]?.primOrNull?.contentOrNull ?: return@use null
                if (!url.startsWith("http")) return@use null
                val size = obj["size"]?.primOrNull?.longOrNull ?: 0L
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

    private fun probeDirectAudioUrl(url: String): Boolean {
        val req = Request.Builder()
            .url(url)
            .header("Range", "bytes=0-31")
            .header("User-Agent", YtmEngine.VISIONOS_UA)
            .build()
        return runCatching {
            fastHttp.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful && resp.code != 206) return@use false
                val ctype = resp.header("Content-Type").orEmpty()
                if (ctype.contains("text/html", ignoreCase = true) || ctype.contains("json", ignoreCase = true)) {
                    return@use false
                }
                val head = resp.peekBody(32).bytes()
                head.isNotEmpty() && !(head.size >= 5 && head[0] == '<'.code.toByte())
            }
        }.getOrDefault(false)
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
        if (mainArtist.isNotBlank()) {
            list.add("$bare $mainArtist")
            val foldedTitle = norm(bare)
            val foldedArtist = norm(mainArtist)
            if (foldedTitle.isNotBlank() && foldedArtist.isNotBlank()) {
                val foldedQuery = "$foldedTitle $foldedArtist"
                if (!foldedQuery.equals("$bare $mainArtist", ignoreCase = true)) {
                    list.add(foldedQuery)
                }
            }
        }
        if (featArtist.isNotBlank() && !featArtist.equals(mainArtist, ignoreCase = true)) {
            list.add("$bare $featArtist")
        }
        list.add(bare)
        return list.toList()
    }

    fun saavnDecryptUrl(encryptedBase64: String): String? {
        val trimmed = encryptedBase64.trim()
        if (trimmed.isEmpty()) return null
        return runCatching {
            val cipherBytes = Base64.getDecoder().decode(trimmed)
            val keySpec = SecretKeySpec("38346591".toByteArray(StandardCharsets.US_ASCII), "DES")
            val cipher = Cipher.getInstance("DES/ECB/PKCS5Padding")
            cipher.init(Cipher.DECRYPT_MODE, keySpec)
            val plain = String(cipher.doFinal(cipherBytes), StandardCharsets.UTF_8).trim()
            if (plain.startsWith("http://", ignoreCase = true)) {
                "https://" + plain.substring(7)
            } else if (plain.startsWith("https://", ignoreCase = true)) {
                plain
            } else null
        }.getOrNull()
    }

    fun scoreMatch(
        target: TrackItem,
        candTitle: String,
        candArtist: String,
        candDurSec: Int,
        candIsrc: String? = null
    ): Double {
        val targetDur = target.effectiveDurationSec
        val candidateDur = normalizeDurationSec(candDurSec)
        val durationDiff = if (targetDur > 0 && candidateDur > 0) abs(targetDur - candidateDur) else null
        if (durationDiff != null && durationDiff > 10) return 0.0

        val expectedIsrc = recordingCode(target.isrc)
        val actualIsrc = recordingCode(candIsrc)
        if (expectedIsrc != null && actualIsrc != null) {
            return if (expectedIsrc == actualIsrc) 1.0 else 0.0
        }

        val artist = norm(primaryCredit(target.artist))
        val title = recordingTitle(target.title, artist)
        val candidateTitle = recordingTitle(candTitle, artist)
        if (title.isEmpty() || title != candidateTitle) return 0.0

        val credits = candArtist.split(',', ';', '、')
        if (artist.isEmpty() || credits.none { norm(it.trim().replace(topicSuffix, "")) == artist }) return 0.0

        // Rank already accepted recordings, giving priority to candidates with measured duration.
        return when (durationDiff) {
            null -> 0.80
            in 0..3 -> 0.97
            else -> 0.90
        }
    }

    private val isrcPattern = Regex("[A-Z]{2}[A-Z0-9]{3}[0-9]{7}")
    private val topicSuffix = Regex("""\s+-\s+topic$""", RegexOption.IGNORE_CASE)
    private val decorativeTag = Regex(
        """\s*[\[(](?:(?:official\s+)?(?:music\s+)?(?:video|audio)|(?:official\s+)?(?:lyric(?:s)?(?:\s+video)?|visualizer|mv))[\])]""",
        RegexOption.IGNORE_CASE
    )

    private fun recordingTitle(title: String, artist: String): String {
        val parts = title.split(" - ", limit = 2)
        val actualTitle = if (parts.size == 2 && artist.isNotEmpty() &&
            norm(stripFeaturing(cleanTitle(parts[0]))) == artist) parts[1] else title
        return norm(stripFeaturing(cleanTitle(actualTitle)))
    }

    private fun recordingCode(value: String?): String? = value
        ?.filterNot { it.isWhitespace() || it == '-' }
        ?.uppercase(java.util.Locale.ROOT)
        ?.takeIf { isrcPattern.matches(it) }

    private fun primaryCredit(credit: String): String = credit
        .substringBefore(',').substringBefore(';').substringBefore('、').trim().replace(topicSuffix, "")

    fun normalizeDurationSec(raw: Int): Int =
        if (raw > 5400) (raw + 500) / 1000 else raw

    fun cleanTitle(t: String): String = t.replace(decorativeTag, "").trim()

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

    fun buildYouTubeFallbackQueries(track: TrackItem): List<String> {
        val bare = stripFeaturing(cleanTitle(track.title))
        if (bare.isBlank()) return emptyList()
        val artists = track.artist
            .split(',', ';', '、')
            .map { it.trim() }
            .filter { it.isNotBlank() }
        val out = LinkedHashSet<String>()
        artists.firstOrNull()?.let { out.add("$bare $it") }
        val core = bare.substringBefore(" - ").substringBefore(" (").trim()
        if (core.isNotBlank() && !core.equals(bare, ignoreCase = true)) {
            artists.firstOrNull()?.let { out.add("$core $it") }
            if (artists.size > 1) out.add("$core ${artists[1]}")
        }
        if (artists.size > 1) out.add("$bare ${artists[1]}")
        out.add(bare)
        return out.toList()
    }

    fun scoreYouTubeFallback(
        target: TrackItem,
        candTitle: String,
        candArtist: String,
        candDurSec: Int
    ): Double {
        if (hasYouTubeVersionConflict(target.title, candTitle)) return 0.0
        val targetDur = target.effectiveDurationSec
        val candDur = normalizeDurationSec(candDurSec)
        val durDiff = if (targetDur > 0 && candDur > 0) abs(targetDur - candDur) else null
        if (targetDur >= 45 && candDur > 0 && (candDur > targetDur * 2 + 30 || candDur - targetDur > 90)) return 0.0
        if (durDiff != null && durDiff > 45) return 0.0

        val targetArtists = target.artist
            .split(',', ';', '、', '&')
            .map { norm(it.trim().replace(topicSuffix, "")) }
            .filter { it.isNotBlank() }
        val candArtists = candArtist
            .split(',', ';', '、', '&')
            .map { norm(it.trim().replace(topicSuffix, "")) }
            .filter { it.isNotBlank() }
        val candTitleNorm = norm(stripFeaturing(cleanTitle(candTitle)))
        val targetTitleNorm = norm(stripFeaturing(cleanTitle(target.title)))
        if (targetTitleNorm.isEmpty() || candTitleNorm.isEmpty()) return 0.0

        val artistMatch = targetArtists.any { ta ->
            candArtists.any { ca -> ca == ta || ca.contains(ta) || ta.contains(ca) } ||
                candTitleNorm.contains(ta)
        }
        val titleExact = candTitleNorm == targetTitleNorm
        val titleContains = candTitleNorm.contains(targetTitleNorm) || targetTitleNorm.contains(candTitleNorm)
        val targetCore = norm(stripFeaturing(cleanTitle(target.title.substringBefore(" - ").substringBefore(" ("))))
        val coreContains = targetCore.length >= 4 && candTitleNorm.contains(targetCore)

        val acronym = targetTitleNorm.split(' ').filter { it.isNotEmpty() }.map { it.first() }.joinToString("")
        val acronymMatch = acronym.length >= 4 && candTitleNorm.split(' ').any { it == acronym }

        if (!artistMatch) return 0.0
        val base = when {
            titleExact -> 0.88
            titleContains -> 0.76
            coreContains -> 0.68
            acronymMatch -> 0.65
            else -> return 0.0
        }
        val durBonus = when (durDiff) {
            null -> 0.0
            in 0..5 -> 0.08
            in 6..15 -> 0.04
            else -> -0.05
        }
        return (base + durBonus).coerceIn(0.0, 0.96)
    }

    private fun hasYouTubeVersionConflict(targetTitle: String, candTitle: String): Boolean {
        val t = norm(targetTitle)
        val c = norm(candTitle)
        val markers = listOf("remix", "sped up", "speed up", "slowed", "nightcore", "karaoke", "instrumental", "cover", "live", "8d", "bass boosted")
        for (m in markers) {
            val inTarget = t.contains(m)
            val inCand = c.contains(m)
            if (inCand && !inTarget) return true
        }
        return false
    }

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
