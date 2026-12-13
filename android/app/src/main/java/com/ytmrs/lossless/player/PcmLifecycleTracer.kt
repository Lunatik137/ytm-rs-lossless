package com.ytmrs.lossless.player

import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/**
 * Lock-free, zero-allocation monotonic PCM lifecycle tracer & starvation analyzer.
 *
 * Realtime audio threads (AudioTrack render thread and MediaCodec decoder/sink thread)
 * write exclusively to primitive atomics and a fixed-capacity primitive circular buffer.
 * Timeline serialization and Logcat emission occur strictly off the realtime audio thread.
 */
internal class PcmLifecycleTracer {
    enum class EventKind(val code: Int, val label: String) {
        SINK_CONFIGURE(1, "sink_configure"),
        SINK_PLAY(2, "sink_play"),
        SINK_PAUSE(3, "sink_pause"),
        SINK_HANDLE_BUFFER_ACCEPT(4, "sink_handle_accept"),
        SINK_HANDLE_BUFFER_BACKPRESSURE(5, "sink_handle_backpressure"),
        SINK_HANDLE_BUFFER_IDLE_DRAIN(6, "sink_handle_idle_drain"),
        SINK_EOS(7, "sink_eos"),
        SINK_FLUSH(8, "sink_flush"),
        SINK_RESET(9, "sink_reset"),
        SINK_RELEASE(10, "sink_release"),
        SINK_PARAMS(11, "sink_params"),
        SINK_DISCONTINUITY(12, "sink_discontinuity"),
        RING_RESET(13, "ring_reset"),
        MIX_SCHEDULED(14, "mix_scheduled"),
        MIX_HANDOFF_PROMOTE(15, "mix_handoff_promote"),
        BRIDGE_SWAP_BEGIN(16, "bridge_swap_begin"),
        BRIDGE_SWAP_END(17, "bridge_swap_end"),
        ACTIVATE_SLOT(18, "activate_slot"),
        STARVATION_START(19, "starvation_start"),
        STARVATION_RECOVERED(20, "starvation_recovered"),
        AUDIO_DISCONTINUITY(21, "audio_discontinuity"),
        AUDIOTRACK_WRITE_STALL(22, "audiotrack_write_stall"),
        EXO_STATE(23, "exo_state"),
        SINK_AUDIO_ATTRS(24, "sink_audio_attrs"),
        SINK_STREAM_OFFSET(25, "sink_stream_offset"),
        SINK_IS_ENDED_TRUE(26, "sink_is_ended_true");

        companion object {
            private val byCode = entries.associateBy { it.code }
            fun fromCode(code: Int): EventKind? = byCode[code]
        }
    }

    enum class ProducerState(val code: Int, val label: String) {
        UNCONFIGURED(0, "UNCONFIGURED"),
        CONFIGURED(1, "CONFIGURED"),
        PLAYING(2, "PLAYING"),
        PAUSED(3, "PAUSED"),
        BACKPRESSURED(4, "BACKPRESSURED"),
        EOS(5, "EOS"),
        IDLE_DRAIN(6, "IDLE_DRAIN"),
        FLUSHED(7, "FLUSHED"),
        RESET(8, "RESET")
    }

    enum class ConsumerState(val code: Int, val label: String) {
        IDLE(0, "IDLE"),
        PREROLL_WAIT(1, "PREROLL_WAIT"),
        ACTIVE_PULL(2, "ACTIVE_PULL"),
        MIX_PULL(3, "MIX_PULL"),
        STARVING(4, "STARVING"),
        EOS_DRAINED(5, "EOS_DRAINED")
    }

    class DeckCounters(val slotIndex: Int) {
        val generationId = AtomicLong(1L)
        val decoderInputBuffers = AtomicLong(0L)
        val decoderOutputBuffers = AtomicLong(0L)
        val decoderSkippedBuffers = AtomicLong(0L)
        val decoderDroppedBuffers = AtomicLong(0L)
        val sinkReceivedFrames = AtomicLong(0L)
        val sinkAcceptedFrames = AtomicLong(0L)
        val sinkBackpressureEvents = AtomicLong(0L)
        val sinkLastBackpressureReason = AtomicInteger(0) // 1=STANDBY_CAP, 2=RING_FULL
        val ringWrittenFrames = AtomicLong(0L)
        val ringConsumedFrames = AtomicLong(0L)
        val ringOccupancyFrames = AtomicInteger(0)
        val mixerRequestedFrames = AtomicLong(0L)
        val mixerRenderedFrames = AtomicLong(0L)
        val lastPresentationTimeUs = AtomicLong(Long.MIN_VALUE)
        val lastPlaybackPositionUs = AtomicLong(Long.MIN_VALUE)
        val producerState = AtomicInteger(ProducerState.UNCONFIGURED.code)
        val consumerState = AtomicInteger(ConsumerState.IDLE.code)
        val flushEvents = AtomicLong(0L)
        val resetEvents = AtomicLong(0L)
        val releaseEvents = AtomicLong(0L)
        val playEvents = AtomicLong(0L)
        val pauseEvents = AtomicLong(0L)
        val eosEvents = AtomicLong(0L)
        val lastSinkAcceptMonoNs = AtomicLong(0L)
        val lastMixerPullMonoNs = AtomicLong(0L)

        fun nextGeneration(): Long = generationId.incrementAndGet()

        fun resetCountersOnly() {
            decoderInputBuffers.set(0L)
            decoderOutputBuffers.set(0L)
            decoderSkippedBuffers.set(0L)
            decoderDroppedBuffers.set(0L)
            sinkReceivedFrames.set(0L)
            sinkAcceptedFrames.set(0L)
            sinkBackpressureEvents.set(0L)
            sinkLastBackpressureReason.set(0)
            ringWrittenFrames.set(0L)
            ringConsumedFrames.set(0L)
            ringOccupancyFrames.set(0)
            mixerRequestedFrames.set(0L)
            mixerRenderedFrames.set(0L)
            lastPresentationTimeUs.set(Long.MIN_VALUE)
            lastPlaybackPositionUs.set(Long.MIN_VALUE)
            producerState.set(ProducerState.UNCONFIGURED.code)
            consumerState.set(ConsumerState.IDLE.code)
            flushEvents.set(0L)
            resetEvents.set(0L)
            releaseEvents.set(0L)
            playEvents.set(0L)
            pauseEvents.set(0L)
            eosEvents.set(0L)
            lastSinkAcceptMonoNs.set(0L)
            lastMixerPullMonoNs.set(0L)
        }
    }

    data class StarvationSummary(
        val missingPcmFrames: Long,
        val silenceDurationMs: Double,
        val longestStarvationMs: Double,
        val longestStarvationFrames: Long,
        val independentStarvationIncidents: Int,
        val maxRecoveryLatencyMs: Double,
        val lastRecoveryLatencyMs: Double,
        val audioDiscontinuityEvents: Int,
        val audioTrackWrittenFrames: Long
    )

    data class TraceEvent(
        val seq: Long,
        val relMs: Double,
        val slot: Int,
        val genId: Long,
        val kind: String,
        val arg0: Long,
        val arg1: Long,
        val arg2: Long
    )

    val startMonoNs: Long = System.nanoTime()
    val deck0 = DeckCounters(0)
    val deck1 = DeckCounters(1)
    private val decks = arrayOf(deck0, deck1)

    val audioTrackWrittenFrames = AtomicLong(0L)
    val missingPcmFrames = AtomicLong(0L)
    val silenceFramesTotal = AtomicLong(0L)
    val longestStarvationFrames = AtomicLong(0L)
    val independentStarvationIncidents = AtomicInteger(0)
    val maxRecoveryLatencyNs = AtomicLong(0L)
    val lastRecoveryLatencyNs = AtomicLong(0L)
    val audioDiscontinuityEvents = AtomicInteger(0)

    // Render-thread local starvation state (accessed exclusively by render thread).
    private var inStarvation = false
    private var starvationStartNs = 0L
    private var currentStarvationFrames = 0L
    private var lastOutSampleL = 0f
    private var lastOutSampleR = 0f
    private var wasOutputSilent = true

    // Fixed-capacity lock-free event ring (power-of-two).
    private val ringCap = 4096
    private val ringMask = ringCap - 1
    private val writeSeq = AtomicLong(0L)
    private val readSeq = AtomicLong(0L)
    private val evMonoNs = LongArray(ringCap)
    private val evSlot = IntArray(ringCap)
    private val evGen = LongArray(ringCap)
    private val evCode = IntArray(ringCap)
    private val evArg0 = LongArray(ringCap)
    private val evArg1 = LongArray(ringCap)
    private val evArg2 = LongArray(ringCap)

    fun deck(slot: Int): DeckCounters = decks[slot.coerceIn(0, 1)]

    fun resetAll() {
        deck0.resetCountersOnly()
        deck1.resetCountersOnly()
        audioTrackWrittenFrames.set(0L)
        missingPcmFrames.set(0L)
        silenceFramesTotal.set(0L)
        longestStarvationFrames.set(0L)
        independentStarvationIncidents.set(0)
        maxRecoveryLatencyNs.set(0L)
        lastRecoveryLatencyNs.set(0L)
        audioDiscontinuityEvents.set(0)
        inStarvation = false
        starvationStartNs = 0L
        currentStarvationFrames = 0L
        lastOutSampleL = 0f
        lastOutSampleR = 0f
        wasOutputSilent = true
        readSeq.set(writeSeq.get())
    }

    /** Zero-allocation event recorder safe for realtime audio threads. */
    fun record(
        slot: Int,
        genId: Long,
        kind: EventKind,
        arg0: Long = 0L,
        arg1: Long = 0L,
        arg2: Long = 0L
    ) {
        val seq = writeSeq.getAndIncrement()
        val idx = (seq and ringMask.toLong()).toInt()
        evMonoNs[idx] = System.nanoTime()
        evSlot[idx] = slot
        evGen[idx] = genId
        evCode[idx] = kind.code
        evArg0[idx] = arg0
        evArg1[idx] = arg1
        evArg2[idx] = arg2
    }

    /** Called exclusively by the single render thread on each block pull for the active deck. */
    fun recordRenderPullOutcome(
        slot: Int,
        genId: Long,
        requestedFrames: Int,
        gotFrames: Int,
        isEos: Boolean,
        ringAvail: Int,
        sampleRate: Int
    ) {
        val d = deck(slot)
        d.lastMixerPullMonoNs.set(System.nanoTime())
        d.mixerRequestedFrames.addAndGet(requestedFrames.toLong())
        d.mixerRenderedFrames.addAndGet(gotFrames.toLong())
        d.ringOccupancyFrames.set(ringAvail)
        if (gotFrames < requestedFrames && !isEos) {
            val missing = (requestedFrames - gotFrames).toLong()
            missingPcmFrames.addAndGet(missing)
            silenceFramesTotal.addAndGet(missing)
            currentStarvationFrames += missing
            var prevMaxF = longestStarvationFrames.get()
            while (currentStarvationFrames > prevMaxF &&
                !longestStarvationFrames.compareAndSet(prevMaxF, currentStarvationFrames)
            ) {
                prevMaxF = longestStarvationFrames.get()
            }
            if (!inStarvation) {
                inStarvation = true
                starvationStartNs = System.nanoTime()
                independentStarvationIncidents.incrementAndGet()
                d.consumerState.set(ConsumerState.STARVING.code)
                record(slot, genId, EventKind.STARVATION_START, missing, ringAvail.toLong(), d.sinkAcceptedFrames.get())
            }
        } else if (inStarvation && gotFrames > 0) {
            val recNs = (System.nanoTime() - starvationStartNs).coerceAtLeast(0L)
            lastRecoveryLatencyNs.set(recNs)
            var prevMaxNs = maxRecoveryLatencyNs.get()
            while (recNs > prevMaxNs && !maxRecoveryLatencyNs.compareAndSet(prevMaxNs, recNs)) {
                prevMaxNs = maxRecoveryLatencyNs.get()
            }
            val starvedFrames = currentStarvationFrames
            inStarvation = false
            currentStarvationFrames = 0L
            record(slot, genId, EventKind.STARVATION_RECOVERED, starvedFrames, recNs / 1_000_000L, gotFrames.toLong())
        } else if (isEos && gotFrames == 0) {
            d.consumerState.set(ConsumerState.EOS_DRAINED.code)
        }
        val _sr = sampleRate
    }

    /** Called exclusively by render thread on output block to detect unexpected step discontinuities. */
    fun checkOutputDiscontinuity(slot: Int, genId: Long, outBlock: FloatArray, frames: Int, channels: Int) {
        if (frames <= 0 || channels < 2) return
        val firstL = outBlock[0]
        val firstR = outBlock[1]
        if (!wasOutputSilent) {
            val jump = maxOf(kotlin.math.abs(firstL - lastOutSampleL), kotlin.math.abs(firstR - lastOutSampleR))
            if (jump > 0.55f) {
                audioDiscontinuityEvents.incrementAndGet()
                record(slot, genId, EventKind.AUDIO_DISCONTINUITY, (jump * 1000f).toLong(), frames.toLong(), 0L)
            }
        }
        val lastIdx = (frames - 1) * channels
        lastOutSampleL = outBlock[lastIdx]
        lastOutSampleR = outBlock[lastIdx + 1]
        var nonZero = false
        var i = 0
        val limit = frames * channels
        while (i < limit) {
            if (kotlin.math.abs(outBlock[i]) > 1e-4f) {
                nonZero = true
                break
            }
            i += 16
        }
        wasOutputSilent = !nonZero
    }

    fun starvationSummary(sampleRate: Int): StarvationSummary {
        val sr = sampleRate.coerceAtLeast(8_000).toDouble()
        val silFrames = silenceFramesTotal.get()
        val longFrames = longestStarvationFrames.get()
        return StarvationSummary(
            missingPcmFrames = missingPcmFrames.get(),
            silenceDurationMs = silFrames * 1000.0 / sr,
            longestStarvationMs = longFrames * 1000.0 / sr,
            longestStarvationFrames = longFrames,
            independentStarvationIncidents = independentStarvationIncidents.get(),
            maxRecoveryLatencyMs = maxRecoveryLatencyNs.get() / 1_000_000.0,
            lastRecoveryLatencyMs = lastRecoveryLatencyNs.get() / 1_000_000.0,
            audioDiscontinuityEvents = audioDiscontinuityEvents.get(),
            audioTrackWrittenFrames = audioTrackWrittenFrames.get()
        )
    }

    /** Drains unread timeline events off the realtime thread. */
    fun drainEvents(maxEvents: Int = 256): List<TraceEvent> {
        val w = writeSeq.get()
        var r = readSeq.get().coerceAtLeast(w - ringCap)
        if (r >= w) return emptyList()
        val count = minOf(maxEvents.toLong(), w - r).toInt()
        val out = ArrayList<TraceEvent>(count)
        var i = 0
        while (i < count) {
            val idx = (r and ringMask.toLong()).toInt()
            val code = evCode[idx]
            val kindLabel = EventKind.fromCode(code)?.label ?: "unknown_$code"
            out.add(
                TraceEvent(
                    seq = r,
                    relMs = (evMonoNs[idx] - startMonoNs) / 1_000_000.0,
                    slot = evSlot[idx],
                    genId = evGen[idx],
                    kind = kindLabel,
                    arg0 = evArg0[idx],
                    arg1 = evArg1[idx],
                    arg2 = evArg2[idx]
                )
            )
            r++
            i++
        }
        readSeq.set(r)
        return out
    }

    fun snapshotJson(activeSlotIndex: Int, sampleRate: Int, activeRoleA: String, activeRoleB: String): String {
        val sum = starvationSummary(sampleRate)
        fun deckJson(d: DeckCounters, role: String): String {
            val pState = ProducerState.entries.getOrNull(d.producerState.get())?.label ?: "?"
            val cState = ConsumerState.entries.getOrNull(d.consumerState.get())?.label ?: "?"
            return "{\"slot\":${d.slotIndex},\"gen\":${d.generationId.get()},\"role\":\"$role\"," +
                "\"prod\":\"$pState\",\"cons\":\"$cState\"," +
                "\"decIn\":${d.decoderInputBuffers.get()},\"decOut\":${d.decoderOutputBuffers.get()}," +
                "\"decSkip\":${d.decoderSkippedBuffers.get()},\"decDrop\":${d.decoderDroppedBuffers.get()}," +
                "\"sinkRx\":${d.sinkReceivedFrames.get()},\"sinkAcc\":${d.sinkAcceptedFrames.get()}," +
                "\"bp\":${d.sinkBackpressureEvents.get()},\"bpReason\":${d.sinkLastBackpressureReason.get()}," +
                "\"ringW\":${d.ringWrittenFrames.get()},\"ringC\":${d.ringConsumedFrames.get()}," +
                "\"ringOcc\":${d.ringOccupancyFrames.get()},\"mixReq\":${d.mixerRequestedFrames.get()}," +
                "\"mixRen\":${d.mixerRenderedFrames.get()},\"ptsUs\":${d.lastPresentationTimeUs.get()}," +
                "\"posUs\":${d.lastPlaybackPositionUs.get()},\"fl\":${d.flushEvents.get()}," +
                "\"rs\":${d.resetEvents.get()},\"pl\":${d.playEvents.get()},\"pa\":${d.pauseEvents.get()}," +
                "\"eos\":${d.eosEvents.get()}}"
        }
        return "{\"activeSlot\":$activeSlotIndex,\"rate\":$sampleRate," +
            "\"trackWritten\":${sum.audioTrackWrittenFrames},\"missingFrames\":${sum.missingPcmFrames}," +
            "\"silenceMs\":${String.format(java.util.Locale.US, "%.1f", sum.silenceDurationMs)}," +
            "\"longestStarveMs\":${String.format(java.util.Locale.US, "%.1f", sum.longestStarvationMs)}," +
            "\"incidents\":${sum.independentStarvationIncidents}," +
            "\"maxRecMs\":${String.format(java.util.Locale.US, "%.1f", sum.maxRecoveryLatencyMs)}," +
            "\"disc\":${sum.audioDiscontinuityEvents}," +
            "\"decks\":[${deckJson(deck0, activeRoleA)},${deckJson(deck1, activeRoleB)}]}"
    }
}
