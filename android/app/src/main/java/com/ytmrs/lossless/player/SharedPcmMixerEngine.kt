package com.ytmrs.lossless.player

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTimestamp
import android.media.AudioTrack
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.util.Log
import com.ytmrs.lossless.BuildConfig
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * Single-clock Shared PCM Mixer running on a dedicated URGENT_AUDIO thread.
 * Owns a single AudioTrack and mixes two independent decoded PCM streams with
 * zero heap allocations in the realtime audio callback.
 */
internal class SharedPcmMixerEngine(
    private val onAudioSessionId: (Int) -> Unit = {},
    private val onMixCompleted: (MixPrepareToken) -> Unit = {},
    private val isAnalysisActive: () -> Boolean = { false }
) {
    enum class DeckRole { IDLE, ACTIVE, STANDBY_PREROLL, MIXING_INCOMING }

    data class StabilityTelemetry(
        val ringStarvationDeckA: Int = 0,
        val ringStarvationDeckB: Int = 0,
        val dspDeadlineMisses: Int = 0,
        val audioTrackUnderruns: Int = 0,
        val halWriteStallMsMax: Long = 0L,
        val maxDspCallbackUs: Long = 0L,
        val minRingOccupancyFrames: Int = 0,
        val gcOrSchedulerJitterEvents: Int = 0,
        val onnxConcurrentFrames: Int = 0,
        val totalBlocksRendered: Long = 0L
    )

    data class MixSchedule(
        val token: MixPrepareToken,
        val plan: AutoMixPlan,
        val startMasterFrame: Long,
        val durationFrames: Long,
        val protectHeadroom: Boolean,
        val bassSwap: Boolean,
        val filterSweep: Boolean,
        val vocalDuckDb: Float,
        val outgoingTrimGain: Float,
        val incomingTrimGain: Float,
        val echoOut: Boolean = false,
        val automation: PlaybackAutomation? = null,
        val protectVocals: Boolean = true
    )

    internal inner class DeckSlot(val index: Int) {
        val ring = PcmRingBuffer(262_144, CHANNELS) // ~5.46s @ 48 kHz
        @Volatile var role: DeckRole = DeckRole.IDLE
        @Volatile var inRate: Int = 48_000
        @Volatile var inChannels: Int = 2
        @Volatile var targetCueUs: Long = 0L
        @Volatile var basePtsUs: Long = Long.MIN_VALUE
        @Volatile var prerollTargetFrames: Int = 72_000
        @Volatile var trimLeadingInFrames: Long = 0L
        val framesConsumedIn = AtomicLong(0L)
        @Volatile var outputDrained = false
        val framesRenderedOut = AtomicLong(0L)

        // Pipeline stages owned/reconfigured under deckLock before consumption.
        @Volatile var resampler: PolyphaseResampler? = null
        @Volatile var stretcher: WsolaTimeStretcher? = null
        @Volatile var eq: DynamicMixEq = DynamicMixEq(48_000, CHANNELS)
        @Volatile var echoOut: EchoOutEffect = EchoOutEffect(48_000, CHANNELS)
        private var configuredOutRate = 48_000

        fun configureInput(rate: Int, channels: Int, outRate: Int, cueUs: Long) {
            inRate = rate.coerceIn(8_000, 192_000)
            inChannels = channels.coerceIn(1, 2)
            targetCueUs = cueUs.coerceAtLeast(0L)
            basePtsUs = Long.MIN_VALUE
            trimLeadingInFrames = 0L
            framesConsumedIn.set(0L)
            outputDrained = false
            framesRenderedOut.set(0L)
            prerollTargetFrames = (inRate * 3 / 2).coerceIn(16_384, 192_000)
            ring.reset()
            reconfigureStages(outRate)
        }

        fun reconfigureStages(outRate: Int) {
            configuredOutRate = outRate
            resampler = if (inRate != outRate) PolyphaseResampler(inRate, outRate, CHANNELS) else null
            stretcher = WsolaTimeStretcher(outRate, CHANNELS)
            eq = DynamicMixEq(outRate, CHANNELS)
            echoOut = EchoOutEffect(outRate, CHANNELS)
        }

        fun resetForFlush(newCueUs: Long = 0L) {
            targetCueUs = newCueUs.coerceAtLeast(0L)
            basePtsUs = Long.MIN_VALUE
            trimLeadingInFrames = 0L
            framesConsumedIn.set(0L)
            outputDrained = false
            framesRenderedOut.set(0L)
            ring.reset()
            resampler?.reset()
            stretcher?.reset()
            eq.reset()
            echoOut.reset()
        }

        fun currentPositionUs(): Long {
            val base = basePtsUs
            if (base == Long.MIN_VALUE) return targetCueUs
            val consumedUs = framesConsumedIn.get() * 1_000_000L / inRate.coerceAtLeast(1)
            return (base + consumedUs).coerceAtLeast(0L)
        }
    }

    private val mainHandler by lazy { Handler(Looper.getMainLooper()) }
    private val slotA = DeckSlot(0)
    private val slotB = DeckSlot(1)
    private val slots = arrayOf(slotA, slotB)

    @Volatile private var activeSlotIndex = 0
    @Volatile private var activeSchedule: MixSchedule? = null
    @Volatile private var protectHeadroomFlag = true
    @Volatile private var outputSampleRate = 48_000
    @Volatile private var playbackSpeed = 1.0f

    private val playingFlag = AtomicBoolean(false)
    private val runningFlag = AtomicBoolean(false)
    private val underruns = AtomicInteger(0)
    private val ringStarvationDeckA = AtomicInteger(0)
    private val ringStarvationDeckB = AtomicInteger(0)
    private val dspDeadlineMisses = AtomicInteger(0)
    private val halAudioTrackUnderruns = AtomicInteger(0)
    private val gcOrSchedulerJitterEvents = AtomicInteger(0)
    private val onnxConcurrentFrames = AtomicInteger(0)
    private val totalBlocksRendered = AtomicLong(0L)
    private val halWriteStallMsMax = AtomicLong(0L)
    private val maxDspCallbackUs = AtomicLong(0L)
    private val minRingOccupancyFrames = AtomicInteger(Int.MAX_VALUE)
    private var lastTrackUnderrunCount = 0
    private val masterFrameClock = AtomicLong(0L)
    private val outputTimestamp = ThreadLocal.withInitial { AudioTimestamp() }
    @Volatile private var postMixRecoveryStartFrame = 0L
    @Volatile private var postMixRecoveryFrames = 0L
    @Volatile private var postMixStartRatio = 1.0f

    @Volatile private var audioTrack: AudioTrack? = null
    @Volatile private var audioTrackFloat = true
    @Volatile private var audioSessionId = 0
    private var limiter = TruePeakLimiter(48_000, CHANNELS)
    private var renderThread: Thread? = null
    private val controlLock = Any()

    // Pre-allocated render-thread buffers (ZERO allocations inside render loop).
    private val blockA = FloatArray(BLOCK_FRAMES * CHANNELS)
    private val blockB = FloatArray(BLOCK_FRAMES * CHANNELS)
    private val stageScratch = FloatArray(BLOCK_FRAMES * 8 * CHANNELS)
    private val outBlock = FloatArray(BLOCK_FRAMES * CHANNELS)
    private val outShortBlock = ShortArray(BLOCK_FRAMES * CHANNELS)
    private val silenceScratch = FloatArray(BLOCK_FRAMES * CHANNELS)
    private var automationStageIndex = 0
    private var renderedAutomation: PlaybackAutomation? = null
    private var microRampGain = 1.0f
    private var lastWasPlaying = false

    fun slot(index: Int): DeckSlot = slots[index]
    fun activeSlot(): DeckSlot = slots[activeSlotIndex]
    fun standbySlot(): DeckSlot = slots[1 - activeSlotIndex]
    fun outputRate(): Int = outputSampleRate
    fun playbackSpeedFactor(): Float = playbackSpeed
    fun masterFrame(): Long = masterFrameClock.get()
    fun underrunCount(): Int = underruns.get()
    fun stabilityTelemetry(): StabilityTelemetry {
        val minRing = minRingOccupancyFrames.get().let { if (it == Int.MAX_VALUE) 0 else it }
        return StabilityTelemetry(
            ringStarvationDeckA = ringStarvationDeckA.get(),
            ringStarvationDeckB = ringStarvationDeckB.get(),
            dspDeadlineMisses = dspDeadlineMisses.get(),
            audioTrackUnderruns = halAudioTrackUnderruns.get(),
            halWriteStallMsMax = halWriteStallMsMax.get(),
            maxDspCallbackUs = maxDspCallbackUs.get(),
            minRingOccupancyFrames = minRing,
            gcOrSchedulerJitterEvents = gcOrSchedulerJitterEvents.get(),
            onnxConcurrentFrames = onnxConcurrentFrames.get(),
            totalBlocksRendered = totalBlocksRendered.get()
        )
    }
    fun resetTelemetry() {
        underruns.set(0)
        ringStarvationDeckA.set(0)
        ringStarvationDeckB.set(0)
        dspDeadlineMisses.set(0)
        halAudioTrackUnderruns.set(0)
        gcOrSchedulerJitterEvents.set(0)
        onnxConcurrentFrames.set(0)
        totalBlocksRendered.set(0L)
        halWriteStallMsMax.set(0L)
        maxDspCallbackUs.set(0L)
        minRingOccupancyFrames.set(Int.MAX_VALUE)
        lastTrackUnderrunCount = 0
    }
    fun sessionId(): Int = audioSessionId
    fun isMixing(): Boolean = activeSchedule != null

    fun shouldDeferBackgroundAudioWork(): Boolean {
        if (!playingFlag.get()) return false
        if (activeSchedule != null) return true

        val currentSlot = activeSlotIndex
        val active = slots[currentSlot]
        val incoming = slots[1 - currentSlot]
        val preparing = incoming.role == DeckRole.STANDBY_PREROLL && !incoming.ring.isEos() &&
            incoming.ring.availableToRead() < incoming.prerollTargetFrames
        if (preparing) return true
        if (active.ring.isEos()) return false

        // Express the reserve in output time so the same threshold applies at every user speed.
        val reserveFrames = (active.inRate * 0.75f * playbackSpeed).roundToInt()
            .coerceAtMost(active.ring.capacityFrames / 2)
        return active.ring.availableToRead() < reserveFrames
    }

    fun configureOutputRate(preferredRate: Int, protectHeadroom: Boolean) {
        synchronized(controlLock) {
            protectHeadroomFlag = protectHeadroom
            val targetRate = chooseSupportedRate(preferredRate)
            if (audioTrack == null || targetRate != outputSampleRate) {
                releaseAudioTrackLocked()
                outputSampleRate = targetRate
                limiter = TruePeakLimiter(targetRate, CHANNELS)
                slotA.reconfigureStages(targetRate)
                slotB.reconfigureStages(targetRate)
                createAudioTrackLocked(targetRate)
            }
            ensureRenderThreadLocked()
        }
    }

    fun setPlaying(play: Boolean) {
        synchronized(controlLock) {
            playingFlag.set(play)
            val track = audioTrack
            if (track != null) {
                runCatching {
                    if (play && track.playState != AudioTrack.PLAYSTATE_PLAYING) track.play()
                    else if (!play && track.playState == AudioTrack.PLAYSTATE_PLAYING) track.pause()
                }
            }
            ensureRenderThreadLocked()
        }
    }

    fun setPlaybackSpeed(speed: Float) {
        playbackSpeed = speed.coerceIn(0.75f, 2.0f)
    }

    fun setProtectHeadroom(protect: Boolean) {
        protectHeadroomFlag = protect
    }

    fun activateSlot(index: Int, preserveRecovery: Boolean = false) {
        synchronized(controlLock) {
            activeSchedule = null
            if (!(preserveRecovery && activeSlotIndex == index && slots[index].role == DeckRole.ACTIVE)) {
                postMixRecoveryFrames = 0L
            }
            activeSlotIndex = index
            slots[index].role = DeckRole.ACTIVE
            slots[1 - index].role = DeckRole.IDLE
        }
    }

    @androidx.annotation.VisibleForTesting
    internal fun seedPostMixRecoveryForTest(slotIndex: Int, recoveryFrames: Long) {
        synchronized(controlLock) {
            activeSlotIndex = slotIndex
            slots[slotIndex].role = DeckRole.ACTIVE
            slots[1 - slotIndex].role = DeckRole.IDLE
            postMixRecoveryFrames = recoveryFrames
        }
    }

    @androidx.annotation.VisibleForTesting
    internal fun remainingPostMixRecoveryFrames(): Long = postMixRecoveryFrames

    fun scheduleMix(
        token: MixPrepareToken,
        plan: AutoMixPlan,
        leadFrames: Long,
        protectHeadroom: Boolean,
        bassSwap: Boolean,
        filterSweep: Boolean,
        vocalDuckDb: Float,
        outgoingTrimGain: Float,
        incomingTrimGain: Float,
        echoOut: Boolean = false,
        timeline: TransitionTimeline? = null,
        protectVocals: Boolean = true
    ): Boolean {
        synchronized(controlLock) {
            val active = activeSlot()
            val standby = standbySlot()
            if (standby.role != DeckRole.STANDBY_PREROLL && standby.role != DeckRole.MIXING_INCOMING) {
                return false
            }
            val durationFrames = (plan.blendMs * outputSampleRate.toDouble() / (1000.0 * playbackSpeed)).toLong().coerceAtLeast(2L)
            val playbackAutomation = timeline?.takeIf {
                it.eligible && it.sampledCurve.isNotEmpty() &&
                    it.durationMs == plan.blendMs && it.entrySkipMs == plan.entrySkipMs &&
                    it.stages.none { stage -> stage.loopBarsA > 0 }
            }?.let { PlaybackAutomation(it, durationFrames, outputSampleRate, CHANNELS) }
            val computedLeadFrames = leadFrames.coerceAtLeast(0L)
            val startFrame = masterFrameClock.get() + computedLeadFrames
            standby.eq.reset()
            active.eq.reset()
            active.echoOut.reset()
            if (echoOut || playbackAutomation?.timeline?.stages?.any { it.echoActive } == true) active.echoOut.configure(plan.effectiveBBpm)
            standby.stretcher?.reset()
            standby.stretcher?.setTempoRatio(plan.initialTempoRatio)
            activeSchedule = MixSchedule(
                token = token,
                plan = plan,
                startMasterFrame = startFrame,
                durationFrames = durationFrames,
                protectHeadroom = protectHeadroom,
                bassSwap = bassSwap,
                filterSweep = filterSweep,
                vocalDuckDb = vocalDuckDb,
                outgoingTrimGain = outgoingTrimGain,
                incomingTrimGain = incomingTrimGain,
                echoOut = echoOut,
                automation = playbackAutomation,
                protectVocals = protectVocals
            )
            standby.role = DeckRole.MIXING_INCOMING
            if (BuildConfig.DEBUG) {
                Log.d("MixAudio", "event=shared_mixer_scheduled leadFrames=$computedLeadFrames startMasterFrame=$startFrame durationFrames=$durationFrames timeline=${playbackAutomation?.timeline?.strategy?.name ?: "NONE"} stages=${playbackAutomation?.timeline?.stages?.size ?: 0}")
            }
            return true
        }
    }

    fun currentMixProgress(): Float {
        val sched = activeSchedule ?: return 0f
        val cur = masterFrameClock.get()
        if (cur <= sched.startMasterFrame) return 0f
        return ((cur - sched.startMasterFrame).toFloat() / (sched.durationFrames - 1).coerceAtLeast(1)).coerceIn(0f, 1f)
    }

    fun cancelMix() {
        synchronized(controlLock) {
            activeSchedule = null
            postMixRecoveryFrames = 0L
            val standby = standbySlot()
            standby.role = DeckRole.IDLE
            standby.resetForFlush(0L)
            activeSlot().eq.reset()
        }
    }

    fun shutdown() {
        runningFlag.set(false)
        playingFlag.set(false)
        renderThread?.interrupt()
        runCatching { renderThread?.join(500L) }
        renderThread = null
        synchronized(controlLock) {
            releaseAudioTrackLocked()
        }
    }

    fun getOutputLatencyUs(): Long {
        val track = audioTrack ?: return 0L
        val ts = checkNotNull(outputTimestamp.get())
        return if (track.getTimestamp(ts)) {
            val latencyFrames = (masterFrameClock.get() - ts.framePosition).coerceIn(0L, outputSampleRate.toLong())
            latencyFrames * 1_000_000L / outputSampleRate
        } else {
            (BLOCK_FRAMES * 4L) * 1_000_000L / outputSampleRate
        }
    }

    private fun chooseSupportedRate(preferred: Int): Int {
        val candidates = intArrayOf(preferred, 48_000, 44_100)
        for (rate in candidates) {
            if (rate !in 8_000..192_000) continue
            val minBytes = AudioTrack.getMinBufferSize(
                rate,
                AudioFormat.CHANNEL_OUT_STEREO,
                AudioFormat.ENCODING_PCM_FLOAT
            )
            if (minBytes > 0) return rate
        }
        return 48_000
    }

    private fun createAudioTrackLocked(rate: Int) {
        val minFloat = AudioTrack.getMinBufferSize(
            rate, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_FLOAT
        )
        val useFloat = minFloat > 0
        val encoding = if (useFloat) AudioFormat.ENCODING_PCM_FLOAT else AudioFormat.ENCODING_PCM_16BIT
        val minBytes = if (useFloat) minFloat else AudioTrack.getMinBufferSize(
            rate, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_16BIT
        ).coerceAtLeast(BLOCK_FRAMES * CHANNELS * 2)
        val bufBytes = maxOf(minBytes * 2, BLOCK_FRAMES * CHANNELS * (if (useFloat) 4 else 2) * 16)
        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
            .build()
        val format = AudioFormat.Builder()
            .setSampleRate(rate)
            .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
            .setEncoding(encoding)
            .build()
        val track = AudioTrack.Builder()
            .setAudioAttributes(attrs)
            .setAudioFormat(format)
            .setBufferSizeInBytes(bufBytes)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()
        audioTrack = track
        audioTrackFloat = useFloat
        audioSessionId = track.audioSessionId
        if (playingFlag.get()) {
            runCatching { track.play() }
        }
        onAudioSessionId(audioSessionId)
    }

    private fun releaseAudioTrackLocked() {
        audioTrack?.let { track ->
            runCatching {
                if (track.playState == AudioTrack.PLAYSTATE_PLAYING) track.pause()
                track.flush()
                track.release()
            }
        }
        audioTrack = null
        audioSessionId = 0
    }

    private fun ensureRenderThreadLocked() {
        if (renderThread?.isAlive == true) return
        runningFlag.set(true)
        renderThread = Thread({
            Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
            renderLoop()
        }, "SharedPcmMixer").apply { start() }
    }

    private fun renderLoop() {
        val rampStep = 1.0f / (outputSampleRate * 0.005f).coerceAtLeast(16f)
        while (runningFlag.get()) {
            val track = audioTrack
            if (track == null || !playingFlag.get()) {
                if (lastWasPlaying) {
                    lastWasPlaying = false
                    microRampGain = 0f
                }
                try {
                    Thread.sleep(8L)
                } catch (_: InterruptedException) {
                    if (!runningFlag.get()) break
                }
                continue
            }
            if (!lastWasPlaying) {
                lastWasPlaying = true
                microRampGain = 0f
            }

            val frames = BLOCK_FRAMES
            val budgetUs = frames * 1_000_000L / outputSampleRate.coerceAtLeast(8_000)
            val dspStartNs = System.nanoTime()
            val produced = renderBlock(frames, rampStep)
            if (produced <= 0) {
                try {
                    Thread.sleep(4L)
                } catch (_: InterruptedException) {
                    if (!runningFlag.get()) break
                }
                continue
            }
            val dspElapsedUs = (System.nanoTime() - dspStartNs) / 1_000L
            totalBlocksRendered.incrementAndGet()
            var prevMax = maxDspCallbackUs.get()
            while (dspElapsedUs > prevMax && !maxDspCallbackUs.compareAndSet(prevMax, dspElapsedUs)) {
                prevMax = maxDspCallbackUs.get()
            }
            if (dspElapsedUs > budgetUs) {
                dspDeadlineMisses.incrementAndGet()
            }
            if (isAnalysisActive()) {
                onnxConcurrentFrames.incrementAndGet()
            }

            val writeStartNs = System.nanoTime()
            val written = if (audioTrackFloat) {
                track.write(outBlock, 0, produced * CHANNELS, AudioTrack.WRITE_BLOCKING)
            } else {
                val sampleCount = produced * CHANNELS
                var i = 0
                while (i < sampleCount) {
                    outShortBlock[i] = (outBlock[i] * 32767f).roundToInt().coerceIn(-32768, 32767).toShort()
                    i++
                }
                track.write(outShortBlock, 0, sampleCount, AudioTrack.WRITE_BLOCKING)
            }
            val writeMs = (System.nanoTime() - writeStartNs) / 1_000_000L
            var prevStall = halWriteStallMsMax.get()
            while (writeMs > prevStall && !halWriteStallMsMax.compareAndSet(prevStall, writeMs)) {
                prevStall = halWriteStallMsMax.get()
            }
            if (writeMs > ((budgetUs / 1000L) * 4L).coerceAtLeast(45L)) {
                gcOrSchedulerJitterEvents.incrementAndGet()
            }
            if (android.os.Build.VERSION.SDK_INT >= 24) {
                val curUnderruns = track.underrunCount
                if (curUnderruns > lastTrackUnderrunCount) {
                    halAudioTrackUnderruns.addAndGet(curUnderruns - lastTrackUnderrunCount)
                    lastTrackUnderrunCount = curUnderruns
                }
            }
            if (written < 0) {
                try {
                    Thread.sleep(10L)
                } catch (_: InterruptedException) {
                    if (!runningFlag.get()) break
                }
            }
        }
    }

    /** Zero-allocation realtime block synthesis. */
    private fun renderBlock(frames: Int, rampStep: Float): Int {
        val active = slots[activeSlotIndex]
        val incoming = slots[1 - activeSlotIndex]
        val sched = activeSchedule
        val baseFrame = masterFrameClock.get()

        // Startup pre-buffer guard: wait (~150 ms) for initial decoder burst before counting underruns.
        val startupMinFrames = maxOf(frames * 12, active.inRate * 3 / 20).coerceAtMost(active.ring.capacityFrames / 2)
        if (sched == null && active.framesConsumedIn.get() == 0L &&
            active.ring.availableToRead() < startupMinFrames && !active.ring.isEos()
        ) {
            return 0
        }
        val availA = active.ring.availableToRead()
        if (!active.ring.isEos()) {
            var prevMin = minRingOccupancyFrames.get()
            while (availA < prevMin && !minRingOccupancyFrames.compareAndSet(prevMin, availA)) {
                prevMin = minRingOccupancyFrames.get()
            }
        }

        val activeSpeed = if (sched == null && postMixRecoveryFrames > 0L) {
            val u = ((baseFrame - postMixRecoveryStartFrame).toDouble() / postMixRecoveryFrames).coerceIn(0.0, 1.0)
            val smooth = u * u * (3.0 - 2.0 * u)
            val r = (postMixStartRatio + (1.0f - postMixStartRatio) * smooth.toFloat())
            if (u >= 1.0) postMixRecoveryFrames = 0L
            r * playbackSpeed
        } else {
            playbackSpeed
        }

        // Pull from active deck.
        val gotA = pullDeckFrames(active, blockA, frames, speedRatio = activeSpeed)
        if (gotA == 0 && active.ring.isEos() && sched == null) {
            active.outputDrained = true
            return 0
        }
        if (gotA < frames && !active.ring.isEos()) {
            underruns.incrementAndGet()
            ringStarvationDeckA.incrementAndGet()
            // Zero-fill tail smoothly; microRampGain protects against discontinuities.
            blockA.fill(0f, gotA * CHANNELS, frames * CHANNELS)
            if (BuildConfig.DEBUG) {
                Log.d("MixAudio", "event=shared_mixer_underrun deck=${active.index} got=$gotA need=$frames onnx=${isAnalysisActive()}")
            }
        } else if (gotA < frames) {
            blockA.fill(0f, gotA * CHANNELS, frames * CHANNELS)
        }

        val mixActive = sched != null && (baseFrame + frames > sched.startMasterFrame)
        if (mixActive) {
            val preOffset = (sched.startMasterFrame - baseFrame).toInt().coerceAtLeast(0)
            val needB = frames - preOffset
            val midProgress = ((baseFrame + frames / 2 - sched.startMasterFrame).toFloat() /
                (sched.durationFrames - 1).coerceAtLeast(1)).coerceIn(0f, 1f)
            val automation = sched.automation
            val relativeMiddle = baseFrame + (preOffset + frames) / 2 - sched.startMasterFrame
            val bRatio = when {
                automation != null && sched.plan.matched ->
                    automation.tempoAt(relativeMiddle).coerceIn(0.92f, 1.08f) * playbackSpeed
                sched.plan.matched -> sched.plan.initialTempoRatio.coerceIn(0.96f, 1.04f) * playbackSpeed
                else -> playbackSpeed
            }
            if (preOffset > 0) {
                blockB.fill(0f, 0, preOffset * CHANNELS)
            }
            if (needB > 0) {
                val gotB = pullDeckFramesInto(incoming, blockB, preOffset, needB, speedRatio = bRatio)
                if (gotB < needB) {
                    if (!incoming.ring.isEos()) ringStarvationDeckB.incrementAndGet()
                    blockB.fill(0f, (preOffset + gotB) * CHANNELS, frames * CHANNELS)
                }
            }

            if (automation == null) {
                active.eq.update(midProgress, true, sched.bassSwap, sched.filterSweep,
                    sched.vocalDuckDb, sched.outgoingTrimGain)
                incoming.eq.update(midProgress, false, sched.bassSwap, sched.filterSweep,
                    0f, sched.incomingTrimGain)
                active.echoOut.update(midProgress, sched.echoOut)
            } else if (renderedAutomation !== automation) {
                renderedAutomation = automation
                automationStageIndex = 0
            }

            val level = AutoMixPlanner.playbackLevel(sched.protectHeadroom)
            val isCrossfade = sched.plan.kind == MixPlanKind.CROSSFADE
            var f = 0
            while (f < frames) {
                val mf = baseFrame + f
                val idx = f * CHANNELS
                if (automation != null && mf >= sched.startMasterFrame &&
                    mf - sched.startMasterFrame < sched.durationFrames
                ) {
                    val relative = mf - sched.startMasterFrame
                    if (relative % 64L == 0L) {
                        automation.updateDsp(relative, active.eq, incoming.eq, active.echoOut,
                            sched.outgoingTrimGain, sched.incomingTrimGain, sched.protectVocals)
                    }
                    if (BuildConfig.DEBUG && automationStageIndex < automation.timeline.stages.size &&
                        relative >= automation.stageFrame(automationStageIndex)
                    ) {
                        // Only primitive state is advanced on the render thread.
                        automationStageIndex++
                    }
                    if (microRampGain < 1f) microRampGain = (microRampGain + rampStep).coerceAtMost(1f)
                    automation.mixFrame(relative, idx, CHANNELS, blockA, blockB, outBlock,
                        active.eq, incoming.eq, active.echoOut, limiter, level, sched.protectHeadroom, microRampGain)
                    f++
                    continue
                }
                val gA: Float
                val gB: Float
                if (mf < sched.startMasterFrame) {
                    gA = level
                    gB = 0f
                } else {
                    val progress = ((mf - sched.startMasterFrame).toDouble() /
                        (sched.durationFrames - 1).coerceAtLeast(1)).coerceIn(0.0, 1.0)
                    val angle = progress * (PI / 2.0)
                    val headroom = if (isCrossfade) 1.0 else (1.0 - 0.14 * sin(progress * PI))
                    val rawA = if (progress >= 1.0) 0f else (cos(angle) * headroom).toFloat()
                    val rawB = (sin(angle) * headroom).toFloat()
                    val trim = if (sched.protectHeadroom) level / maxOf(1f, rawA + rawB) else 1f
                    gA = rawA * trim
                    gB = rawB * trim
                }

                if (microRampGain < 1f) microRampGain = (microRampGain + rampStep).coerceAtMost(1f)
                var ch = 0
                while (ch < CHANNELS) {
                    val eqOutA = if (automation == null) active.eq.processSample(ch, blockA[idx + ch]) else blockA[idx + ch]
                    val sA = if (automation == null && sched.echoOut) active.echoOut.processSample(ch, eqOutA, gA) else eqOutA * gA
                    val sB = (if (automation == null) incoming.eq.processSample(ch, blockB[idx + ch]) else blockB[idx + ch]) * gB
                    val summed = (sA + sB) * microRampGain
                    outBlock[idx + ch] = limiter.processSample(summed, ch)
                    ch++
                }
                f++
            }

            masterFrameClock.set(baseFrame + frames)
            val endFrame = sched.startMasterFrame + sched.durationFrames
            val aEndedEarly = active.ring.isEos() && active.ring.availableToRead() == 0
            if (baseFrame + frames >= endFrame || (automation == null && aEndedEarly)) {
                promoteIncomingLocked(sched)
            }
        } else {
            // Single-deck path with headroom reserve + master true-peak limiter.
            val level = AutoMixPlanner.playbackLevel(protectHeadroomFlag)
            var f = 0
            while (f < frames) {
                val idx = f * CHANNELS
                if (microRampGain < 1f) microRampGain = (microRampGain + rampStep).coerceAtMost(1f)
                val g = level * microRampGain
                var ch = 0
                while (ch < CHANNELS) {
                    outBlock[idx + ch] = limiter.processSample(blockA[idx + ch] * g, ch)
                    ch++
                }
                f++
            }
            masterFrameClock.set(baseFrame + frames)
        }
        return frames
    }

    private fun promoteIncomingLocked(sched: MixSchedule) {
        synchronized(controlLock) {
            if (activeSchedule !== sched) return
            val oldIndex = activeSlotIndex
            val newIndex = 1 - oldIndex
            activeSlotIndex = newIndex
            slots[newIndex].role = DeckRole.ACTIVE
            slots[newIndex].eq.reset()
            slots[oldIndex].role = DeckRole.IDLE
            slots[oldIndex].resetForFlush(0L)
            activeSchedule = null
            val lastTempo = sched.automation?.finalTempoRatio ?: sched.plan.initialTempoRatio
            if (sched.plan.matched && abs(lastTempo - 1.0f) >= 0.002f) {
                postMixStartRatio = if (sched.automation == null) lastTempo.coerceIn(0.96f, 1.04f) else lastTempo.coerceIn(0.92f, 1.08f)
                postMixRecoveryStartFrame = masterFrameClock.get()
                postMixRecoveryFrames = (outputSampleRate * 4L).coerceAtLeast(1L)
            } else {
                postMixRecoveryFrames = 0L
            }
            if (BuildConfig.DEBUG) {
                Log.d("MixAudio", "event=shared_mixer_handoff renderedStages=${if (sched.automation == null) 0 else automationStageIndex} newDeck=$newIndex masterFrame=${masterFrameClock.get()}")
            }
            mainHandler.post { onMixCompleted(sched.token) }
        }
    }

    private fun pullDeckFrames(slot: DeckSlot, dst: FloatArray, frames: Int, speedRatio: Float): Int =
        pullDeckFramesInto(slot, dst, 0, frames, speedRatio)

    private fun pullDeckFramesInto(
        slot: DeckSlot,
        dst: FloatArray,
        dstFrameOffset: Int,
        frames: Int,
        speedRatio: Float
    ): Int {
        val resampler = slot.resampler
        val stretcher = slot.stretcher
        val needsStretch = stretcher != null &&
            (abs(speedRatio - 1.0f) >= 0.002f || stretcher.availableOutputFrames() > 0)
        if (resampler == null && !needsStretch) {
            val read = slot.ring.read(dst, dstFrameOffset, frames)
            slot.framesConsumedIn.addAndGet(read.toLong())
            slot.framesRenderedOut.addAndGet(read.toLong())
            return read
        }

        if (resampler != null && !needsStretch) {
            var guard = 0
            while (resampler.availableOutputFrames() < frames && guard++ < 8) {
                val availIn = slot.ring.availableToRead()
                if (availIn <= 0) break
                val toPull = minOf(availIn, stageScratch.size / CHANNELS)
                val got = slot.ring.read(stageScratch, 0, toPull)
                if (got <= 0) break
                slot.framesConsumedIn.addAndGet(got.toLong())
                resampler.pushInput(stageScratch, 0, got)
            }
            val produced = resampler.pullOutput(dst, dstFrameOffset, frames)
            slot.framesRenderedOut.addAndGet(produced.toLong())
            return produced
        }

        // Resampler (if needed) -> WSOLA stretcher.
        val ws = stretcher!!
        ws.setTempoRatio(speedRatio)
        var guard = 0
        while (ws.availableOutputFrames() < frames && guard++ < 16) {
            val space = ws.availableInputSpace()
            if (space <= 0) break
            if (resampler == null) {
                val toPull = minOf(space, slot.ring.availableToRead(), stageScratch.size / CHANNELS)
                if (toPull <= 0) break
                val got = slot.ring.read(stageScratch, 0, toPull)
                if (got <= 0) break
                slot.framesConsumedIn.addAndGet(got.toLong())
                ws.pushInput(stageScratch, 0, got)
            } else {
                val toPullIn = minOf(slot.ring.availableToRead(), stageScratch.size / CHANNELS)
                if (toPullIn > 0) {
                    val gotIn = slot.ring.read(stageScratch, 0, toPullIn)
                    if (gotIn > 0) {
                        slot.framesConsumedIn.addAndGet(gotIn.toLong())
                        resampler.pushInput(stageScratch, 0, gotIn)
                    }
                }
                val resampAvail = minOf(resampler.availableOutputFrames(), space, stageScratch.size / CHANNELS)
                if (resampAvail > 0) {
                    val pulled = resampler.pullOutput(stageScratch, 0, resampAvail)
                    if (pulled > 0) ws.pushInput(stageScratch, 0, pulled)
                } else if (toPullIn <= 0) break
            }
        }
        if (slot.ring.isEos() && slot.ring.availableToRead() == 0 &&
            (resampler == null || resampler.availableOutputFrames() == 0)
        ) {
            ws.finishInput()
        }
        val produced = ws.pullOutput(dst, dstFrameOffset, frames)
        slot.framesRenderedOut.addAndGet(produced.toLong())
        return produced
    }

    companion object {
        const val CHANNELS = 2
        const val BLOCK_FRAMES = 512

        /**
         * Pure-JVM offline entry point exercising the exact production DSP stages
         * (PolyphaseResampler -> WsolaTimeStretcher -> DynamicMixEq -> Equal-Power Mix -> TruePeakLimiter).
         * Used by unit tests, Audio Output benchmarks, and Production Listening Batch 03.
         */
        @JvmStatic
        @JvmOverloads
        fun renderOffline(
            pcmA: FloatArray,
            rateA: Int,
            pcmB: FloatArray,
            rateB: Int,
            plan: AutoMixPlan,
            outputRate: Int = 48_000,
            contextFrames: Int = outputRate * 2,
            protectHeadroom: Boolean = true,
            bassSwap: Boolean = true,
            filterSweep: Boolean = false,
            vocalDuckDb: Float = 0f,
            outgoingTrimGain: Float = 1f,
            incomingTrimGain: Float = 1f,
            echoOut: Boolean = false
        ): FloatArray {
            val ch = 2
            val resA = if (rateA != outputRate) PolyphaseResampler(rateA, outputRate, ch) else null
            val resB = if (rateB != outputRate) PolyphaseResampler(rateB, outputRate, ch) else null

            fun resampleAll(src: FloatArray, res: PolyphaseResampler?): FloatArray {
                if (res == null) return src
                val totalIn = src.size / ch
                val estOut = ((totalIn.toLong() * res.outRate) / res.inRate + 64).toInt()
                val out = FloatArray(estOut * ch)
                var inPos = 0
                var outPos = 0
                val chunk = 2048
                val tmp = FloatArray(chunk * ch)
                while (inPos < totalIn) {
                    val n = minOf(chunk, totalIn - inPos)
                    res.pushInput(src, inPos, n)
                    inPos += n
                    while (res.availableOutputFrames() > 0) {
                        val avail = minOf(res.availableOutputFrames(), estOut - outPos)
                        if (avail <= 0) break
                        outPos += res.pullOutput(out, outPos, avail)
                    }
                }
                // Flush tail with silence padding
                res.pushInput(FloatArray(32 * ch), 0, 32)
                while (res.availableOutputFrames() > 0 && outPos < estOut) {
                    val avail = minOf(res.availableOutputFrames(), estOut - outPos)
                    outPos += res.pullOutput(out, outPos, avail)
                }
                return out.copyOf(outPos * ch)
            }

            val audioA = resampleAll(pcmA, resA)
            val audioB = resampleAll(pcmB, resB)
            val blendFrames = (plan.blendMs.toLong() * outputRate / 1000L).toInt().coerceAtLeast(2)
            val cueFrames = (plan.entrySkipMs.toLong() * outputRate / 1000L).toInt().coerceAtLeast(0)

            // Apply WSOLA time-stretching to B starting from cueFrames if matched.
            val stretchedB: FloatArray = if (plan.matched && abs(plan.initialTempoRatio - 1f) >= 0.002f) {
                val ws = WsolaTimeStretcher(outputRate, ch)
                val bStartSample = (cueFrames * ch).coerceAtMost(audioB.size)
                val bSource = audioB.copyOfRange(bStartSample, audioB.size)
                val bSourceFrames = bSource.size / ch
                val postFrames = contextFrames
                val totalTargetOut = blendFrames + postFrames + 4096
                val out = FloatArray(totalTargetOut * ch)
                var inPos = 0
                var outPos = 0
                val stepFrames = 512
                while (outPos < totalTargetOut && inPos < bSourceFrames) {
                    // Hold initialTempoRatio across the entire overlap, then smoothly recover to 1.0x post-handoff.
                    val ratio = if (outPos < blendFrames) {
                        plan.initialTempoRatio.coerceIn(0.96f, 1.04f)
                    } else {
                        val u = ((outPos - blendFrames).toFloat() / (postFrames.coerceAtLeast(1))).coerceIn(0f, 1f)
                        val smooth = u * u * (3f - 2f * u)
                        val r0 = plan.initialTempoRatio.coerceIn(0.96f, 1.04f)
                        r0 + (1f - r0) * smooth
                    }
                    ws.setTempoRatio(ratio)
                    val pushN = minOf(stepFrames, ws.availableInputSpace(), bSourceFrames - inPos)
                    if (pushN > 0) {
                        ws.pushInput(bSource, inPos, pushN)
                        inPos += pushN
                    }
                    val pulled = ws.pullOutput(out, outPos, minOf(stepFrames, totalTargetOut - outPos))
                    outPos += pulled
                    if (pushN == 0 && pulled == 0) break
                }
                out.copyOf(outPos * ch)
            } else {
                val bStartSample = (cueFrames * ch).coerceAtMost(audioB.size)
                audioB.copyOfRange(bStartSample, audioB.size)
            }

            val aFrames = audioA.size / ch
            val preFrames = contextFrames.coerceAtMost((aFrames - blendFrames).coerceAtLeast(0))
            val aMixStart = (aFrames - blendFrames - preFrames).coerceAtLeast(0)
            val postFrames = contextFrames.coerceAtMost(((stretchedB.size / ch) - blendFrames).coerceAtLeast(0))
            val totalFrames = preFrames + blendFrames + postFrames

            val eqA = DynamicMixEq(outputRate, ch)
            val eqB = DynamicMixEq(outputRate, ch)
            val echoA = EchoOutEffect(outputRate, ch).apply { if (echoOut) configure(plan.effectiveBBpm) }
            val masterLimiter = TruePeakLimiter(outputRate, ch)
            val output = FloatArray(totalFrames * ch)

            val level = AutoMixPlanner.playbackLevel(protectHeadroom)
            val isCrossfade = plan.kind == MixPlanKind.CROSSFADE

            for (f in 0 until totalFrames) {
                val idxOut = f * ch
                if (f < preFrames) {
                    val idxA = (aMixStart + f) * ch
                    for (c in 0 until ch) {
                        val s = if (idxA + c < audioA.size) audioA[idxA + c] * level else 0f
                        output[idxOut + c] = masterLimiter.processSample(s, c)
                    }
                } else if (f < preFrames + blendFrames) {
                    val rel = f - preFrames
                    val p = (rel.toDouble() / (blendFrames - 1).coerceAtLeast(1)).coerceIn(0.0, 1.0)
                    if (rel % 64 == 0) {
                        eqA.update(p.toFloat(), outgoing = true, bassSwap = bassSwap, filterSweep = filterSweep,
                            vocalDuckDb = vocalDuckDb, trimGain = outgoingTrimGain)
                        echoA.update(p.toFloat(), echoOut)
                        eqB.update(p.toFloat(), outgoing = false, bassSwap = bassSwap, filterSweep = filterSweep,
                            vocalDuckDb = 0f, trimGain = incomingTrimGain)
                    }
                    val angle = p * (PI / 2.0)
                    val headroom = if (isCrossfade) 1.0 else (1.0 - 0.14 * sin(p * PI))
                    val rawA = if (p >= 1.0) 0f else (cos(angle) * headroom).toFloat()
                    val rawB = (sin(angle) * headroom).toFloat()
                    val gA: Float
                    val gB: Float
                    if (protectHeadroom) {
                        val trim = level / maxOf(1f, rawA + rawB)
                        gA = rawA * trim
                        gB = rawB * trim
                    } else {
                        gA = rawA
                        gB = rawB
                    }
                    val idxA = (aMixStart + f) * ch
                    val idxB = rel * ch
                    for (c in 0 until ch) {
                        val aRaw = if (idxA + c < audioA.size) audioA[idxA + c] else 0f
                        val bRaw = if (idxB + c < stretchedB.size) stretchedB[idxB + c] else 0f
                        val eqOutA = eqA.processSample(c, aRaw)
                        val mixedA = if (echoOut) echoA.processSample(c, eqOutA, gA) else gA * eqOutA
                        val mixed = mixedA + gB * eqB.processSample(c, bRaw)
                        output[idxOut + c] = masterLimiter.processSample(mixed, c)
                    }
                } else {
                    val relB = f - preFrames
                    val idxB = relB * ch
                    for (c in 0 until ch) {
                        val s = if (idxB + c < stretchedB.size) stretchedB[idxB + c] * level else 0f
                        output[idxOut + c] = masterLimiter.processSample(s, c)
                    }
                }
            }
            return output
        }
    }
}
