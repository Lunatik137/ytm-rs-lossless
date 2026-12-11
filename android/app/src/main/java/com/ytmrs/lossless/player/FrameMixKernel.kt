package com.ytmrs.lossless.player

import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.sin

/** Shared-clock PCM mixing for decoded, aligned inputs on a common format. */
internal class FrameMixKernel(
    sampleRate: Int,
    private val channels: Int,
    private val start: Long,
    private val duration: Long,
    private val bassSwap: Boolean
) {
    init {
        require(sampleRate > 0 && channels > 0 && start >= 0 && duration > 1)
    }

    private val lowpassA = FloatArray(channels)
    private val lowpassB = FloatArray(channels)
    private val bassAlpha = (1 - exp(-2 * PI * 160 / sampleRate)).toFloat()
    private var frame = 0L
    private var outgoing = 1f
    private var incoming = 0f
    private var outgoingBass = 0f
    private var incomingBass = 0f

    fun advanceTo(position: Long) {
        val progress = ((position - start).toDouble() / (duration - 1)).coerceIn(0.0, 1.0)
        val left = if (progress == 1.0) 0f else cos(progress * PI / 2).toFloat()
        val right = sin(progress * PI / 2).toFloat()
        val headroom = 1f / maxOf(1f, left + right)
        outgoing = left * headroom
        incoming = right * headroom
        if (bassSwap) {
            outgoingBass = smooth((progress - .08) / .42) * .65f
            incomingBass = smooth((.92 - progress) / .42) * .65f
        }
    }

    fun mixChannel(channel: Int, a: Float, b: Float): Float {
        if (bassSwap) {
            lowpassA[channel] += bassAlpha * (a - lowpassA[channel])
            lowpassB[channel] += bassAlpha * (b - lowpassB[channel])
        }
        return outgoing * (a - outgoingBass * lowpassA[channel]) +
            incoming * (b - incomingBass * lowpassB[channel])
    }

    /** Interleaved PCM. No decoded/source access and no allocation in the frame loop. */
    fun mix(a: FloatArray, b: FloatArray, output: FloatArray, frames: Int) {
        require(frames >= 0 && frames <= minOf(a.size, b.size, output.size) / channels)
        for (offset in 0 until frames) {
            advanceTo(frame)
            val index = offset * channels
            for (channel in 0 until channels) {
                output[index + channel] = mixChannel(channel, a[index + channel], b[index + channel])
            }
            frame++
        }
    }

    private fun smooth(value: Double): Float {
        val t = value.coerceIn(0.0, 1.0)
        return (t * t * (3 - 2 * t)).toFloat()
    }
}
