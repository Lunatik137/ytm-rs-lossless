package com.ytmrs.lossless.player

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import com.ytmrs.lossless.data.TrackItem
import com.ytmrs.lossless.data.TransitionMode
import com.ytmrs.lossless.data.YtmEngine
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.nio.ByteOrder
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.*

data class BeatAnalysis(
    val bpm: Float? = null,
    val confidence: Float = 0f,
    val beatPhaseMs: Int = 0,
    val beatPeriodMs: Int = 0,
    val leadingSilenceMs: Int = 0,
    val trailingSilenceMs: Int = 0,
    val naturalFadeMs: Int = 0
)

enum class MixPlanKind {
    GAPLESS_SEQUENTIAL_ALBUM,
    GAPLESS_REPEAT_ONE,
    BEAT_MATCH,
    SHORT_EQUAL_POWER_FALLBACK,
    CROSSFADE,
    STANDARD_CUT
}

data class AutoMixPlan(
    val kind: MixPlanKind,
    val blendMs: Int,
    val entrySkipMs: Int,
    val initialTempoRatio: Float,
    val effectiveBBpm: Float?,
    val matched: Boolean
)

enum class MixLifecycleState {
    IDLE,
    PREPARING,
    READY,
    MIXING,
    COMPLETED,
    CANCELLED
}

data class MixPrepareToken(
    val fromId: String,
    val toId: String,
    val queueVersion: Long
)

data class FluxBeatResult(
    val bpm: Float?,
    val confidence: Float,
    val beatPhaseMs: Int
)

object AutoMixPlanner {
    const val PREPARE_LEAD_MS = 16_000L
    const val SILENCE_DB = -60.0f
    const val WINDOW_MS = 50

    fun estimateBpmWithConfidence(flux: FloatArray, windowMs: Int = WINDOW_MS): FluxBeatResult {
        if (flux.size < 32 || windowMs <= 0) return FluxBeatResult(null, 0f, 0)
        val minLag = (60_000f / (180f * windowMs)).roundToInt().coerceAtLeast(2)
        val maxLag = (60_000f / (65f * windowMs)).roundToInt().coerceAtMost(flux.size / 2)
        if (maxLag <= minLag) return FluxBeatResult(null, 0f, 0)

        var sum = 0f
        for (v in flux) sum += v
        val mean = sum / flux.size
        val centered = FloatArray(flux.size)
        var totalEnergy = 0f
        for (i in flux.indices) {
            val c = (flux[i] - mean).coerceAtLeast(0f)
            centered[i] = c
            totalEnergy += c * c
        }
        if (totalEnergy <= 1e-9f) return FluxBeatResult(null, 0f, 0)

        var bestLag = 0
        var bestScore = 0f
        var secondScore = 0f
        for (lag in minLag..maxLag) {
            var dot = 0f
            val count = centered.size - lag
            for (i in 0 until count) {
                dot += centered[i] * centered[i + lag]
            }
            val scale = centered.size.toFloat() / count.coerceAtLeast(1)
            val norm = (dot / totalEnergy) * sqrt(scale)
            if (norm > bestScore) {
                secondScore = bestScore
                bestScore = norm
                bestLag = lag
            } else if (norm > secondScore && abs(lag - bestLag) > 2) {
                secondScore = norm
            }
        }
        if (bestLag == 0 || bestScore < 0.14f) {
            return FluxBeatResult(null, bestScore.coerceIn(0f, 1f), 0)
        }

        val phaseBins = FloatArray(bestLag)
        for (i in centered.indices) {
            phaseBins[i % bestLag] += centered[i]
        }
        var bestPhaseBin = 0
        var bestPhaseVal = -1f
        for (i in phaseBins.indices) {
            if (phaseBins[i] > bestPhaseVal) {
                bestPhaseVal = phaseBins[i]
                bestPhaseBin = i
            }
        }
        val beatPhaseMs = bestPhaseBin * windowMs

        var bpm = 60_000f / (bestLag * windowMs)
        while (bpm < 75f) bpm *= 2f
        while (bpm > 175f) bpm *= 0.5f
        val margin = (bestScore - secondScore).coerceAtLeast(0f)
        val confidence = (bestScore * 0.75f + margin * 0.5f).coerceIn(0f, 1f)
        return FluxBeatResult(bpm, confidence, beatPhaseMs)
    }

    fun analyzePcmLevels(levelsDb: FloatArray, windowMs: Int = WINDOW_MS, silenceDb: Float = SILENCE_DB): BeatAnalysis {
        if (levelsDb.isEmpty() || windowMs <= 0) return BeatAnalysis()
        var lead = 0
        while (lead < levelsDb.size && levelsDb[lead] <= silenceDb) lead++
        var trail = 0
        while (trail < levelsDb.size && levelsDb[levelsDb.size - 1 - trail] <= silenceDb) trail++

        val activeEnd = (levelsDb.size - trail).coerceAtLeast(0)
        val flux = FloatArray(levelsDb.size)
        var prev = 0f
        for (i in levelsDb.indices) {
            val db = levelsDb[i]
            val amp = if (db <= -90f) 0f else 10f.pow(db / 20f)
            flux[i] = (amp - prev).coerceAtLeast(0f)
            prev = amp
        }

        val (bpm, confidence, rawPhase) = estimateBpmWithConfidence(flux, windowMs)
        val beatPeriodMs = if (bpm != null && bpm > 0f) (60_000f / bpm).roundToInt() else 0

        val activeLen = (activeEnd - lead.coerceAtMost(activeEnd)).coerceAtLeast(0)
        val naturalFadeMs = if (activeLen >= 16) {
            val midCount = (activeLen / 2).coerceAtLeast(1)
            var bodySum = 0f
            for (i in lead until (lead + midCount)) bodySum += levelsDb[i]
            val bodyAvg = bodySum / midCount
            val fadeThresh = bodyAvg - 8.0f
            var fadedTail = 0
            for (i in (activeEnd - 1) downTo lead.coerceAtMost(activeEnd)) {
                if (levelsDb[i] <= fadeThresh) fadedTail++ else break
            }
            fadedTail * windowMs
        } else 0

        return BeatAnalysis(
            bpm = bpm,
            confidence = confidence,
            beatPhaseMs = if (beatPeriodMs > 0) rawPhase % beatPeriodMs else 0,
            beatPeriodMs = beatPeriodMs,
            leadingSilenceMs = lead * windowMs,
            trailingSilenceMs = trail * windowMs,
            naturalFadeMs = naturalFadeMs
        )
    }

    fun isSequentialAlbumPair(curr: TrackItem?, next: TrackItem?, shuffled: Boolean): Boolean {
        if (shuffled || curr == null || next == null || curr.id == next.id) return false
        val albA = curr.album?.trim()?.lowercase().orEmpty()
        val albB = next.album?.trim()?.lowercase().orEmpty()
        if (albA.isEmpty() || albA != albB) return false
        return curr.artist.trim().equals(next.artist.trim(), ignoreCase = true)
    }

    fun matchBpmRatio(bpmA: Float, bpmB: Float): Pair<Float, Float>? {
        if (bpmA !in 60f..190f || bpmB !in 60f..190f) return null
        val candidates = floatArrayOf(bpmA, bpmA * 0.5f, bpmA * 2.0f)
        var bestRatio = 0f
        var bestEff = 0f
        var bestDelta = Float.MAX_VALUE
        for (target in candidates) {
            val ratio = target / bpmB
            if (ratio in 0.92f..1.08f) {
                val delta = abs(ratio - 1f)
                if (delta < bestDelta) {
                    bestDelta = delta
                    bestRatio = ratio
                    bestEff = target
                }
            }
        }
        return if (bestDelta < Float.MAX_VALUE) bestRatio to bestEff else null
    }

    fun automixTransitionMs(baseMs: Int, naturalFadeMs: Int, bpm: Float?): Int {
        val target = baseMs.coerceIn(3500, 9500).toFloat()
        if (naturalFadeMs >= 4200) {
            return naturalFadeMs.coerceIn(3500, 4800)
        }
        if (bpm != null && bpm in 65f..180f) {
            val beatMs = 60_000f / bpm
            var bestMs = target
            var bestDist = Float.MAX_VALUE
            for (beats in floatArrayOf(4f, 8f, 12f, 16f)) {
                val cand = beats * beatMs
                if (cand in 3800f..9500f) {
                    val d = abs(cand - target)
                    if (d < bestDist) {
                        bestDist = d
                        bestMs = cand
                    }
                }
            }
            return bestMs.roundToInt().coerceIn(3500, 9500)
        }
        return target.roundToInt().coerceIn(4000, 8000)
    }

    fun planAutoMix(
        mode: TransitionMode,
        crossfadeSecs: Int,
        repeatOne: Boolean,
        sequentialAlbum: Boolean,
        tailA: BeatAnalysis?,
        headB: BeatAnalysis?,
        remainingAMs: Long,
        headBMaxSeekMs: Int = 8000
    ): AutoMixPlan {
        if (repeatOne) {
            return AutoMixPlan(MixPlanKind.GAPLESS_REPEAT_ONE, 0, 0, 1f, null, false)
        }
        return when (mode) {
            TransitionMode.OFF -> AutoMixPlan(MixPlanKind.STANDARD_CUT, 0, 0, 1f, null, false)
            TransitionMode.CROSSFADE -> {
                val req = crossfadeSecs.coerceIn(1, 12) * 1000
                val blendMs = if (remainingAMs <= 0L) req else req.coerceAtMost(remainingAMs.toInt().coerceAtLeast(500))
                val entrySkip = (headB?.leadingSilenceMs ?: 0).coerceAtMost(headBMaxSeekMs)
                AutoMixPlan(MixPlanKind.CROSSFADE, blendMs, entrySkip, 1f, null, false)
            }
            TransitionMode.AUTOMIX -> {
                if (sequentialAlbum) {
                    return AutoMixPlan(MixPlanKind.GAPLESS_SEQUENTIAL_ALBUM, 0, 0, 1f, null, false)
                }
                val remInt = remainingAMs.coerceIn(0L, Int.MAX_VALUE.toLong()).toInt()
                fun capBlend(ms: Int): Int = when {
                    remInt == 0 -> ms
                    remInt < 1500 -> remInt
                    else -> ms.coerceAtMost(remInt).coerceAtLeast(1500)
                }
                val silenceSkip = (headB?.leadingSilenceMs ?: 0).coerceAtMost(headBMaxSeekMs)
                val naturalFade = tailA?.naturalFadeMs ?: 0

                if (tailA != null && headB != null &&
                    tailA.confidence >= 0.25f && headB.confidence >= 0.25f &&
                    tailA.bpm != null && headB.bpm != null
                ) {
                    val matched = matchBpmRatio(tailA.bpm, headB.bpm)
                    if (matched != null) {
                        val (ratio, effBpm) = matched
                        val baseMs = automixTransitionMs(8000, naturalFade, effBpm)
                        val phaseNudge = headB.beatPhaseMs.coerceAtMost(headB.beatPeriodMs.coerceAtMost(1000))
                        val entrySkip = (silenceSkip + phaseNudge).coerceAtMost(headBMaxSeekMs)
                        return AutoMixPlan(
                            kind = MixPlanKind.BEAT_MATCH,
                            blendMs = capBlend(baseMs),
                            entrySkipMs = entrySkip,
                            initialTempoRatio = ratio,
                            effectiveBBpm = effBpm,
                            matched = true
                        )
                    }
                }
                val fallbackMs = if (naturalFade >= 3500) 3500 else 4200
                AutoMixPlan(
                    kind = MixPlanKind.SHORT_EQUAL_POWER_FALLBACK,
                    blendMs = capBlend(fallbackMs),
                    entrySkipMs = silenceSkip,
                    initialTempoRatio = 1f,
                    effectiveBBpm = tailA?.bpm,
                    matched = false
                )
            }
        }
    }

    /** Equal-power curve with overlap headroom dip (1 - 0.14 * sin(p * PI)) to avoid clipping. */
    fun automixGains(p: Float): Pair<Float, Float> {
        val t = p.coerceIn(0f, 1f)
        val angle = t * (PI.toFloat() / 2f)
        val headroom = 1f - 0.14f * sin(t * PI.toFloat())
        return (cos(angle) * headroom) to (sin(angle) * headroom)
    }

    /** Holds deck B at matched tempo through 55% progress, then smoothly glides back to 1.0x. */
    fun automixTempoAt(p: Float, initialRatio: Float): Float {
        val r = initialRatio.coerceIn(0.92f, 1.08f)
        if (abs(r - 1f) < 0.002f) return 1f
        val t = p.coerceIn(0f, 1f)
        if (t <= 0.55f) return r
        val u = ((t - 0.55f) / 0.45f).coerceIn(0f, 1f)
        val smooth = u * u * (3f - 2f * u)
        return r + (1f - r) * smooth
    }
}

object AudioPcmAnalyzer {
    private val headCache = ConcurrentHashMap<String, BeatAnalysis>()
    private val tailCache = ConcurrentHashMap<String, BeatAnalysis>()

    fun cachedHead(key: String): BeatAnalysis? = headCache[key]
    fun cachedTail(key: String): BeatAnalysis? = tailCache[key]

    suspend fun analyzeHead(key: String, url: String, isHls: Boolean): BeatAnalysis? {
        headCache[key]?.let { return it }
        if (isHls || url.isBlank()) return null
        val analyzed = analyzeSlice(url, startUs = 0L, maxDurationUs = 12_000_000L) ?: return null
        if (headCache.size > 128) headCache.clear()
        headCache[key] = analyzed
        return analyzed
    }

    suspend fun analyzeTail(key: String, url: String, durationMs: Long, isHls: Boolean): BeatAnalysis? {
        tailCache[key]?.let { return it }
        if (isHls || url.isBlank() || durationMs <= 8000L) return null
        val tailLenUs = 16_000_000L
        val durUs = durationMs * 1000L
        val startUs = (durUs - tailLenUs).coerceAtLeast(0L)
        val analyzed = analyzeSlice(url, startUs = startUs, maxDurationUs = tailLenUs) ?: return null
        if (tailCache.size > 128) tailCache.clear()
        tailCache[key] = analyzed
        return analyzed
    }

    private suspend fun analyzeSlice(url: String, startUs: Long, maxDurationUs: Long): BeatAnalysis? =
        withContext(Dispatchers.IO) {
            val extractor = MediaExtractor()
            var codec: MediaCodec? = null
            try {
                if (url.startsWith("http", ignoreCase = true)) {
                    extractor.setDataSource(url, mapOf("User-Agent" to YtmEngine.VISIONOS_UA))
                } else {
                    extractor.setDataSource(url)
                }
                var audioTrack = -1
                var format: MediaFormat? = null
                for (i in 0 until extractor.trackCount) {
                    val fmt = extractor.getTrackFormat(i)
                    val mime = fmt.getString(MediaFormat.KEY_MIME) ?: continue
                    if (mime.startsWith("audio/")) {
                        audioTrack = i
                        format = fmt
                        break
                    }
                }
                val selectedFormat = format ?: return@withContext null
                val mime = selectedFormat.getString(MediaFormat.KEY_MIME) ?: return@withContext null
                extractor.selectTrack(audioTrack)
                if (startUs > 0L) {
                    extractor.seekTo(startUs, MediaExtractor.SEEK_TO_CLOSEST_SYNC)
                }

                codec = MediaCodec.createDecoderByType(mime).apply {
                    configure(selectedFormat, null, null, 0)
                    start()
                }

                val sampleRate = selectedFormat.takeIf { it.containsKey(MediaFormat.KEY_SAMPLE_RATE) }
                    ?.getInteger(MediaFormat.KEY_SAMPLE_RATE)?.coerceAtLeast(8000) ?: 44100
                val channels = selectedFormat.takeIf { it.containsKey(MediaFormat.KEY_CHANNEL_COUNT) }
                    ?.getInteger(MediaFormat.KEY_CHANNEL_COUNT)?.coerceAtLeast(1) ?: 2
                val windowSamples = ((AutoMixPlanner.WINDOW_MS / 1000.0) * sampleRate).roundToInt().coerceAtLeast(1) * channels
                val maxWindows = (maxDurationUs / (AutoMixPlanner.WINDOW_MS * 1000L)).toInt().coerceAtLeast(10)

                val levels = ArrayList<Float>(maxWindows)
                var accSq = 0.0
                var accCount = 0
                val info = MediaCodec.BufferInfo()
                var sawInputEos = false
                var sawOutputEos = false
                val endUs = startUs + maxDurationUs

                while (!sawOutputEos && levels.size < maxWindows) {
                    if (!sawInputEos) {
                        val inIdx = codec.dequeueInputBuffer(10_000L)
                        if (inIdx >= 0) {
                            val inBuf = codec.getInputBuffer(inIdx)
                            val read = if (inBuf != null) extractor.readSampleData(inBuf, 0) else -1
                            if (read < 0) {
                                codec.queueInputBuffer(inIdx, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                                sawInputEos = true
                            } else {
                                val pts = extractor.sampleTime
                                codec.queueInputBuffer(inIdx, 0, read, pts, 0)
                                if (pts >= endUs) {
                                    sawInputEos = true
                                } else {
                                    extractor.advance()
                                }
                            }
                        }
                    }

                    val outIdx = codec.dequeueOutputBuffer(info, 10_000L)
                    if (outIdx >= 0) {
                        if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                            sawOutputEos = true
                        }
                        if (info.size > 0 && levels.size < maxWindows) {
                            val outBuf = codec.getOutputBuffer(outIdx)
                            if (outBuf != null) {
                                outBuf.position(info.offset)
                                outBuf.limit(info.offset + info.size)
                                val shorts = outBuf.order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
                                while (shorts.hasRemaining() && levels.size < maxWindows) {
                                    val s = shorts.get() / 32768f
                                    accSq += s * s
                                    accCount++
                                    if (accCount >= windowSamples) {
                                        val rms = sqrt((accSq / accCount).toFloat()).coerceAtLeast(1e-6f)
                                        levels.add(20f * log10(rms))
                                        accSq = 0.0
                                        accCount = 0
                                    }
                                }
                            }
                        }
                        codec.releaseOutputBuffer(outIdx, false)
                    }
                }
                if (levels.size < 8) return@withContext null
                AutoMixPlanner.analyzePcmLevels(levels.toFloatArray(), AutoMixPlanner.WINDOW_MS, AutoMixPlanner.SILENCE_DB)
            } catch (_: Throwable) {
                null
            } finally {
                runCatching { codec?.stop() }
                runCatching { codec?.release() }
                runCatching { extractor.release() }
            }
        }
}
