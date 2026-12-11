package com.ytmrs.lossless.player

internal data class LocalPcmHead(
    val sampleRate: Int,
    val channels: Int,
    val startUs: Long,
    val samples: FloatArray,
    val sampleCount: Int
)

/** Published by the player thread and read by the deck's Media3 rendering thread. */
internal class LocalPcmDeck {
    data class Format(val rate: Int, val channels: Int)
    @Volatile var format: Format? = null
    @Volatile var overlap: LocalPcmOverlap? = null
}

internal class LocalPcmOverlap(
    val head: LocalPcmHead,
    val startFrame: Long,
    val frameCount: Int,
    val cueFrame: Int
) {
    val kernel = FrameMixKernel(head.sampleRate, head.channels, startFrame, frameCount.toLong(), bassSwap = false)
    @Volatile var consumed = 0
        private set

    fun acceptThrough(relativeFrame: Long) {
        val relative = relativeFrame.coerceIn(0, frameCount.toLong()).toInt()
        if (relative > consumed) consumed = relative
    }
}
