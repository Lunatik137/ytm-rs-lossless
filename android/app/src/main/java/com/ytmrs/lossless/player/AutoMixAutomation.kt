package com.ytmrs.lossless.player

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.pow
import kotlin.math.sin
import kotlinx.serialization.Serializable

@Serializable
enum class DjStrategy {
    DRUM_LED_TRANSITION,
    PHRASE_BLEND,
    BASS_HANDOFF,
    VOCAL_HANDOFF,
    VOCAL_CALL_AND_RESPONSE,
    INSTRUMENTAL_BRIDGE,
    HARMONIC_BLEND,
    BUILD_UP_TO_DROP,
    BREAKDOWN_TRANSITION,
    ECHO_OUT,
    FILTER_SWEEP,
    TEMPO_BRIDGE,
    INTELLIGENT_LOOPING
}

@Serializable
data class StemLaneGains(
    val drums: Float = 1f,
    val bass: Float = 1f,
    val vocals: Float = 1f,
    val other: Float = 1f
) {
    companion object {
        val UNITY = StemLaneGains(1f, 1f, 1f, 1f)
    }
}

@Serializable
data class AutomationKeyframe(
    val normT: Float,
    val timeMs: Float,
    val gainA: Float,
    val gainB: Float,
    val tempoRatio: Float,
    val lowEqA: Float,
    val midEqA: Float,
    val highEqA: Float,
    val lowEqB: Float,
    val midEqB: Float,
    val highEqB: Float,
    val filterCutoffHzA: Float,
    val filterCutoffHzB: Float,
    val bassHandoffActive: Boolean,
    val vocalHandoffActive: Boolean,
    val echoSendA: Float,
    val stemA: StemLaneGains = StemLaneGains.UNITY,
    val stemB: StemLaneGains = StemLaneGains.UNITY
)

@Serializable
data class AutomationEvent(
    val frameOffset: Int,
    val timeMs: Float,
    val barIndex: Float,
    val beatIndex: Float,
    val kind: String,
    val label: String
)

@Serializable
data class AutomationStage(
    val name: String,
    val startNorm: Float,
    val endNorm: Float,
    val durationMs: Int,
    val bassSwapActive: Boolean,
    val filterModeA: String,
    val echoActive: Boolean,
    val loopBarsA: Int = 0
)

/** Camel-case wire fields shared with the Rust TransitionTimeline. */
@Serializable
data class TransitionTimeline(
    val strategy: DjStrategy,
    val eligible: Boolean,
    val durationMs: Int,
    val entrySkipMs: Int,
    val initialTempoRatio: Float,
    val qualityScore: Float,
    val naturalFallbackPreferred: Boolean,
    val fallbackStrategy: DjStrategy,
    val rationale: String,
    val stages: List<AutomationStage>,
    val events: List<AutomationEvent>,
    val beatGridMs: List<Float>,
    val downbeatsMs: List<Float>,
    val sampledCurve: List<AutomationKeyframe>
)

/**
 * Resonant 2nd-order RBJ sweeping filter for realtime & offline deck filter sweeps.
 */
internal class FilterSweepStage(
    sampleRate: Int,
    private val channels: Int = 2,
    private val highpassMode: Boolean = true
) {
    private val sr = sampleRate.coerceAtLeast(8_000).toDouble()
    private val c = FloatArray(5).also { it[0] = 1f }
    private val state = FloatArray(channels.coerceAtLeast(1) * 2)
    private var lastHz = if (highpassMode) 20f else 19_000f
    private var active = false

    fun reset() {
        state.fill(0f)
        active = false
        lastHz = if (highpassMode) 20f else 19_000f
    }

    fun updateCutoff(cutoffHz: Float) {
        val maxHz = (sr.toFloat() * 0.43f).coerceAtMost(19_000f)
        val hz = cutoffHz.coerceIn(28f, maxHz)
        if (highpassMode && hz <= 34f) {
            active = false
            return
        }
        if (!highpassMode && hz >= 17_500f) {
            active = false
            return
        }
        active = true
        if (abs(hz - lastHz) < 6f) return
        lastHz = hz
        val w0 = 2.0 * PI * hz.toDouble() / sr
        val cw = cos(w0)
        val alpha = sin(w0) / (2.0 * 0.85)
        val a0 = 1.0 + alpha
        if (highpassMode) {
            val b0 = ((1.0 + cw) * 0.5 / a0).toFloat()
            c[0] = b0
            c[1] = (-(1.0 + cw) / a0).toFloat()
            c[2] = b0
            c[3] = (-2.0 * cw / a0).toFloat()
            c[4] = ((1.0 - alpha) / a0).toFloat()
        } else {
            val b0 = ((1.0 - cw) * 0.5 / a0).toFloat()
            c[0] = b0
            c[1] = ((1.0 - cw) / a0).toFloat()
            c[2] = b0
            c[3] = (-2.0 * cw / a0).toFloat()
            c[4] = ((1.0 - alpha) / a0).toFloat()
        }
    }

    fun processSample(channel: Int, x: Float): Float {
        if (!active || channel >= channels) return x
        val idx = channel * 2
        val y = c[0] * x + state[idx]
        state[idx] = c[1] * x - c[3] * y + state[idx + 1]
        state[idx + 1] = c[2] * x - c[4] * y
        return y.coerceIn(-1.5f, 1.5f)
    }
}

object AutoMixAutomation {
    fun smoothstep(v: Float): Float {
        val t = v.coerceIn(0f, 1f)
        return t * t * (3f - 2f * t)
    }

    internal fun segmentAt(curve: List<AutomationKeyframe>, progress: Float): Int {
        val last = curve.lastIndex
        if (last == 0 || progress >= curve[last].normT) return last
        val estimate = (progress * last).toInt().coerceIn(0, last - 1)
        if (progress >= curve[estimate].normT && progress < curve[estimate + 1].normT) return estimate
        var lower = 0
        var upper = last
        while (upper - lower > 1) {
            val mid = (lower + upper) ushr 1
            if (progress < curve[mid].normT) upper = mid else lower = mid
        }
        return lower
    }

    internal fun fractionBetween(left: AutomationKeyframe, right: AutomationKeyframe, progress: Float): Float =
        if (left === right) 0f else ((progress - left.normT) / (right.normT - left.normT)).coerceIn(0f, 1f)

    fun evaluateKeyframeAt(tl: TransitionTimeline, normT: Float): AutomationKeyframe {
        val t = normT.coerceIn(0f, 1f)
        val curve = tl.sampledCurve
        if (curve.isEmpty()) {
            val angle = t * (PI.toFloat() * 0.5f)
            return AutomationKeyframe(
                normT = t,
                timeMs = t * tl.durationMs,
                gainA = cos(angle),
                gainB = sin(angle),
                tempoRatio = tl.initialTempoRatio,
                lowEqA = 1f,
                midEqA = 1f,
                highEqA = 1f,
                lowEqB = 1f,
                midEqB = 1f,
                highEqB = 1f,
                filterCutoffHzA = 25f,
                filterCutoffHzB = 18_500f,
                bassHandoffActive = false,
                vocalHandoffActive = false,
                echoSendA = 0f,
                stemA = StemLaneGains.UNITY,
                stemB = StemLaneGains.UNITY
            )
        }
        val i0 = segmentAt(curve, t)
        val a = curve[i0]
        val b = curve[minOf(i0 + 1, curve.lastIndex)]
        val frac = fractionBetween(a, b, t)
        fun lerp(x: Float, y: Float): Float = x + (y - x) * frac
        return AutomationKeyframe(
            normT = t,
            timeMs = lerp(a.timeMs, b.timeMs),
            gainA = lerp(a.gainA, b.gainA),
            gainB = lerp(a.gainB, b.gainB),
            tempoRatio = lerp(a.tempoRatio, b.tempoRatio),
            lowEqA = lerp(a.lowEqA, b.lowEqA),
            midEqA = lerp(a.midEqA, b.midEqA),
            highEqA = lerp(a.highEqA, b.highEqA),
            lowEqB = lerp(a.lowEqB, b.lowEqB),
            midEqB = lerp(a.midEqB, b.midEqB),
            highEqB = lerp(a.highEqB, b.highEqB),
            filterCutoffHzA = lerp(a.filterCutoffHzA, b.filterCutoffHzA),
            filterCutoffHzB = lerp(a.filterCutoffHzB, b.filterCutoffHzB),
            bassHandoffActive = if (frac < 0.5f) a.bassHandoffActive else b.bassHandoffActive,
            vocalHandoffActive = if (frac < 0.5f) a.vocalHandoffActive else b.vocalHandoffActive,
            echoSendA = lerp(a.echoSendA, b.echoSendA),
            stemA = StemLaneGains(
                drums = lerp(a.stemA.drums, b.stemA.drums),
                bass = lerp(a.stemA.bass, b.stemA.bass),
                vocals = lerp(a.stemA.vocals, b.stemA.vocals),
                other = lerp(a.stemA.other, b.stemA.other)
            ),
            stemB = StemLaneGains(
                drums = lerp(a.stemB.drums, b.stemB.drums),
                bass = lerp(a.stemB.bass, b.stemB.bass),
                vocals = lerp(a.stemB.vocals, b.stemB.vocals),
                other = lerp(a.stemB.other, b.stemB.other)
            )
        )
    }

    @JvmStatic
    @JvmOverloads
    fun renderTimelineOffline(
        pcmA: FloatArray,
        rateA: Int,
        pcmB: FloatArray,
        rateB: Int,
        timeline: TransitionTimeline,
        outputRate: Int = 48_000,
        contextFrames: Int = outputRate,
        protectHeadroom: Boolean = true
    ): FloatArray {
        val ch = 2
        fun resampleAll(src: FloatArray, inRate: Int): FloatArray {
            if (inRate == outputRate) return src
            val res = PolyphaseResampler(inRate, outputRate, ch)
            val totalIn = src.size / ch
            val estOut = ((totalIn.toLong() * outputRate) / inRate.coerceAtLeast(1) + 128).toInt()
            val out = FloatArray(estOut * ch)
            var inPos = 0
            var outPos = 0
            val chunk = 2048
            while (inPos < totalIn) {
                val n = minOf(chunk, totalIn - inPos)
                res.pushInput(src, inPos, n)
                inPos += n
                while (res.availableOutputFrames() > 0 && outPos < estOut) {
                    val avail = minOf(res.availableOutputFrames(), estOut - outPos)
                    if (avail <= 0) break
                    outPos += res.pullOutput(out, outPos, avail)
                }
            }
            res.pushInput(FloatArray(32 * ch), 0, 32)
            while (res.availableOutputFrames() > 0 && outPos < estOut) {
                val avail = minOf(res.availableOutputFrames(), estOut - outPos)
                if (avail <= 0) break
                outPos += res.pullOutput(out, outPos, avail)
            }
            return out.copyOf(outPos * ch)
        }

        val audioARaw = resampleAll(pcmA, rateA)
        val audioB = resampleAll(pcmB, rateB)
        val blendFrames = (timeline.durationMs.toLong() * outputRate / 1000L).toInt().coerceAtLeast(2)
        val cueFrames = (timeline.entrySkipMs.toLong() * outputRate / 1000L).toInt().coerceAtLeast(0)

        val audioA = if (timeline.strategy == DjStrategy.INTELLIGENT_LOOPING) {
            val beat4Ms = timeline.beatGridMs.getOrNull(4) ?: 1800f
            val loopFrames = (beat4Ms * outputRate / 1000f).toInt().coerceIn(outputRate / 2, outputRate * 3)
            val availFrames = audioARaw.size / ch
            if (availFrames > loopFrames * 2) {
                val tailStart = (availFrames - loopFrames) * ch
                FloatArray(audioARaw.size + loopFrames * ch).apply {
                    audioARaw.copyInto(this, 0, 0, audioARaw.size)
                    audioARaw.copyInto(this, audioARaw.size, tailStart, audioARaw.size)
                }
            } else audioARaw
        } else audioARaw

        val bStart = (cueFrames * ch).coerceAtMost(audioB.size)
        val bSlice = audioB.copyOfRange(bStart, audioB.size)
        val bSourceFrames = bSlice.size / ch
        val stretchedB = if (abs(timeline.initialTempoRatio - 1f) >= 0.002f && bSourceFrames > 1024) {
            val ws = WsolaTimeStretcher(outputRate, ch)
            val targetTotal = blendFrames + contextFrames + 2048
            val out = FloatArray(targetTotal * ch)
            var inPos = 0
            var outPos = 0
            val step = 512
            while (outPos < targetTotal && inPos < bSourceFrames) {
                val ratio = if (outPos < blendFrames) {
                    evaluateKeyframeAt(timeline, outPos.toFloat() / blendFrames).tempoRatio
                } else {
                    1f
                }
                ws.setTempoRatio(ratio.coerceIn(0.92f, 1.08f))
                val pushN = minOf(step, ws.availableInputSpace(), bSourceFrames - inPos)
                if (pushN > 0) {
                    ws.pushInput(bSlice, inPos, pushN)
                    inPos += pushN
                }
                val pulled = ws.pullOutput(out, outPos, minOf(step, targetTotal - outPos))
                outPos += pulled
                if (pushN == 0 && pulled == 0) break
            }
            out.copyOf(outPos * ch)
        } else bSlice

        val aFrames = audioA.size / ch
        val preFrames = contextFrames.coerceAtMost((aFrames - blendFrames).coerceAtLeast(0))
        val aMixStart = (aFrames - blendFrames - preFrames).coerceAtLeast(0)
        val postFrames = contextFrames.coerceAtMost(((stretchedB.size / ch) - blendFrames).coerceAtLeast(0))
        val totalFrames = preFrames + blendFrames + postFrames

        val eqA = DynamicMixEq(outputRate, ch)
        val eqB = DynamicMixEq(outputRate, ch)
        val fltA = FilterSweepStage(outputRate, ch, timeline.strategy != DjStrategy.BREAKDOWN_TRANSITION)
        val fltB = FilterSweepStage(outputRate, ch, false)
        val echoA = EchoOutEffect(outputRate, ch)
        val limiter = TruePeakLimiter(outputRate, ch)
        val level = AutoMixPlanner.playbackLevel(protectHeadroom)
        val output = FloatArray(totalFrames * ch)

        val sweepActive = timeline.strategy == DjStrategy.FILTER_SWEEP ||
            timeline.strategy == DjStrategy.ECHO_OUT ||
            timeline.strategy == DjStrategy.BUILD_UP_TO_DROP

        for (f in 0 until totalFrames) {
            val outIdx = f * ch
            if (f < preFrames) {
                val idxA = (aMixStart + f) * ch
                for (c in 0 until ch) {
                    val s = if (idxA + c < audioA.size) audioA[idxA + c] * level else 0f
                    output[outIdx + c] = limiter.processSample(s, c)
                }
            } else if (f < preFrames + blendFrames) {
                val rel = f - preFrames
                val p = (rel.toFloat() / (blendFrames - 1).coerceAtLeast(1)).coerceIn(0f, 1f)
                val kf = evaluateKeyframeAt(timeline, p)
                if (rel % 64 == 0) {
                    eqA.update(p, outgoing = true, bassSwap = true, filterSweep = sweepActive,
                        vocalDuckDb = (kf.midEqA - 1f) * 6f, trimGain = 1f)
                    eqB.update(p, outgoing = false, bassSwap = true,
                        filterSweep = timeline.strategy == DjStrategy.FILTER_SWEEP,
                        vocalDuckDb = 0f, trimGain = 1f)
                    fltA.updateCutoff(kf.filterCutoffHzA)
                    fltB.updateCutoff(kf.filterCutoffHzB)
                    echoA.update(p, kf.echoSendA > 0.01f)
                }
                val trim = if (protectHeadroom) level / maxOf(1f, kf.gainA + kf.gainB) else 1f
                val gA = kf.gainA * trim
                val gB = kf.gainB * trim
                val idxA = (aMixStart + f) * ch
                val idxB = rel * ch
                for (c in 0 until ch) {
                    val rawA = if (idxA + c < audioA.size) audioA[idxA + c] else 0f
                    val rawB = if (idxB + c < stretchedB.size) stretchedB[idxB + c] else 0f
                    val eqOutA = fltA.processSample(c, eqA.processSample(c, rawA))
                    val mixedA = if (kf.echoSendA > 0.01f) echoA.processSample(c, eqOutA, gA) else eqOutA * gA
                    val mixedB = fltB.processSample(c, eqB.processSample(c, rawB)) * gB
                    output[outIdx + c] = limiter.processSample(mixedA + mixedB, c)
                }
            } else {
                val relB = f - preFrames
                val idxB = relB * ch
                for (c in 0 until ch) {
                    val s = if (idxB + c < stretchedB.size) stretchedB[idxB + c] * level else 0f
                    output[outIdx + c] = limiter.processSample(s, c)
                }
            }
        }
        return output
    }
}
