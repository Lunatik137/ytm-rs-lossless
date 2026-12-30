package com.ytmrs.lossless.player

import android.content.Context
import android.os.SystemClock
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.ForwardingAudioSink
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
        // Samsung's c2.sec.flac.decoder can accept a float PCM configuration
        // yet produce corrupt samples without a decoder exception. Prefer the
        // platform software FLAC decoder on both decks, retaining fallback.
        setMediaCodecSelector { mime, secure, tunneling ->
            val codecs = MediaCodecSelector.DEFAULT.getDecoderInfos(mime, secure, tunneling)
            if (mime == MimeTypes.AUDIO_FLAC && codecs.any { it.name.startsWith("c2.sec.flac.") }) {
                codecs.sortedBy { if (it.name.startsWith("c2.sec.flac.")) 1 else 0 }
            } else codecs
        }
        setEnableDecoderFallback(true)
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
    private val tracer get() = engine.lifecycleTracer()
    private val deckCounters get() = tracer.deck(slotIndex)
    private var sinkListener: AudioSink.Listener? = null
    private var sharedRoute = false
    private var encoding = C.ENCODING_INVALID
    private var rate = 48_000
    private var channels = 2
    private var bytesPerSample = 0
    private var notifiedAdvancing = false
    private var reportedEnded = false
    private var playing = false
    @Volatile private var outputStreamOffsetUs = 0L
    private var requestedPlaybackParameters = PlaybackParameters.DEFAULT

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
            super.setPlaybackParameters(requestedPlaybackParameters)
            return
        }
        encoding = inputFormat.pcmEncoding
        bytesPerSample = width
        rate = inputFormat.sampleRate
        channels = inputFormat.channelCount
        notifiedAdvancing = false
        reportedEnded = false
        val cueUs = if (slot.role == SharedPcmMixerEngine.DeckRole.STANDBY_PREROLL) slot.targetCueUs else 0L
        if (slot.role == SharedPcmMixerEngine.DeckRole.ACTIVE) {
            engine.setPlaybackSpeed(requestedPlaybackParameters.speed)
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
        deckCounters.playEvents.incrementAndGet()
        deckCounters.producerState.set(PcmLifecycleTracer.ProducerState.PLAYING.code)
        tracer.record(
            slotIndex,
            slot.deckGenId,
            PcmLifecycleTracer.EventKind.SINK_PLAY,
            slot.role.ordinal.toLong(),
            slot.ring.availableToRead().toLong(),
            if (slot.ring.isEos()) 1L else 0L
        )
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
        deckCounters.pauseEvents.incrementAndGet()
        deckCounters.producerState.set(PcmLifecycleTracer.ProducerState.PAUSED.code)
        tracer.record(
            slotIndex,
            slot.deckGenId,
            PcmLifecycleTracer.EventKind.SINK_PAUSE,
            slot.role.ordinal.toLong(),
            slot.ring.availableToRead().toLong(),
            0L
        )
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
        deckCounters.sinkReceivedFrames.addAndGet(totalFrames.toLong())
        deckCounters.lastPresentationTimeUs.set(presentationTimeUs)
        if (role == SharedPcmMixerEngine.DeckRole.IDLE) {
            // Drain silently if a stopped deck still flushes one last buffer.
            deckCounters.producerState.set(PcmLifecycleTracer.ProducerState.IDLE_DRAIN.code)
            tracer.record(
                slotIndex,
                s.deckGenId,
                PcmLifecycleTracer.EventKind.SINK_HANDLE_BUFFER_IDLE_DRAIN,
                totalFrames.toLong(),
                presentationTimeUs,
                0L
            )
            buffer.position(buffer.limit())
            return true
        }

        // Sample-accurate cue trimming on standby pre-roll before entering the ring buffer.
        if ((role == SharedPcmMixerEngine.DeckRole.STANDBY_PREROLL || role == SharedPcmMixerEngine.DeckRole.MIXING_INCOMING) &&
            s.basePtsUs == Long.MIN_VALUE && s.targetCueUs > 0L
        ) {
            val cuePtsUs = outputStreamOffsetUs + s.targetCueUs
            val endUs = presentationTimeUs + totalFrames.toLong() * 1_000_000L / rate
            if (endUs <= cuePtsUs) {
                buffer.position(buffer.limit())
                return true
            }
            if (presentationTimeUs < cuePtsUs) {
                val skipFrames = ((cuePtsUs - presentationTimeUs) * rate / 1_000_000L).toInt()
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
            s.ring.availableToRead() >= s.prerollCapFrames
        ) {
            deckCounters.sinkBackpressureEvents.incrementAndGet()
            deckCounters.sinkLastBackpressureReason.set(1)
            deckCounters.producerState.set(PcmLifecycleTracer.ProducerState.BACKPRESSURED.code)
            return false
        }
        val maxWrite = minOf(availableFrames, s.ring.availableToWrite(), convertScratch.size / 2)
        if (maxWrite <= 0) {
            deckCounters.sinkBackpressureEvents.incrementAndGet()
            deckCounters.sinkLastBackpressureReason.set(2)
            deckCounters.producerState.set(PcmLifecycleTracer.ProducerState.BACKPRESSURED.code)
            return false
        }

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
            deckCounters.sinkAcceptedFrames.addAndGet(written.toLong())
            deckCounters.ringWrittenFrames.addAndGet(written.toLong())
            deckCounters.ringOccupancyFrames.set(s.ring.availableToRead())
            deckCounters.lastSinkAcceptMonoNs.set(System.nanoTime())
            deckCounters.producerState.set(
                if (playing) PcmLifecycleTracer.ProducerState.PLAYING.code
                else PcmLifecycleTracer.ProducerState.CONFIGURED.code
            )
            if (deckCounters.sinkAcceptedFrames.get() <= written.toLong()) {
                tracer.record(
                    slotIndex,
                    s.deckGenId,
                    PcmLifecycleTracer.EventKind.SINK_HANDLE_BUFFER_ACCEPT,
                    written.toLong(),
                    ptsUs,
                    role.ordinal.toLong()
                )
            }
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
        val firstEos = !slot.ring.isEos()
        slot.ring.markEos()
        if (firstEos) {
            deckCounters.eosEvents.incrementAndGet()
            deckCounters.producerState.set(PcmLifecycleTracer.ProducerState.EOS.code)
            tracer.record(
                slotIndex,
                slot.deckGenId,
                PcmLifecycleTracer.EventKind.SINK_EOS,
                slot.ring.availableToRead().toLong(),
                deckCounters.sinkAcceptedFrames.get(),
                0L
            )
        }
    }

    override fun isEnded(): Boolean {
        if (!sharedRoute) return super.isEnded()
        val s = slot
        val drained = s.ring.isEos() && s.ring.availableToRead() == 0
        val ended = drained && (
            s.role == SharedPcmMixerEngine.DeckRole.IDLE ||
                (s.role == SharedPcmMixerEngine.DeckRole.ACTIVE && !engine.isMixing())
            )
        if (ended && !reportedEnded) {
            reportedEnded = true
            tracer.record(slotIndex, s.deckGenId, PcmLifecycleTracer.EventKind.SINK_IS_ENDED_TRUE, 0L, 0L, 0L)
        }
        return ended
    }

    override fun hasPendingData(): Boolean {
        if (!sharedRoute) return super.hasPendingData()
        return slot.ring.availableToRead() > 0
    }

    override fun getCurrentPositionUs(sourceEnded: Boolean): Long {
        if (!sharedRoute) return super.getCurrentPositionUs(sourceEnded)
        val s = slot
        if (s.role == SharedPcmMixerEngine.DeckRole.STANDBY_PREROLL) {
            if (s.basePtsUs != Long.MIN_VALUE) return s.basePtsUs
            return if (outputStreamOffsetUs > 0L) outputStreamOffsetUs + s.targetCueUs
            else AudioSink.CURRENT_POSITION_NOT_SET
        }
        if (s.basePtsUs == Long.MIN_VALUE) {
            return AudioSink.CURRENT_POSITION_NOT_SET
        }
        val bufferedSourceUs = (engine.getOutputLatencyUs() * engine.playbackSpeedFactor()).toLong()
        return (s.currentPositionUs() - bufferedSourceUs).coerceAtLeast(s.basePtsUs)
    }

    override fun setPlaybackParameters(playbackParameters: PlaybackParameters) {
        requestedPlaybackParameters = playbackParameters
        if (!sharedRoute) {
            super.setPlaybackParameters(playbackParameters)
            return
        }
        tracer.record(
            slotIndex,
            slot.deckGenId,
            PcmLifecycleTracer.EventKind.SINK_PARAMS,
            (playbackParameters.speed * 1000f).roundToInt().toLong(),
            slot.role.ordinal.toLong(),
            0L
        )
        if (slot.role == SharedPcmMixerEngine.DeckRole.ACTIVE) {
            engine.setPlaybackSpeed(playbackParameters.speed)
        }
    }

    override fun getPlaybackParameters(): PlaybackParameters =
        if (sharedRoute) requestedPlaybackParameters else super.getPlaybackParameters()

    override fun setVolume(volume: Float) {
        if (!sharedRoute) {
            super.setVolume(volume)
        }
        // In SharedMixer mode, per-deck gains and headroom are managed inside SharedPcmMixerEngine.
    }

    override fun setAudioAttributes(audioAttributes: androidx.media3.common.AudioAttributes) {
        tracer.record(
            slotIndex,
            slot.deckGenId,
            PcmLifecycleTracer.EventKind.SINK_AUDIO_ATTRS,
            if (sharedRoute) 1L else 0L,
            slot.role.ordinal.toLong(),
            0L
        )
        if (!sharedRoute) {
            super.setAudioAttributes(audioAttributes)
        }
    }

    override fun setAudioSessionId(audioSessionId: Int) {
        if (!sharedRoute) {
            super.setAudioSessionId(audioSessionId)
        }
    }

    override fun setAuxEffectInfo(auxEffectInfo: androidx.media3.common.AuxEffectInfo) {
        if (!sharedRoute) {
            super.setAuxEffectInfo(auxEffectInfo)
        }
    }

    override fun setSkipSilenceEnabled(skipSilenceEnabled: Boolean) {
        if (!sharedRoute) {
            super.setSkipSilenceEnabled(skipSilenceEnabled)
        }
    }

    override fun setOutputStreamOffsetUs(outputStreamOffsetUs: Long) {
        this.outputStreamOffsetUs = outputStreamOffsetUs
        if (!sharedRoute) {
            super.setOutputStreamOffsetUs(outputStreamOffsetUs)
            return
        }
        tracer.record(
            slotIndex,
            slot.deckGenId,
            PcmLifecycleTracer.EventKind.SINK_STREAM_OFFSET,
            outputStreamOffsetUs,
            slot.role.ordinal.toLong(),
            0L
        )
    }

    override fun handleDiscontinuity() {
        if (!sharedRoute) {
            super.handleDiscontinuity()
            return
        }
        tracer.record(
            slotIndex,
            slot.deckGenId,
            PcmLifecycleTracer.EventKind.SINK_DISCONTINUITY,
            slot.role.ordinal.toLong(),
            slot.ring.availableToRead().toLong(),
            0L
        )
    }

    override fun flush() {
        if (!sharedRoute) {
            super.flush()
            return
        }
        notifiedAdvancing = false
        reportedEnded = false
        deckCounters.flushEvents.incrementAndGet()
        deckCounters.producerState.set(PcmLifecycleTracer.ProducerState.FLUSHED.code)
        tracer.record(
            slotIndex,
            slot.deckGenId,
            PcmLifecycleTracer.EventKind.SINK_FLUSH,
            slot.role.ordinal.toLong(),
            slot.ring.availableToRead().toLong(),
            0L
        )
        slot.resetForFlush(if (slot.role == SharedPcmMixerEngine.DeckRole.STANDBY_PREROLL) slot.targetCueUs else 0L)
    }

    override fun reset() {
        playing = false
        notifiedAdvancing = false
        reportedEnded = false
        outputStreamOffsetUs = 0L
        if (!sharedRoute) {
            super.reset()
            return
        }
        deckCounters.resetEvents.incrementAndGet()
        deckCounters.producerState.set(PcmLifecycleTracer.ProducerState.RESET.code)
        tracer.record(
            slotIndex,
            slot.deckGenId,
            PcmLifecycleTracer.EventKind.SINK_RESET,
            slot.role.ordinal.toLong(),
            slot.ring.availableToRead().toLong(),
            0L
        )
        slot.resetForFlush(0L)
    }

    override fun release() {
        if (!sharedRoute) {
            super.release()
            return
        }
        deckCounters.releaseEvents.incrementAndGet()
        tracer.record(
            slotIndex,
            slot.deckGenId,
            PcmLifecycleTracer.EventKind.SINK_RELEASE,
            slot.role.ordinal.toLong(),
            0L,
            0L
        )
    }

    private fun readPcmSample(buffer: ByteBuffer, offset: Int): Float = when (encoding) {
        C.ENCODING_PCM_FLOAT -> buffer.getFloat(offset)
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
    private val flowProcessor = FlowStageProcessor()
    private var processStage = false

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
        if (sourceStart < 0 && !bypassingBuffer) {
            updateGainRoute()
            if (StageBus.watching != null && !processStage && channels == 2 && bytesPerSample > 0 && rate > 0) {
                var at = buffer.position()
                while (at + 2*bytesPerSample <= buffer.limit()) {
                    flowProcessor.measure(readSample(buffer,at),readSample(buffer,at+bytesPerSample))
                    at += 2*bytesPerSample
                }
            }
        }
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
                if (processStage) {
                    fun input(channel: Int): Float {
                        val sample = readSample(buffer, offset + channel * bytesPerSample)
                        if (mix == null) return sample * gain
                        val incoming = mix.head.samples[(mix.cueFrame + relative.toInt()) * channels + channel]
                        return mix.kernel.mixChannel(channel, sample, incoming) * gain
                    }
                    flowProcessor.frame(input(0), input(1))
                    writeSample(flowProcessor.left)
                    writeSample(flowProcessor.right)
                    offset += frameBytes
                } else repeat(channels) { channel ->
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
        flowProcessor.reset()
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
        processStage = channels == 2 && flowProcessor.begin(rate, StageBus.config, StageBus.comparing)
        val next = bytesPerSample > 0 && channels > 0 && rate > 0 && (enabled() || processStage)
        if (next != software) {
            previousGain = Float.NaN
            software = next
            super.setVolume(if (software) 1f else volume)
        }
    }
}
