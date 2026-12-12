package com.ytmrs.lossless.player

import kotlin.math.roundToLong

/** A selected timeline bound to the frame epoch of a single shared-mixer overlap. */
internal class PlaybackAutomation(
    val timeline: TransitionTimeline,
    private val outputFrames: Long,
    sampleRate: Int,
    channels: Int
) {
    private val curve = timeline.sampledCurve.toTypedArray()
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
        val position = curvePosition(frame)
        val index = position.toInt()
        return interpolate(curve[index].tempoRatio, curve[minOf(index + 1, curve.lastIndex)].tempoRatio, position - index)
    }

    fun updateDsp(frame: Long, deckA: DynamicMixEq, deckB: DynamicMixEq, echo: EchoOutEffect,
                  trimA: Float, trimB: Float, protectVocals: Boolean) {
        val position = curvePosition(frame)
        val index = position.toInt()
        val left = curve[index]
        val right = curve[minOf(index + 1, curve.lastIndex)]
        val t = position - index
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
        echo.update(progress(frame), interpolate(left.echoSendA, right.echoSendA, t) > 0f)
    }

    fun mixFrame(frame: Long, index: Int, channels: Int, a: FloatArray, b: FloatArray, target: FloatArray,
                 eqA: DynamicMixEq, eqB: DynamicMixEq, echo: EchoOutEffect, limiter: TruePeakLimiter,
                 level: Float, protectHeadroom: Boolean, ramp: Float) {
        val position = curvePosition(frame)
        val point = position.toInt()
        val left = curve[point]
        val right = curve[minOf(point + 1, curve.lastIndex)]
        val fraction = position - point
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

    private fun curvePosition(frame: Long): Float = progress(frame) * curve.lastIndex

    private fun interpolate(a: Float, b: Float, t: Float): Float = a + (b - a) * t
}
