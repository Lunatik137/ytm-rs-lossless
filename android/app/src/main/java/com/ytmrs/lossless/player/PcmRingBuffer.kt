package com.ytmrs.lossless.player

import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Lock-free single-producer / single-consumer interleaved float PCM ring buffer.
 * Zero allocations in read/write paths for deterministic realtime audio rendering.
 */
internal class PcmRingBuffer(requestedFrames: Int, val channels: Int = 2) {
    init {
        require(requestedFrames >= 1024 && channels in 1..2)
    }

    val capacityFrames: Int = run {
        var cap = 1024
        while (cap < requestedFrames) cap = cap shl 1
        cap
    }
    private val mask: Int = capacityFrames - 1
    private val buffer = FloatArray(capacityFrames * channels)
    private val writeIndex = AtomicLong(0L)
    private val readIndex = AtomicLong(0L)
    private val eosFlag = AtomicBoolean(false)

    fun availableToRead(): Int {
        val w = writeIndex.get()
        val r = readIndex.get()
        return (w - r).toInt().coerceIn(0, capacityFrames)
    }

    fun availableToWrite(): Int = capacityFrames - availableToRead()

    fun isEos(): Boolean = eosFlag.get()

    fun markEos() {
        eosFlag.set(true)
    }

    fun totalFramesWritten(): Long = writeIndex.get()

    fun totalFramesRead(): Long = readIndex.get()

    fun clear() {
        eosFlag.set(false)
        val w = writeIndex.get()
        readIndex.lazySet(w)
    }

    fun reset() {
        eosFlag.set(false)
        writeIndex.set(0L)
        readIndex.set(0L)
    }

    /** Producer only: writes up to [frames] interleaved frames from [src]. Returns frames written. */
    fun write(src: FloatArray, srcFrameOffset: Int, frames: Int): Int {
        if (frames <= 0) return 0
        val w = writeIndex.get()
        val r = readIndex.get()
        val free = capacityFrames - (w - r).toInt()
        val toWrite = minOf(frames, free)
        if (toWrite <= 0) return 0

        val startSlot = (w and mask.toLong()).toInt()
        val firstChunk = minOf(toWrite, capacityFrames - startSlot)
        val srcStart = srcFrameOffset * channels
        src.copyInto(buffer, startSlot * channels, srcStart, srcStart + firstChunk * channels)
        val remaining = toWrite - firstChunk
        if (remaining > 0) {
            src.copyInto(buffer, 0, srcStart + firstChunk * channels, srcStart + toWrite * channels)
        }
        writeIndex.lazySet(w + toWrite)
        return toWrite
    }

    /** Consumer only: reads up to [frames] interleaved frames into [dst]. Returns frames read. */
    fun read(dst: FloatArray, dstFrameOffset: Int, frames: Int): Int {
        if (frames <= 0) return 0
        val w = writeIndex.get()
        val r = readIndex.get()
        val avail = (w - r).toInt().coerceIn(0, capacityFrames)
        val toRead = minOf(frames, avail)
        if (toRead <= 0) return 0

        val startSlot = (r and mask.toLong()).toInt()
        val firstChunk = minOf(toRead, capacityFrames - startSlot)
        val dstStart = dstFrameOffset * channels
        buffer.copyInto(dst, dstStart, startSlot * channels, (startSlot + firstChunk) * channels)
        val remaining = toRead - firstChunk
        if (remaining > 0) {
            buffer.copyInto(dst, dstStart + firstChunk * channels, 0, remaining * channels)
        }
        readIndex.lazySet(r + toRead)
        return toRead
    }

    /** Consumer only: discards up to [frames] frames without copying. Returns frames discarded. */
    fun discard(frames: Int): Int {
        if (frames <= 0) return 0
        val w = writeIndex.get()
        val r = readIndex.get()
        val avail = (w - r).toInt().coerceIn(0, capacityFrames)
        val toDrop = minOf(frames, avail)
        if (toDrop > 0) readIndex.lazySet(r + toDrop)
        return toDrop
    }
}
