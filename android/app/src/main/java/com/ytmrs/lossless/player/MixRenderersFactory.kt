package com.ytmrs.lossless.player

import android.content.Context
import android.os.SystemClock
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.ForwardingAudioSink
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.roundToInt

@UnstableApi
internal class MixRenderersFactory(
    context: Context,
    private val localDeck: LocalPcmDeck? = null,
    private val mixerEngine: SharedPcmMixerEngine? = null,
    private val slotIndex: Int = 0,
    private val useSharedMixer: () -> Boolean = { false },
    private val usePcmGain: () -> Boolean
) : DefaultRenderersFactory(context) {
    init {
        setMediaCodecSelector { mimeType, secure, tunneling ->
            val decoders = MediaCodecSelector.DEFAULT.getDecoderInfos(mimeType, secure, tunneling)
            if (mimeType == MimeTypes.AUDIO_FLAC && useSharedMixer() && android.os.Build.DEVICE == "r0q" &&
                decoders.firstOrNull()?.name == "c2.sec.flac.decoder"
            ) {
                // S22 r0q returns invalid PCM from this decoder when the shared sink requests float output.
                val reference = decoders.firstOrNull { it.name == "c2.android.flac.decoder" }
                if (reference == null) decoders else listOf(reference) + decoders.filterNot { it == reference }
            } else {
                decoders
            }
        }
    }

    override fun buildAudioSink(
        context: Context,
        enableFloatOutput: Boolean,
        enableAudioTrackPlaybackParams: Boolean
    ): AudioSink? = super.buildAudioSink(context, enableFloatOutput, enableAudioTrackPlaybackParams)
        ?.let { base ->
            val gainSink = PcmGainSink(base, usePcmGain, localDeck)
            if (mixerEngine != null) {
                SharedMixerDeckSink(gainSink, mixerEngine, slotIndex, useSharedMixer, usePcmGain)
            } else {
                gainSink
            }
        }
}

/**
 * AudioSink wrapper that feeds raw decoded PCM from an ExoPlayer deck into SharedPcmMixerEngine
 * when Shared PCM Mixer is active, and cleanly delegates to the underlying native/PcmGain sink
 * when TransitionMode is OFF or the shared mixer feature flag is disabled.
 */
@UnstableApi
private class SharedMixerDeckSink(
    delegate: AudioSink,
    private val engine: SharedPcmMixerEngine,
    private val slotIndex: Int,
    private val useSharedMixer: () -> Boolean,
    private val protectHeadroom: () -> Boolean
) : ForwardingAudioSink(delegate) {
    private val slot get() = engine.slot(slotIndex)
    private var sinkListener: AudioSink.Listener? = null
    private var sharedRoute = false
    private var encoding = C.ENCODING_INVALID
    private var rate = 48_000
    private var channels = 2
    private var bytesPerSample = 0
    private var notifiedAdvancing = false
    private var playing = false

    // Pre-allocated stereo float scratch for zero-alloc decoding to ring buffer.
    private val convertScratch = FloatArray(16_384 * 2)

    override fun setListener(listener: AudioSink.Listener) {
        sinkListener = listener
        super.setListener(listener)
    }

    override fun supportsFormat(format: Format): Boolean {
        if (useSharedMixer() && format.sampleMimeType == MimeTypes.AUDIO_RAW &&
            format.channelCount in 1..2 && pcmWidth(format.pcmEncoding) > 0
        ) {
            return true
        }
        return super.supportsFormat(format)
    }

    override fun getFormatSupport(format: Format): Int {
        if (useSharedMixer() && format.sampleMimeType == MimeTypes.AUDIO_RAW &&
            format.channelCount in 1..2 && pcmWidth(format.pcmEncoding) > 0
        ) {
            return AudioSink.SINK_FORMAT_SUPPORTED_DIRECTLY
        }
        return super.getFormatSupport(format)
    }

    override fun configure(inputFormat: Format, specifiedBufferSize: Int, outputChannels: IntArray?) {
        val width = if (inputFormat.sampleMimeType == MimeTypes.AUDIO_RAW) pcmWidth(inputFormat.pcmEncoding) else 0
        val canShare = useSharedMixer() && width > 0 && inputFormat.channelCount in 1..2 && inputFormat.sampleRate > 0
        sharedRoute = canShare
        if (!canShare) {
            super.configure(inputFormat, specifiedBufferSize, outputChannels)
            return
        }
        encoding = inputFormat.pcmEncoding
        bytesPerSample = width
        rate = inputFormat.sampleRate
        channels = inputFormat.channelCount
        notifiedAdvancing = false
        val cueUs = if (slot.role == SharedPcmMixerEngine.DeckRole.STANDBY_PREROLL) slot.targetCueUs else 0L
        if (slot.role == SharedPcmMixerEngine.DeckRole.ACTIVE) {
            engine.configureOutputRate(rate, protectHeadroom())
        }
        slot.configureInput(rate, channels, engine.outputRate(), cueUs)
        if (playing && slot.role == SharedPcmMixerEngine.DeckRole.ACTIVE) {
            engine.setPlaying(true)
        }
    }

    override fun play() {
        playing = true
        if (!sharedRoute) {
            super.play()
            return
        }
        if (com.ytmrs.lossless.BuildConfig.DEBUG) {
            android.util.Log.d("MixAudio", "event=sink_play slot=$slotIndex role=${slot.role} ring=${slot.ring.availableToRead()}")
        }
        if (slot.role == SharedPcmMixerEngine.DeckRole.ACTIVE) {
            engine.setPlaying(true)
        }
    }

    override fun pause() {
        playing = false
        if (!sharedRoute) {
            super.pause()
            return
        }
        if (com.ytmrs.lossless.BuildConfig.DEBUG) {
            android.util.Log.d("MixAudio", "event=sink_pause slot=$slotIndex role=${slot.role}")
        }
        if (slot.role == SharedPcmMixerEngine.DeckRole.ACTIVE) {
            engine.setPlaying(false)
        }
    }

    override fun handleBuffer(buffer: ByteBuffer, presentationTimeUs: Long, encodedAccessUnitCount: Int): Boolean {
        if (!sharedRoute) {
            return super.handleBuffer(buffer, presentationTimeUs, encodedAccessUnitCount)
        }
        if (!buffer.hasRemaining()) return true
        val frameBytes = channels * bytesPerSample
        val totalFrames = buffer.remaining() / frameBytes
        if (totalFrames <= 0) return true

        val s = slot
        val role = s.role
        if (role == SharedPcmMixerEngine.DeckRole.IDLE) {
            // Drain silently if a stopped deck still flushes one last buffer.
            buffer.position(buffer.limit())
            return true
        }

        // Sample-accurate cue trimming on standby pre-roll before entering the ring buffer.
        if ((role == SharedPcmMixerEngine.DeckRole.STANDBY_PREROLL || role == SharedPcmMixerEngine.DeckRole.MIXING_INCOMING) &&
            s.basePtsUs == Long.MIN_VALUE && s.targetCueUs > 0L
        ) {
            val endUs = presentationTimeUs + totalFrames.toLong() * 1_000_000L / rate
            if (endUs <= s.targetCueUs) {
                buffer.position(buffer.limit())
                return true
            }
            if (presentationTimeUs < s.targetCueUs) {
                val skipFrames = ((s.targetCueUs - presentationTimeUs) * rate / 1_000_000L).toInt()
                    .coerceIn(0, totalFrames - 1)
                if (skipFrames > 0) {
                    buffer.position(buffer.position() + skipFrames * frameBytes)
                    val remainingFrames = totalFrames - skipFrames
                    val trimmedPtsUs = presentationTimeUs + skipFrames.toLong() * 1_000_000L / rate
                    return writePcmFrames(s, role, buffer, remainingFrames, trimmedPtsUs)
                }
            }
        }

        return writePcmFrames(s, role, buffer, totalFrames, presentationTimeUs)
    }

    private fun writePcmFrames(
        s: SharedPcmMixerEngine.DeckSlot,
        role: SharedPcmMixerEngine.DeckRole,
        buffer: ByteBuffer,
        availableFrames: Int,
        ptsUs: Long
    ): Boolean {
        if (role == SharedPcmMixerEngine.DeckRole.STANDBY_PREROLL &&
            s.ring.availableToRead() >= s.prerollTargetFrames
        ) {
            return false
        }
        val maxWrite = minOf(availableFrames, s.ring.availableToWrite(), convertScratch.size / 2)
        if (maxWrite <= 0) return false

        val order = buffer.order()
        buffer.order(ByteOrder.LITTLE_ENDIAN)
        var pos = buffer.position()
        val frameBytes = channels * bytesPerSample
        var f = 0
        while (f < maxWrite) {
            val outIdx = f * 2
            if (channels == 1) {
                val sample = readPcmSample(buffer, pos)
                convertScratch[outIdx] = sample
                convertScratch[outIdx + 1] = sample
            } else {
                convertScratch[outIdx] = readPcmSample(buffer, pos)
                convertScratch[outIdx + 1] = readPcmSample(buffer, pos + bytesPerSample)
            }
            pos += frameBytes
            f++
        }
        buffer.order(order)

        if (s.basePtsUs == Long.MIN_VALUE) {
            s.basePtsUs = ptsUs
        }
        val written = s.ring.write(convertScratch, 0, maxWrite)
        if (written > 0) {
            buffer.position(buffer.position() + written * frameBytes)
            if (!notifiedAdvancing && role == SharedPcmMixerEngine.DeckRole.ACTIVE) {
                notifiedAdvancing = true
                sinkListener?.onPositionAdvancing(SystemClock.elapsedRealtime())
            }
        }
        return !buffer.hasRemaining()
    }

    override fun playToEndOfStream() {
        if (!sharedRoute) {
            super.playToEndOfStream()
            return
        }
        slot.ring.markEos()
    }

    override fun isEnded(): Boolean {
        if (!sharedRoute) return super.isEnded()
        val s = slot
        return s.role == SharedPcmMixerEngine.DeckRole.ACTIVE &&
            !engine.isMixing() &&
            s.outputDrained &&
            s.ring.isEos() &&
            s.ring.availableToRead() == 0
    }

    override fun hasPendingData(): Boolean {
        if (!sharedRoute) return super.hasPendingData()
        val s = slot
        return s.ring.availableToRead() > 0 ||
            (s.role == SharedPcmMixerEngine.DeckRole.ACTIVE && s.ring.isEos() && !s.outputDrained)
    }

    override fun getCurrentPositionUs(sourceEnded: Boolean): Long {
        if (!sharedRoute) return super.getCurrentPositionUs(sourceEnded)
        val s = slot
        if (s.role == SharedPcmMixerEngine.DeckRole.STANDBY_PREROLL) {
            return s.targetCueUs
        }
        if (s.basePtsUs == Long.MIN_VALUE) {
            return AudioSink.CURRENT_POSITION_NOT_SET
        }
        return (s.currentPositionUs() - engine.getOutputLatencyUs()).coerceAtLeast(0L)
    }

    override fun setPlaybackParameters(playbackParameters: PlaybackParameters) {
        if (!sharedRoute) {
            super.setPlaybackParameters(playbackParameters)
            return
        }
        if (slot.role == SharedPcmMixerEngine.DeckRole.ACTIVE) {
            engine.setPlaybackSpeed(playbackParameters.speed)
        }
    }

    override fun setVolume(volume: Float) {
        if (!sharedRoute) {
            super.setVolume(volume)
        }
        // In SharedMixer mode, per-deck gains and headroom are managed inside SharedPcmMixerEngine.
    }

    override fun flush() {
        if (!sharedRoute) {
            super.flush()
            return
        }
        notifiedAdvancing = false
        slot.resetForFlush(if (slot.role == SharedPcmMixerEngine.DeckRole.STANDBY_PREROLL) slot.targetCueUs else 0L)
    }

    override fun reset() {
        playing = false
        notifiedAdvancing = false
        if (!sharedRoute) {
            super.reset()
            return
        }
        slot.resetForFlush(0L)
    }

    private fun readPcmSample(buffer: ByteBuffer, offset: Int): Float = when (encoding) {
        C.ENCODING_PCM_FLOAT -> {
            val sample = buffer.getFloat(offset)
            if (sample.isFinite()) sample else 0f
        }
        C.ENCODING_PCM_16BIT -> buffer.getShort(offset) / 32768f
        C.ENCODING_PCM_32BIT -> buffer.getInt(offset) / 2147483648f
        C.ENCODING_PCM_24BIT -> {
            val b0 = buffer.get(offset).toInt() and 255
            val b1 = buffer.get(offset + 1).toInt() and 255
            val b2 = buffer.get(offset + 2).toInt()
            ((b2 shl 16) or (b1 shl 8) or b0) / 8388608f
        }
        C.ENCODING_PCM_8BIT -> ((buffer.get(offset).toInt() and 255) - 128) / 128f
        else -> 0f
    }

    private fun pcmWidth(enc: Int): Int = when (enc) {
        C.ENCODING_PCM_8BIT -> 1
        C.ENCODING_PCM_16BIT -> 2
        C.ENCODING_PCM_24BIT -> 3
        C.ENCODING_PCM_FLOAT, C.ENCODING_PCM_32BIT -> 4
        else -> 0
    }
}

/** Applies deck gain before the platform mixer for raw PCM, retaining Media3's normal sink and timestamps. */
@UnstableApi
private class PcmGainSink(
    delegate: AudioSink,
    private val enabled: () -> Boolean,
    private val localDeck: LocalPcmDeck?
) : ForwardingAudioSink(delegate) {
    private val scratch = ByteBuffer.allocateDirect(64 * 1024).order(ByteOrder.LITTLE_ENDIAN)
    private var volume = 1f
    private var software = false
    private var encoding = C.ENCODING_INVALID
    private var rate = 0
    private var channels = 0
    private var bytesPerSample = 0
    private var pendingBytes = 0
    private var sourceStart = -1
    private var bypassingBuffer = false
    private var previousGain = Float.NaN
    private var streamOffsetUs = 0L
    private var pendingOverlap: LocalPcmOverlap? = null
    private var pendingOverlapEnd = 0L

    override fun setOutputStreamOffsetUs(outputStreamOffsetUs: Long) {
        streamOffsetUs = outputStreamOffsetUs
        super.setOutputStreamOffsetUs(outputStreamOffsetUs)
    }

    override fun configure(inputFormat: Format, specifiedBufferSize: Int, outputChannels: IntArray?) {
        super.configure(inputFormat, specifiedBufferSize, outputChannels)
        encoding = inputFormat.pcmEncoding
        bytesPerSample = if (inputFormat.sampleMimeType != MimeTypes.AUDIO_RAW) 0 else when (encoding) {
            C.ENCODING_PCM_16BIT -> 2
            C.ENCODING_PCM_FLOAT, C.ENCODING_PCM_32BIT -> 4
            C.ENCODING_PCM_24BIT -> 3
            else -> 0
        }
        rate = inputFormat.sampleRate
        channels = inputFormat.channelCount
        localDeck?.format = if (bytesPerSample > 0 && channels in 1..2 && rate > 0) LocalPcmDeck.Format(rate, channels) else null
        clearInput()
        updateGainRoute()
    }

    override fun setVolume(volume: Float) {
        this.volume = volume
        if (pendingBytes == 0 && !bypassingBuffer && sourceStart < 0) updateGainRoute()
        super.setVolume(if (software) 1f else volume)
    }

    override fun handleBuffer(buffer: ByteBuffer, presentationTimeUs: Long, encodedAccessUnitCount: Int): Boolean {
        if (sourceStart < 0 && !bypassingBuffer) updateGainRoute()
        if (!software || bypassingBuffer) {
            val complete = super.handleBuffer(buffer, presentationTimeUs, encodedAccessUnitCount)
            bypassingBuffer = !complete
            return complete
        }
        val frameBytes = channels * bytesPerSample
        if (!buffer.hasRemaining()) return true
        if (sourceStart < 0) sourceStart = buffer.position()
        val frameOffset = (buffer.position() - sourceStart).toLong() / frameBytes
        val timeUs = presentationTimeUs + frameOffset * 1_000_000L / rate
        if (pendingBytes == 0) {
            val frames = minOf(buffer.remaining(), scratch.capacity()) / frameBytes
            check(frames > 0 && buffer.remaining() % frameBytes == 0)
            pendingBytes = frames * frameBytes
            scratch.clear()
            var offset = buffer.position()
            var gain = previousGain.takeIf(Float::isFinite) ?: volume
            val rampFrames = (rate / 200).coerceAtLeast(1)
            val step = (volume - gain) / rampFrames
            val overlap = localDeck?.overlap?.takeIf { it.head.sampleRate == rate && it.head.channels == channels }
            val firstFrame = kotlin.math.round((presentationTimeUs - streamOffsetUs) * rate / 1_000_000.0).toLong() + frameOffset
            val overlapOffset = firstFrame - (overlap?.startFrame ?: 0)
            repeat(frames) { frame ->
                if (frame < rampFrames) gain += step else gain = volume
                val relative = overlapOffset + frame
                val mix = overlap?.takeIf { relative in 0 until it.frameCount.toLong() }
                if (mix != null) {
                    mix.kernel.advanceTo(firstFrame + frame)
                    pendingOverlap = mix
                    pendingOverlapEnd = relative + 1
                }
                repeat(channels) { channel ->
                    if (mix != null) {
                        val a = readSample(buffer, offset)
                        val b = mix.head.samples[(mix.cueFrame + relative.toInt()) * channels + channel]
                        writeSample((mix.kernel.mixChannel(channel, a, b) * gain).coerceIn(-1f, 1f))
                    } else {
                        when (encoding) {
                            C.ENCODING_PCM_16BIT -> scratch.putShort((buffer.getShort(offset) * gain).roundToInt().toShort())
                            C.ENCODING_PCM_FLOAT -> scratch.putFloat(buffer.getFloat(offset) * gain)
                            C.ENCODING_PCM_32BIT -> scratch.putInt((buffer.getInt(offset) * gain.toDouble()).toInt())
                            C.ENCODING_PCM_24BIT -> {
                                val input = (buffer.get(offset).toInt() and 255) or
                                    ((buffer.get(offset + 1).toInt() and 255) shl 8) or
                                    (buffer.get(offset + 2).toInt() shl 16)
                                val output = (input * gain).roundToInt()
                                scratch.put(output.toByte()).put((output shr 8).toByte()).put((output shr 16).toByte())
                            }
                        }
                    }
                    offset += bytesPerSample
                }
            }
            previousGain = gain
            scratch.flip()
        }
        if (!super.handleBuffer(scratch, timeUs, encodedAccessUnitCount)) return false
        pendingOverlap?.acceptThrough(pendingOverlapEnd)
        pendingOverlap = null
        buffer.position(buffer.position() + pendingBytes)
        pendingBytes = 0
        return if (buffer.hasRemaining()) false else {
            sourceStart = -1
            true
        }
    }

    override fun flush() {
        clearInput()
        super.flush()
    }

    override fun reset() {
        clearInput()
        super.reset()
    }

    private fun clearInput() {
        pendingBytes = 0
        pendingOverlap = null
        sourceStart = -1
        bypassingBuffer = false
        previousGain = Float.NaN
    }

    private fun readSample(buffer: ByteBuffer, offset: Int): Float = when (encoding) {
        C.ENCODING_PCM_FLOAT -> buffer.getFloat(offset)
        C.ENCODING_PCM_16BIT -> buffer.getShort(offset) / 32768f
        C.ENCODING_PCM_32BIT -> buffer.getInt(offset) / 2147483648f
        else -> ((buffer.get(offset).toInt() and 255) or ((buffer.get(offset + 1).toInt() and 255) shl 8) or
            (buffer.get(offset + 2).toInt() shl 16)) / 8388608f
    }

    private fun writeSample(value: Float) {
        when (encoding) {
            C.ENCODING_PCM_FLOAT -> scratch.putFloat(value)
            C.ENCODING_PCM_16BIT -> scratch.putShort((value * 32768).roundToInt().coerceIn(-32768, 32767).toShort())
            C.ENCODING_PCM_32BIT -> scratch.putInt((value * 2147483648.0).toInt())
            C.ENCODING_PCM_24BIT -> {
                val v = (value * 8388608).roundToInt().coerceIn(-8388608, 8388607)
                scratch.put(v.toByte()).put((v shr 8).toByte()).put((v shr 16).toByte())
            }
        }
    }

    private fun updateGainRoute() {
        val next = bytesPerSample > 0 && channels > 0 && rate > 0 && enabled()
        if (next != software) {
            previousGain = Float.NaN
            software = next
            super.setVolume(if (software) 1f else volume)
        }
    }
}
