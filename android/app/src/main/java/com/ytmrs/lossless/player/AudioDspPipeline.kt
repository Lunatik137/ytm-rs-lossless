package com.ytmrs.lossless.player

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * Zero-allocation realtime DSP building blocks shared by Android SharedPcmMixerEngine
 * and the offline JVM benchmark/listening renderer.
 */

/** Band-limited windowed-sinc polyphase resampler with deterministic group delay. */
internal class PolyphaseResampler(
    val inRate: Int,
    val outRate: Int,
    val channels: Int = 2,
    private val radius: Int = 16
) {
    val isBypass: Boolean = inRate == outRate
    val latencyInFrames: Int = if (isBypass) 0 else radius

    private val phases = 256
    private val taps = radius * 2
    private val step: Double = inRate.toDouble() / outRate.toDouble()
    private val kernel: Array<FloatArray> = if (isBypass) emptyArray() else buildKernel(inRate, outRate, radius, phases)

    // Pre-allocated input history buffer; enough for large bursts without allocating.
    private val histCapacityFrames = 16384
    private val history = FloatArray(histCapacityFrames * channels)
    private var histFrames = 0
    private var fracPos = 0.0
    private var primed = false

    fun reset() {
        histFrames = 0
        fracPos = 0.0
        primed = false
        history.fill(0f)
    }

    fun availableInputSpace(): Int =
        histCapacityFrames - histFrames - if (!primed && !isBypass) radius else 0

    fun pushInput(src: FloatArray, srcFrameOffset: Int, frames: Int): Int {
        if (frames <= 0) return 0
        if (!primed && !isBypass) {
            // Zero-pad leading radius frames so output frame 0 aligns with input frame 0.
            history.fill(0f, 0, radius * channels)
            histFrames = radius
            fracPos = radius.toDouble()
            primed = true
        }
        val toCopy = minOf(frames, histCapacityFrames - histFrames)
        if (toCopy > 0) {
            val start = srcFrameOffset * channels
            src.copyInto(history, histFrames * channels, start, start + toCopy * channels)
            histFrames += toCopy
        }
        return toCopy
    }

    fun availableOutputFrames(): Int {
        if (isBypass) return histFrames
        val maxCenter = histFrames - radius - 1
        if (fracPos > maxCenter) return 0
        return ((maxCenter - fracPos) / step).toInt() + 1
    }

    fun pullOutput(dst: FloatArray, dstFrameOffset: Int, maxFrames: Int): Int {
        if (maxFrames <= 0) return 0
        if (isBypass) {
            val out = minOf(maxFrames, histFrames)
            if (out <= 0) return 0
            history.copyInto(dst, dstFrameOffset * channels, 0, out * channels)
            val rem = histFrames - out
            if (rem > 0) {
                history.copyInto(history, 0, out * channels, histFrames * channels)
            }
            histFrames = rem
            return out
        }

        var produced = 0
        val maxCenter = histFrames - radius - 1
        while (produced < maxFrames && fracPos <= maxCenter) {
            val center = fracPos.toInt()
            val phaseIdx = ((fracPos - center) * phases).toInt().coerceIn(0, phases - 1)
            val weights = kernel[phaseIdx]
            val outBase = (dstFrameOffset + produced) * channels
            val baseIn = center - radius + 1
            for (ch in 0 until channels) {
                var acc = 0f
                var tapIdx = 0
                while (tapIdx < taps) {
                    val idx = baseIn + tapIdx
                    if (idx >= 0) {
                        acc += history[idx * channels + ch] * weights[tapIdx]
                    }
                    tapIdx++
                }
                dst[outBase + ch] = acc
            }
            fracPos += step
            produced++
        }

        // Shift consumed frames out of history keeping [radius] lookback taps.
        val keepFrom = (fracPos.toInt() - radius).coerceAtLeast(0)
        if (keepFrom > 0) {
            val rem = histFrames - keepFrom
            if (rem > 0) {
                history.copyInto(history, 0, keepFrom * channels, histFrames * channels)
            }
            histFrames = rem.coerceAtLeast(0)
            fracPos -= keepFrom.toDouble()
        }
        return produced
    }

    companion object {
        private fun buildKernel(inRate: Int, outRate: Int, radius: Int, phases: Int): Array<FloatArray> {
            val step = inRate.toDouble() / outRate.toDouble()
            val cutoff = minOf(1.0, 1.0 / step) * 0.94
            val taps = radius * 2
            return Array(phases) { phase ->
                val weights = FloatArray(taps)
                var sum = 0f
                for (tap in 0 until taps) {
                    val x = tap - radius + 1 - phase.toDouble() / phases
                    val angle = PI * cutoff * x
                    val sinc = if (abs(angle) < 1e-9) cutoff else cutoff * sin(angle) / angle
                    val window = 0.42 + 0.5 * cos(PI * x / radius) + 0.08 * cos(2.0 * PI * x / radius)
                    val w = (window * sinc).toFloat()
                    weights[tap] = w
                    sum += w
                }
                if (sum != 0f) {
                    for (i in weights.indices) weights[i] /= sum
                }
                weights
            }
        }
    }
}

/**
 * Zero-allocation pitch-preserving WSOLA time-stretcher.
 * Handles the user playback speed multiplied by the narrower AutoMix tempo ratio.
 */
internal class WsolaTimeStretcher(
    val sampleRate: Int,
    val channels: Int = 2
) {
    // 40 ms window, 20 ms synthesis hop, +-11 ms normalized cross-correlation search (covers sub-bass >= 46 Hz).
    private val halfWin: Int = ((sampleRate * 0.020).roundToInt()).coerceIn(256, 2048)
    private val windowSize: Int = halfWin * 2
    private val searchRadius: Int = ((sampleRate * 0.011).roundToInt()).coerceIn(128, 1024)

    val latencyFrames: Int = 0 // First output block begins directly at input frame 0 via initial half-window alignment.

    private val hann = FloatArray(windowSize) { i ->
        (0.5 - 0.5 * cos(2.0 * PI * i / windowSize)).toFloat()
    }

    private val inCap = 32768
    private val inBuf = FloatArray(inCap * channels)
    private var inFrames = 0
    private var inBaseFrame = 0L // Logical input frame index of inBuf[0]

    private val outCap = 16384
    private val outBuf = FloatArray(outCap * channels)
    private var outFrames = 0

    // Overlap-add tail from previous synthesis frame (length = halfWin).
    private val prevTail = FloatArray(halfWin * channels)
    private var nominalReadPos = 0.0
    private var finalInputFrame = -1L
    private var lastChosenStart = 0.0
    private var initialized = false
    private var currentRatio = 1.0f

    fun reset() {
        inFrames = 0
        inBaseFrame = 0L
        outFrames = 0
        nominalReadPos = 0.0
        finalInputFrame = -1L
        lastChosenStart = 0.0
        initialized = false
        currentRatio = 1.0f
        prevTail.fill(0f)
    }

    fun setTempoRatio(ratio: Float) {
        currentRatio = ratio.coerceIn(0.72f, 2.08f)
    }

    fun hasBufferedPcm(): Boolean = inFrames > 0 || availableOutputFrames() > 0

    fun hasBufferedInput(): Boolean = inFrames > 0

    fun availableInputSpace(): Int = inCap - inFrames

    fun pushInput(src: FloatArray, srcFrameOffset: Int, frames: Int): Int {
        val toCopy = minOf(frames, inCap - inFrames)
        if (toCopy <= 0) return 0
        val start = srcFrameOffset * channels
        src.copyInto(inBuf, inFrames * channels, start, start + toCopy * channels)
        inFrames += toCopy
        return toCopy
    }

    fun availableOutputFrames(): Int = outFrames

    /** Generates WSOLA frames into internal [outBuf] while input suffices, then returns up to [maxFrames]. */
    fun pullOutput(dst: FloatArray, dstFrameOffset: Int, maxFrames: Int): Int {
        if (maxFrames <= 0) return 0
        synthesizeIfNeeded(maxFrames)
        val count = minOf(maxFrames, outFrames)
        if (count <= 0) return 0
        outBuf.copyInto(dst, dstFrameOffset * channels, 0, count * channels)
        val rem = outFrames - count
        if (rem > 0) {
            outBuf.copyInto(outBuf, 0, count * channels, outFrames * channels)
        }
        outFrames = rem
        return count
    }

    fun finishInput() {
        if (finalInputFrame < 0L) finalInputFrame = inBaseFrame + inFrames
    }

    private fun padFinalWindow(requiredFrames: Int): Boolean {
        if (requiredFrames <= inFrames) return true
        if (finalInputFrame < 0L || requiredFrames > inCap) return false
        inBuf.fill(0f, inFrames * channels, requiredFrames * channels)
        return true
    }

    private fun synthesizeIfNeeded(targetFrames: Int) {
        while (outFrames < targetFrames && outFrames + halfWin <= outCap) {
            val outputFrames = if (finalInputFrame < 0L) {
                halfWin
            } else {
                kotlin.math.ceil((finalInputFrame - nominalReadPos) / currentRatio).toInt().coerceIn(0, halfWin)
            }
            if (outputFrames == 0) break
            if (!initialized) {
                if (!padFinalWindow(windowSize)) break
                // Initialize tail with windowed first half so frame 0 aligns cleanly at t = 0.
                for (i in 0 until halfWin) {
                    val w = hann[halfWin + i]
                    for (ch in 0 until channels) {
                        prevTail[i * channels + ch] = inBuf[(halfWin + i) * channels + ch] * w
                    }
                }
                // Output first halfWin directly (t = 0..halfWin-1) with unity reconstruction on start.
                inBuf.copyInto(outBuf, outFrames * channels, 0, outputFrames * channels)
                outFrames += outputFrames
                lastChosenStart = 0.0
                // Next ideal synthesis segment starts at nominalReadPos = halfWin * currentRatio.
                nominalReadPos = outputFrames.toDouble() * currentRatio
                initialized = true
                continue
            }

            // Need up to nominalReadPos + searchRadius + windowSize in local buffer.
            val localIdeal = (nominalReadPos - inBaseFrame).roundToInt()
            val maxNeeded = localIdeal + searchRadius + windowSize
            if (!padFinalWindow(maxNeeded)) break

            val idealRefLocal = (lastChosenStart + halfWin - inBaseFrame).roundToInt()
            val minStart = maxOf(0, localIdeal - searchRadius)
            // At EOS keep the nominal start when the search window needs padded lookahead.
            val maxStart = if (maxNeeded > inFrames) localIdeal else minOf(inFrames - windowSize, localIdeal + searchRadius)
            var bestStart = localIdeal.coerceIn(minStart, maxStart)

            if (maxNeeded <= inFrames && abs(currentRatio - 1.0f) >= 0.001f && idealRefLocal >= 0 && idealRefLocal + halfWin <= inFrames) {
                var referenceEnergy = 0.0
                var referenceFrame = 0
                while (referenceFrame < halfWin) {
                    val sample = inBuf[(idealRefLocal + referenceFrame) * channels]
                    referenceEnergy += sample * sample
                    referenceFrame += 4
                }
                var bestCorr = Double.NEGATIVE_INFINITY
                // Use the same sparse correlation grid for every candidate.
                var cand = minStart
                while (cand <= maxStart) {
                    var dot = 0.0
                    var normB = 0.0
                    var k = 0
                    while (k < halfWin) {
                        val a = inBuf[(idealRefLocal + k) * channels]
                        val b = inBuf[(cand + k) * channels]
                        dot += a * b
                        normB += b * b
                        k += 4
                    }
                    val denom = kotlin.math.sqrt(referenceEnergy * normB) + 1e-9
                    val corr = dot / denom
                    if (corr > bestCorr) {
                        bestCorr = corr
                        bestStart = cand
                    }
                    cand++
                }
            }

            // Overlap-add first half with prevTail, store second half as new prevTail.
            for (i in 0 until halfWin) {
                val wIn = hann[i]
                val outIdx = (outFrames + i) * channels
                val inIdx = (bestStart + i) * channels
                val tailIdx = i * channels
                for (ch in 0 until channels) {
                    outBuf[outIdx + ch] = prevTail[tailIdx + ch] + inBuf[inIdx + ch] * wIn
                }
            }
            for (i in 0 until halfWin) {
                val wOut = hann[halfWin + i]
                val inIdx = (bestStart + halfWin + i) * channels
                val tailIdx = i * channels
                for (ch in 0 until channels) {
                    prevTail[tailIdx + ch] = inBuf[inIdx + ch] * wOut
                }
            }
            outFrames += outputFrames
            lastChosenStart = inBaseFrame + bestStart.toDouble()
            nominalReadPos += outputFrames.toDouble() * currentRatio

            // Compact old input frames safely behind both nominalReadPos and lastChosenStart.
            val safeKeep = (minOf(nominalReadPos, lastChosenStart) - inBaseFrame - searchRadius - halfWin).toInt()
            if (safeKeep > 1024) {
                val rem = inFrames - safeKeep
                inBuf.copyInto(inBuf, 0, safeKeep * channels, inFrames * channels)
                inFrames = rem
                inBaseFrame += safeKeep
            }
        }
    }
}

/**
 * Per-deck zero-allocation dynamic EQ + Bass Swap + filter transition + vocal-aware mid pocket.
 */
internal class DynamicMixEq(
    private val sampleRate: Int,
    private val channels: Int = 2
) {
    // 2nd-order Linkwitz-Riley / RBJ crossover states per channel.
    private val lowLp1 = FloatArray(channels * 2) // z1, z2 per channel
    private val lowLp2 = FloatArray(channels * 2)
    private val highHp1 = FloatArray(channels * 2)
    private val highHp2 = FloatArray(channels * 2)
    private val vocalBellState = FloatArray(channels * 2)

    private var lowB0 = 0f; private var lowB1 = 0f; private var lowB2 = 0f
    private var lowA1 = 0f; private var lowA2 = 0f
    private var highB0 = 0f; private var highB1 = 0f; private var highB2 = 0f
    private var highA1 = 0f; private var highA2 = 0f
    private var bellB0 = 1f; private var bellB1 = 0f; private var bellB2 = 0f
    private var bellA1 = 0f; private var bellA2 = 0f
    private var lastBellDb = 0f

    private var lowGain = 1f
    private var midGain = 1f
    private var highGain = 1f
    private var active = false

    init {
        configureCrossovers()
    }

    private fun configureCrossovers() {
        // Low-pass at 180 Hz (Q = 0.7071)
        run {
            val w0 = 2.0 * PI * 180.0 / sampleRate
            val cosW0 = cos(w0)
            val alpha = sin(w0) / (2.0 * 0.70710678)
            val a0 = 1.0 + alpha
            lowB0 = ((1.0 - cosW0) / 2.0 / a0).toFloat()
            lowB1 = ((1.0 - cosW0) / a0).toFloat()
            lowB2 = lowB0
            lowA1 = (-2.0 * cosW0 / a0).toFloat()
            lowA2 = ((1.0 - alpha) / a0).toFloat()
        }
        // High-pass at 3400 Hz (Q = 0.7071)
        run {
            val w0 = 2.0 * PI * 3400.0 / sampleRate
            val cosW0 = cos(w0)
            val alpha = sin(w0) / (2.0 * 0.70710678)
            val a0 = 1.0 + alpha
            highB0 = ((1.0 + cosW0) / 2.0 / a0).toFloat()
            highB1 = (-(1.0 + cosW0) / a0).toFloat()
            highB2 = highB0
            highA1 = (-2.0 * cosW0 / a0).toFloat()
            highA2 = ((1.0 - alpha) / a0).toFloat()
        }
        updateVocalBell(0f)
    }

    private fun updateVocalBell(gainDb: Float) {
        if (abs(gainDb - lastBellDb) < 0.05f) return
        lastBellDb = gainDb
        if (abs(gainDb) < 0.05f) {
            bellB0 = 1f; bellB1 = 0f; bellB2 = 0f; bellA1 = 0f; bellA2 = 0f
            return
        }
        val a = 10.0.pow(gainDb / 40.0)
        val w0 = 2.0 * PI * 1400.0 / sampleRate
        val cosW0 = cos(w0)
        val alpha = sin(w0) / (2.0 * 1.1)
        val a0 = 1.0 + alpha / a
        bellB0 = ((1.0 + alpha * a) / a0).toFloat()
        bellB1 = (-2.0 * cosW0 / a0).toFloat()
        bellB2 = ((1.0 - alpha * a) / a0).toFloat()
        bellA1 = (-2.0 * cosW0 / a0).toFloat()
        bellA2 = ((1.0 - alpha / a) / a0).toFloat()
    }

    fun reset() {
        lowLp1.fill(0f)
        lowLp2.fill(0f)
        highHp1.fill(0f)
        highHp2.fill(0f)
        vocalBellState.fill(0f)
        lowGain = 1f
        midGain = 1f
        highGain = 1f
        active = false
        updateVocalBell(0f)
    }

    /**
     * Updates EQ curves for transition progress [0..1].
     * @param outgoing true for deck A, false for deck B.
     */
    fun update(
        progress: Float,
        outgoing: Boolean,
        bassSwap: Boolean,
        filterSweep: Boolean,
        vocalDuckDb: Float = 0f,
        trimGain: Float = 1f
    ) {
        val p = progress.coerceIn(0f, 1f)
        val hasEq = bassSwap || filterSweep || abs(vocalDuckDb) >= 0.05f || abs(trimGain - 1f) >= 0.001f
        active = hasEq
        if (!hasEq) {
            lowGain = 1f; midGain = 1f; highGain = 1f
            updateVocalBell(0f)
            return
        }
        val bassFactor = if (bassSwap) {
            if (outgoing) 1f - smooth((p - 0.10) / 0.42) * 0.85f
            else 0.15f + smooth((p - 0.10) / 0.42) * 0.85f
        } else 1f

        val highFactor = if (filterSweep) {
            if (outgoing) 1f - smooth((p - 0.35) / 0.60) * 0.55f
            else 0.55f + smooth(p / 0.45) * 0.45f
        } else 1f

        lowGain = bassFactor * trimGain
        midGain = trimGain
        highGain = highFactor * trimGain
        updateVocalBell(if (outgoing) vocalDuckDb.coerceIn(-4.5f, 0f) else 0f)
    }

    fun setBandGains(low: Float, mid: Float, high: Float) {
        lowGain = low
        midGain = mid
        highGain = high
        updateVocalBell(0f)
        active = true
    }

    fun processSample(ch: Int, x: Float): Float {
        if (!active) return x
        val idx = ch * 2
        // Low band via 2nd-order LP
        val lp = biquad(x, lowB0, lowB1, lowB2, lowA1, lowA2, lowLp1, idx)
        // High band via 2nd-order HP
        val hp = biquad(x, highB0, highB1, highB2, highA1, highA2, highHp1, idx)
        // Mid band residual (complementary)
        var mid = x - lp - hp
        if (abs(lastBellDb) >= 0.05f) {
            mid = biquad(mid, bellB0, bellB1, bellB2, bellA1, bellA2, vocalBellState, idx)
        }
        return lp * lowGain + mid * midGain + hp * highGain
    }

    private fun biquad(
        x: Float, b0: Float, b1: Float, b2: Float, a1: Float, a2: Float, state: FloatArray, idx: Int
    ): Float {
        val y = b0 * x + state[idx]
        state[idx] = b1 * x - a1 * y + state[idx + 1]
        state[idx + 1] = b2 * x - a2 * y
        return y
    }

    private fun smooth(value: Double): Float {
        val t = value.coerceIn(0.0, 1.0)
        return (t * t * (3.0 - 2.0 * t)).toFloat()
    }
}

/**
 * Zero-allocation ITU-R BS.1770-5 4x oversampled True Peak Limiter (ported from Rust `src/audio/limiter.rs`).
 * Holds inter-sample peaks below -1.0 dBTP (0.89125) with 2 ms lookahead and 100 ms release.
 */
internal class TruePeakLimiter(
    sampleRate: Int,
    private val channels: Int = 2,
    private val ceiling: Float = 0.89125f, // -1.0 dBTP
    private val enabled: Boolean = true
) {
    private val lookahead: Long = (sampleRate.toLong() * 2L / 1000L).coerceAtLeast(2L)
    private val attack: Float = (1.0 - exp(-6.0 / (lookahead - 1).coerceAtLeast(1).toDouble())).toFloat()
    private val release: Float = (1.0 - exp(-1000.0 / (100.0 * sampleRate.coerceAtLeast(1).toDouble()))).toFloat()

    private val history = Array(channels) { FloatArray(12) }
    private val delay = FloatArray(lookahead.toInt() * channels)
    private var delayAt = 0

    // Fixed-capacity primitive monotonic deque (no boxing, zero allocations).
    private val qCap = lookahead.toInt() + 8
    private val qFrame = LongArray(qCap)
    private val qPeak = FloatArray(qCap)
    private var qHead = 0
    private var qTail = 0
    private var qSize = 0

    private var frame = 0L
    private var framePeak = 0f
    private var gain = 1f
    private val phases = FloatArray(4)

    fun reset() {
        for (h in history) h.fill(0f)
        delay.fill(0f)
        delayAt = 0
        qHead = 0
        qTail = 0
        qSize = 0
        frame = 0L
        framePeak = 0f
        gain = 1f
    }

    fun latencyFrames(): Int = lookahead.toInt()

    fun processSample(s: Float, channel: Int): Float {
        val out = delay[delayAt]
        delay[delayAt] = s
        delayAt = (delayAt + 1) % delay.size

        if (enabled) {
            val h = history[channel]
            for (k in 0 until 11) h[k] = h[k + 1]
            h[11] = s
            val tp = interpolatedPeak(h)
            if (tp > framePeak) framePeak = tp
        }
        val absS = abs(s)
        if (absS > framePeak) framePeak = absS

        if (channel + 1 >= channels) {
            endFrame()
        }
        return (out * gain).coerceIn(-1f, 1f)
    }

    private fun interpolatedPeak(h: FloatArray): Float {
        phases.fill(0f)
        for (i in 0 until 6) {
            val c = TRUE_PEAK_HALF[i]
            val hi = h[i]
            val hj = h[11 - i]
            phases[0] += hi * c[0] + hj * c[3]
            phases[1] += hi * c[1] + hj * c[2]
            phases[2] += hi * c[2] + hj * c[1]
            phases[3] += hi * c[3] + hj * c[0]
        }
        var maxP = 0f
        for (p in 0 until 4) {
            val v = abs(phases[p])
            if (v > maxP) maxP = v
        }
        return maxP / 8192f
    }

    private fun endFrame() {
        val peak = framePeak
        framePeak = 0f

        while (qSize > 0) {
            val backIdx = (qTail - 1 + qCap) % qCap
            if (qPeak[backIdx] <= peak) {
                qTail = backIdx
                qSize--
            } else break
        }
        qFrame[qTail] = frame
        qPeak[qTail] = peak
        qTail = (qTail + 1) % qCap
        qSize++

        while (qSize > 0 && qFrame[qHead] + lookahead <= frame) {
            qHead = (qHead + 1) % qCap
            qSize--
        }

        frame++
        val loudest = if (qSize > 0) qPeak[qHead] else 0f
        val want = if (enabled && loudest > ceiling) ceiling / loudest else 1f
        val k = if (want < gain) attack else release
        gain += (want - gain) * k
    }

    companion object {
        private val TRUE_PEAK_HALF = arrayOf(
            intArrayOf(14, -239, -155, -68),
            intArrayOf(90, 240, 271, 122),
            intArrayOf(-161, -424, -477, -218),
            intArrayOf(272, 730, 832, 390),
            intArrayOf(-487, -1364, -1641, -838),
            intArrayOf(1125, 3810, 6388, 7964)
        )
    }
}

/**
 * Beat-synchronized damped stereo Echo Out tail processor for Hybrid Smart Mix.
 * Pre-allocates its delay line so `processSample` executes with zero heap allocations.
 */
internal class EchoOutEffect(
    private val sampleRate: Int,
    private val channels: Int = 2
) {
    private val maxDelayFrames = (sampleRate * 2).coerceAtLeast(1024)
    private val buf = FloatArray(maxDelayFrames * channels)
    private var writePos = 0
    private var delayFrames = ((sampleRate * 0.375f).roundToInt()).coerceIn(64, maxDelayFrames - 1)
    private var feedback = 0.42f
    private var wetGain = 0f
    private val lpState = FloatArray(channels)
    private val hpState = FloatArray(channels)
    private val prevIn = FloatArray(channels)
    private var hpAlpha = (1.0 / (1.0 + 2.0 * PI * 260.0 / sampleRate.coerceAtLeast(8000))).toFloat()

    fun reset() {
        buf.fill(0f)
        lpState.fill(0f)
        hpState.fill(0f)
        prevIn.fill(0f)
        writePos = 0
        wetGain = 0f
    }

    fun configure(bpm: Float?) {
        val beatSec = if (bpm != null && bpm > 40f) 60f / bpm else 0.5f
        // dotted eighth / 3/4 beat gives clean space without slurring rapid kick hits
        delayFrames = (beatSec * 0.75f * sampleRate).roundToInt().coerceIn(256, maxDelayFrames - 1)
    }

    fun update(progress: Float, enabled: Boolean) {
        if (!enabled) {
            wetGain = 0f
            return
        }
        // Ramp echo send in after 35% of mix and close dry/wet smoothly right at handoff.
        val t = progress.coerceIn(0f, 1f)
        val env = when {
            t < 0.35f -> 0f
            t < 0.72f -> ((t - 0.35f) / 0.37f)
            else -> 1f - ((t - 0.72f) / 0.28f) * 0.65f
        }
        wetGain = (0.34f * env * (1f - t * 0.25f)).coerceIn(0f, 0.36f)
        feedback = (0.44f * (1f - t * 0.35f)).coerceIn(0.15f, 0.45f)
    }

    fun processSample(channel: Int, sample: Float, dryWeight: Float): Float {
        if (channel >= channels) return sample * dryWeight
        val readPos = (writePos - delayFrames + maxDelayFrames) % maxDelayFrames
        val idxW = writePos * channels + channel
        val idxR = readPos * channels + channel
        val delayed = buf[idxR]

        // Simple 260 Hz HPF + 2.8 kHz damping LPF inside feedback loop
        val hp = hpAlpha * (hpState[channel] + sample - prevIn[channel])
        prevIn[channel] = sample
        hpState[channel] = hp
        val lp = lpState[channel] + 0.38f * (delayed - lpState[channel])
        lpState[channel] = lp

        val feed = hp * (if (dryWeight > 0.05f) 1f else 0f) + lp * feedback
        buf[idxW] = feed.coerceIn(-1f, 1f)
        if (channel + 1 == channels) {
            writePos = (writePos + 1) % maxDelayFrames
        }
        return (sample * dryWeight + lp * wetGain).coerceIn(-1.5f, 1.5f)
    }
}
