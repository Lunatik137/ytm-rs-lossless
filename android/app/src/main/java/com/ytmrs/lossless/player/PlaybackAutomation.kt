package com.ytmrs.lossless.player

import kotlin.math.roundToLong

/** A selected timeline bound to the frame epoch of a single shared-mixer overlap. */
internal class PlaybackAutomation(
    val timeline: TransitionTimeline,
    private val outputFrames: Long,
    sampleRate: Int,
    channels: Int
) {
    private val curve = timeline.sampledCurve.toList()
    private val outgoingFilter = FilterSweepStage(
        sampleRate, channels, timeline.strategy != DjStrategy.BREAKDOWN_TRANSITION
    )
    private val incomingFilter = FilterSweepStage(sampleRate, channels, false)
    private val stageFrames = LongArray(timeline.stages.size) {
        (timeline.stages[it].startNorm.toDouble() * (outputFrames - 1)).roundToLong()
    }

    val finalTempoRatio: Float get() = curve.last().tempoRatio

    fun stageFrame(index: Int): Long = stageFrames[index]

    fun tempoAt(frame: Long): Float {
        val progress = progress(frame)
        val index = AutoMixAutomation.segmentAt(curve, progress)
        val left = curve[index]
        val right = curve[minOf(index + 1, curve.lastIndex)]
        return interpolate(left.tempoRatio, right.tempoRatio, AutoMixAutomation.fractionBetween(left, right, progress))
    }

    fun updateDsp(frame: Long, deckA: DynamicMixEq, deckB: DynamicMixEq, echo: EchoOutEffect,
                  trimA: Float, trimB: Float, protectVocals: Boolean) {
        val progress = progress(frame)
        val index = AutoMixAutomation.segmentAt(curve, progress)
        val left = curve[index]
        val right = curve[minOf(index + 1, curve.lastIndex)]
        val t = AutoMixAutomation.fractionBetween(left, right, progress)
        deckA.setBandGains(
            interpolate(left.lowEqA, right.lowEqA, t) * trimA,
            (if (protectVocals) interpolate(left.midEqA, right.midEqA, t) else 1f) * trimA,
            interpolate(left.highEqA, right.highEqA, t) * trimA
        )
        deckB.setBandGains(
            interpolate(left.lowEqB, right.lowEqB, t) * trimB,
            (if (protectVocals) interpolate(left.midEqB, right.midEqB, t) else 1f) * trimB,
            interpolate(left.highEqB, right.highEqB, t) * trimB
        )
        outgoingFilter.updateCutoff(interpolate(left.filterCutoffHzA, right.filterCutoffHzA, t))
        incomingFilter.updateCutoff(interpolate(left.filterCutoffHzB, right.filterCutoffHzB, t))
        echo.update(progress, interpolate(left.echoSendA, right.echoSendA, t) > 0f)
    }

    fun mixFrame(frame: Long, index: Int, channels: Int, a: FloatArray, b: FloatArray, target: FloatArray,
                 eqA: DynamicMixEq, eqB: DynamicMixEq, echo: EchoOutEffect, limiter: TruePeakLimiter,
                 level: Float, protectHeadroom: Boolean, ramp: Float) {
        val progress = progress(frame)
        val point = AutoMixAutomation.segmentAt(curve, progress)
        val left = curve[point]
        val right = curve[minOf(point + 1, curve.lastIndex)]
        val fraction = AutoMixAutomation.fractionBetween(left, right, progress)
        val gainA = interpolate(left.gainA, right.gainA, fraction)
        val gainB = interpolate(left.gainB, right.gainB, fraction)
        val send = interpolate(left.echoSendA, right.echoSendA, fraction)
        val scale = if (protectHeadroom) level / maxOf(1f, gainA + gainB) else 1f
        for (channel in 0 until channels) {
            val sampleA = outgoingFilter.processSample(channel, eqA.processSample(channel, a[index + channel]))
            val sampleB = incomingFilter.processSample(channel, eqB.processSample(channel, b[index + channel]))
            val dryA = sampleA * gainA * scale
            val effectedA = echo.processSample(channel, sampleA, gainA * scale)
            target[index + channel] = limiter.processSample(
                (dryA + (effectedA - dryA) * send + sampleB * gainB * scale) * ramp, channel
            )
        }
    }

    private fun progress(frame: Long): Float =
        (frame.toDouble() / (outputFrames - 1).coerceAtLeast(1)).coerceIn(0.0, 1.0).toFloat()

    companion object {
        fun supports(timeline: TransitionTimeline): Boolean {
            val curve = timeline.sampledCurve
            if (!timeline.eligible || curve.size < 2 || curve.first().normT != 0f ||
                curve.last().normT != 1f || timeline.stages.isEmpty()
            ) return false
            var last = -1f
            for (point in curve) {
                if (!point.normT.isFinite() || point.normT <= last ||
                    !point.gainA.isFinite() || !point.gainB.isFinite() ||
                    !point.lowEqA.isFinite() || !point.midEqA.isFinite() || !point.highEqA.isFinite() ||
                    !point.lowEqB.isFinite() || !point.midEqB.isFinite() || !point.highEqB.isFinite() ||
                    !point.filterCutoffHzA.isFinite() || !point.filterCutoffHzB.isFinite() ||
                    point.tempoRatio !in 0.92f..1.08f || point.echoSendA !in 0f..1f
                ) return false
                last = point.normT
            }
            var end = 0f
            for (stage in timeline.stages) {
                if (stage.loopBarsA != 0 || stage.startNorm != end ||
                    !(stage.endNorm > stage.startNorm) || stage.endNorm > 1f
                ) return false
                end = stage.endNorm
            }
            return end == 1f
        }
    }

    private fun interpolate(a: Float, b: Float, t: Float): Float = a + (b - a) * t
}
