package com.ytmrs.lossless.player

import android.app.PendingIntent
import android.content.Intent
import android.media.audiofx.BassBoost
import android.media.audiofx.Equalizer
import android.media.audiofx.LoudnessEnhancer
import android.os.Handler
import android.os.Looper
import android.view.KeyEvent
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.ForwardingPlayer
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaSessionService
import com.ytmrs.lossless.MainActivity
import com.ytmrs.lossless.data.AppSettings
import com.ytmrs.lossless.data.TransitionMode
import com.ytmrs.lossless.data.YtmEngine
import okhttp3.OkHttpClient
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit

object AudioFxBridge {
    @Volatile
    private var sessionId: Int = 0
    private var equalizer: Equalizer? = null
    private var bassBoost: BassBoost? = null
    private var loudness: LoudnessEnhancer? = null
    private var lastSettings: AppSettings? = null

    @OptIn(UnstableApi::class)
    @Synchronized
    fun attachSession(id: Int) {
        if (id == C.AUDIO_SESSION_ID_UNSET || id == 0 || id == sessionId) return
        releaseFx()
        sessionId = id
        runCatching {
            equalizer = Equalizer(0, id).apply { enabled = false }
        }
        runCatching {
            bassBoost = BassBoost(0, id).apply { enabled = false }
        }
        runCatching {
            loudness = LoudnessEnhancer(id).apply { enabled = false }
        }
        lastSettings?.let { apply(it) }
    }

    @Synchronized
    fun apply(settings: AppSettings) {
        lastSettings = settings
        runCatching {
            equalizer?.let { eq ->
                eq.enabled = settings.eqEnabled
                if (settings.eqEnabled) {
                    val bands = eq.numberOfBands.toInt()
                    val minLv = eq.bandLevelRange[0].toInt()
                    val maxLv = eq.bandLevelRange[1].toInt()
                    for (b in 0 until bands.coerceAtMost(settings.eqBandsMb.size)) {
                        val lv = settings.eqBandsMb[b].coerceIn(minLv, maxLv).toShort()
                        eq.setBandLevel(b.toShort(), lv)
                    }
                }
            }
        }
        runCatching {
            bassBoost?.let { bb ->
                val active = settings.eqEnabled && settings.bassBoostStrength > 0
                bb.enabled = active
                if (active && bb.strengthSupported) {
                    bb.setStrength(settings.bassBoostStrength.coerceIn(0, 1000).toShort())
                }
            }
        }
        runCatching {
            loudness?.let { le ->
                val mixingWithHeadroom = settings.protectMixHeadroom && settings.transitionMode != TransitionMode.OFF
                le.enabled = settings.normalizeVolume && !mixingWithHeadroom
                if (le.enabled) {
                    le.setTargetGain(250)
                }
            }
        }
    }

    @Synchronized
    fun releaseFx() {
        runCatching { equalizer?.release() }
        runCatching { bassBoost?.release() }
        runCatching { loudness?.release() }
        equalizer = null
        bassBoost = null
        loudness = null
        sessionId = 0
    }
}

@UnstableApi
object AutoMixDeckBridge {
    private var primary: ExoPlayer? = null
    private var standby: ExoPlayer? = null
    private var session: MediaSession? = null
    private var audioAttrs: AudioAttributes? = null
    private val pcmDecks = java.util.IdentityHashMap<ExoPlayer, LocalPcmDeck>()
    private val deckSlots = java.util.IdentityHashMap<ExoPlayer, Int>()
    private var mixerEngine: SharedPcmMixerEngine? = null
    private var sharedOverlap: LocalPcmOverlap? = null
    private var sharedCueMs = 0L
    private var usingSharedEngineMix = false
    @Volatile private var sharedEngineCompletedToken: MixPrepareToken? = null

    private var preparedToken: MixPrepareToken? = null
    private var prepareStartedMs = 0L
    private var preparedReady = false
    private var mixingToken: MixPrepareToken? = null
    private var activePlan: AutoMixPlan? = null
    @Volatile private var protectHeadroom = false
    @Volatile private var usePcmGain = false
    @Volatile private var sharedMixerSetting = true
    @Volatile private var sharedMixerEnabled = false

    fun usesPcmGain(): Boolean = usePcmGain
    fun usesSharedMixer(): Boolean = sharedMixerEnabled
    private var protectActiveMix = false
    private var anchorStandbyPosMs: Long = 0L
    private var promoted = false
    private var onPreparedCallback: (() -> Unit)? = null
    private var onFailedCallback: (() -> Unit)? = null
    private var onActiveChanged: ((Player) -> Unit)? = null
    private var onMixInterruptedCallback: (() -> Unit)? = null
    private var queueNavigation: ((Boolean) -> Unit)? = null

    @Volatile private var hasNextItem = false
    @Volatile private var hasPreviousItem = false
    private val mainHandler by lazy { Handler(Looper.getMainLooper()) }
    private val activeSessionWrappers = CopyOnWriteArrayList<QueueAwareSessionPlayer>()

    fun setQueueNavigation(navigate: ((Boolean) -> Unit)?) {
        queueNavigation = navigate
    }

    fun updateQueueCapabilities(hasNext: Boolean, hasPrevious: Boolean) {
        if (hasNextItem == hasNext && hasPreviousItem == hasPrevious) return
        hasNextItem = hasNext
        hasPreviousItem = hasPrevious
        mainHandler.post {
            activeSessionWrappers.forEach { it.notifyAvailableCommandsChanged() }
        }
    }

    internal fun mixerDiagnostics(): Pair<Int, Int> {
        val eng = mixerEngine ?: return 0 to 0
        return eng.outputRate() to eng.underrunCount()
    }

    internal fun stabilitySnapshot(): SharedPcmMixerEngine.StabilityTelemetry? = mixerEngine?.stabilityTelemetry()

    internal fun lifecycleTracer(): PcmLifecycleTracer? = mixerEngine?.lifecycleTracer()

    private var lastTraceFlushMs = 0L
    private var lastLoggedIncidents = 0

    internal fun pollTraceEvents(force: Boolean = false, reason: String = "tick") {
        val eng = mixerEngine ?: return
        val tr = eng.lifecycleTracer()
        val now = android.os.SystemClock.elapsedRealtime()
        val incidents = tr.independentStarvationIncidents.get()
        if (!force && incidents == lastLoggedIncidents && now - lastTraceFlushMs < 1000L) return
        lastTraceFlushMs = now
        lastLoggedIncidents = incidents

        val events = tr.drainEvents(256)
        for (ev in events) {
            android.util.Log.d(
                "MixTrace",
                "{\"type\":\"ev\",\"seq\":${ev.seq},\"tMs\":${String.format(java.util.Locale.US, "%.3f", ev.relMs)}," +
                    "\"slot\":${ev.slot},\"gen\":${ev.genId},\"kind\":\"${ev.kind}\"," +
                    "\"a0\":${ev.arg0},\"a1\":${ev.arg1},\"a2\":${ev.arg2}}"
            )
        }
        val activeIdx = deckSlots[primary] ?: 0
        val role0 = eng.slot(0).role.name
        val role1 = eng.slot(1).role.name
        syncExoCounters(tr)
        val snap = tr.snapshotJson(activeIdx, eng.outputRate(), role0, role1)
        val exoInfo = buildExoSnapshotJson()
        android.util.Log.d("MixTrace", "{\"type\":\"snap\",\"reason\":\"$reason\",\"mixer\":$snap,\"exo\":$exoInfo}")
    }

    private fun syncExoCounters(tr: PcmLifecycleTracer) {
        for (deck in listOfNotNull(primary, standby)) {
            val slotIdx = deckSlots[deck] ?: continue
            val c = deck.audioDecoderCounters ?: continue
            c.ensureUpdated()
            val d = tr.deck(slotIdx)
            d.decoderInputBuffers.set(c.queuedInputBufferCount.toLong())
            d.decoderOutputBuffers.set(c.renderedOutputBufferCount.toLong())
            d.decoderSkippedBuffers.set(c.skippedOutputBufferCount.toLong())
            d.decoderDroppedBuffers.set(c.droppedBufferCount.toLong())
        }
    }

    private fun buildExoSnapshotJson(): String {
        fun one(label: String, p: ExoPlayer?): String {
            if (p == null) return "\"$label\":null"
            val slotIdx = deckSlots[p] ?: -1
            val c = p.audioDecoderCounters
            c?.ensureUpdated()
            return "\"$label\":{\"slot\":$slotIdx,\"state\":${p.playbackState},\"pwr\":${p.playWhenReady}," +
                "\"playing\":${p.isPlaying},\"supp\":${p.playbackSuppressionReason}," +
                "\"pos\":${p.currentPosition},\"bufPos\":${p.bufferedPosition},\"bufDur\":${p.totalBufferedDuration}," +
                "\"spd\":${p.playbackParameters.speed}," +
                "\"decIn\":${c?.queuedInputBufferCount ?: -1},\"decOut\":${c?.renderedOutputBufferCount ?: -1}," +
                "\"decSkip\":${c?.skippedOutputBufferCount ?: -1},\"decDrop\":${c?.droppedBufferCount ?: -1}}"
        }
        return "{${one("primary", primary)},${one("standby", standby)}}"
    }

    internal class QueueAwareSessionPlayer(
        private val deck: ExoPlayer,
        private val canNext: () -> Boolean = { hasNextItem },
        private val canPrev: () -> Boolean = { hasPreviousItem }
    ) : ForwardingPlayer(deck) {
        private val listenerMap = java.util.IdentityHashMap<Player.Listener, Player.Listener>()

        private fun mergeCommands(base: Player.Commands): Player.Commands {
            val builder = base.buildUpon()
                .add(Player.COMMAND_PLAY_PAUSE)
                .add(Player.COMMAND_PREPARE)
                .add(Player.COMMAND_STOP)
                .add(Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM)
                .add(Player.COMMAND_SEEK_TO_DEFAULT_POSITION)
            if (canNext()) {
                builder.add(Player.COMMAND_SEEK_TO_NEXT).add(Player.COMMAND_SEEK_TO_NEXT_MEDIA_ITEM)
            } else {
                builder.remove(Player.COMMAND_SEEK_TO_NEXT).remove(Player.COMMAND_SEEK_TO_NEXT_MEDIA_ITEM)
            }
            if (canPrev()) {
                builder.add(Player.COMMAND_SEEK_TO_PREVIOUS).add(Player.COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM)
            } else {
                builder.remove(Player.COMMAND_SEEK_TO_PREVIOUS).remove(Player.COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM)
            }
            return builder.build()
        }

        fun notifyAvailableCommandsChanged() {
            val cmds = availableCommands
            synchronized(listenerMap) {
                listenerMap.keys.toList()
            }.forEach { it.onAvailableCommandsChanged(cmds) }
        }

        override fun getAvailableCommands(): Player.Commands = mergeCommands(super.getAvailableCommands())

        override fun isCommandAvailable(command: Int): Boolean = availableCommands.contains(command)

        override fun hasNextMediaItem(): Boolean = canNext()

        override fun hasPreviousMediaItem(): Boolean = canPrev()

        override fun getNextMediaItemIndex(): Int = if (canNext()) 1 else C.INDEX_UNSET

        override fun getPreviousMediaItemIndex(): Int = if (canPrev()) 0 else C.INDEX_UNSET

        override fun seekToNext() {
            mainHandler.post { queueNavigation?.invoke(true) }
        }

        override fun seekToNextMediaItem() {
            seekToNext()
        }

        override fun seekToPrevious() {
            mainHandler.post { queueNavigation?.invoke(false) }
        }

        override fun seekToPreviousMediaItem() {
            seekToPrevious()
        }

        override fun seekTo(positionMs: Long) {
            if (mixingToken != null) {
                cancelMix(deck.playbackParameters.speed)
                mainHandler.post { onMixInterruptedCallback?.invoke() }
            }
            super.seekTo(positionMs)
        }

        override fun addListener(listener: Player.Listener) {
            super.addListener(listener)
            val cmdBridge = object : Player.Listener {
                override fun onAvailableCommandsChanged(availableCommands: Player.Commands) {
                    listener.onAvailableCommandsChanged(mergeCommands(availableCommands))
                }
            }
            synchronized(listenerMap) {
                listenerMap[listener] = cmdBridge
            }
            deck.addListener(cmdBridge)
        }

        override fun removeListener(listener: Player.Listener) {
            val cmdBridge = synchronized(listenerMap) { listenerMap.remove(listener) }
            super.removeListener(listener)
            if (cmdBridge != null) {
                deck.removeListener(cmdBridge)
            }
        }
    }

    @OptIn(UnstableApi::class)
    fun sessionPlayer(deck: ExoPlayer): Player {
        activeSessionWrappers.clear()
        return QueueAwareSessionPlayer(deck).also { activeSessionWrappers.add(it) }
    }

    private val standbyListener = object : Player.Listener {
        override fun onPlaybackStateChanged(playbackState: Int) {
            if (com.ytmrs.lossless.BuildConfig.DEBUG) {
                val sb = standby
                val slotIdx = sb?.let { deckSlots[it] } ?: -1
                android.util.Log.d("MixTrace", "{\"type\":\"standby_state\",\"slot\":$slotIdx,\"state\":$playbackState,\"pwr\":${sb?.playWhenReady},\"supp\":${sb?.playbackSuppressionReason}}")
            }
            if (playbackState == Player.STATE_READY && preparedToken != null && !preparedReady) {
                preparedReady = true
                playbackMetric("prepare_ready", "elapsedMs", android.os.SystemClock.elapsedRealtime() - prepareStartedMs)
                onPreparedCallback?.invoke()
                onPreparedCallback = null
            }
        }

        override fun onPlayerError(error: PlaybackException) {
            if (mixingToken != null) {
                val speed = primary?.playbackParameters?.speed ?: 1.0f
                cancelMix(speed)
                onMixInterruptedCallback?.invoke()
            } else {
                preparedReady = false
                preparedToken = null
                onFailedCallback?.invoke()
                onFailedCallback = null
            }
        }
    }

    private var onPrimaryEnded: ((Player) -> Unit)? = null

    fun setOnPrimaryEnded(listener: ((Player) -> Unit)?) {
        onPrimaryEnded = listener
    }

    private val primaryListener = object : Player.Listener {
        override fun onPlaybackStateChanged(playbackState: Int) {
            val deck = primary ?: return
            if (com.ytmrs.lossless.BuildConfig.DEBUG) {
                android.util.Log.d("MixAudio", "event=primary_state state=$playbackState isPlaying=${deck.isPlaying} pos=${deck.currentPosition} dur=${deck.duration}")
            }
            if (playbackState == Player.STATE_ENDED && deck.playbackState == Player.STATE_ENDED) {
                // Let any in-progress session swap finish before attempting a queue advance.
                android.os.Handler(deck.applicationLooper).post { onPrimaryEnded?.invoke(deck) }
            }
        }

        override fun onAudioSessionIdChanged(audioSessionId: Int) {
            val current = primary ?: return
            if (current.audioSessionId == audioSessionId && !sharedMixerEnabled) {
                AudioFxBridge.attachSession(audioSessionId)
            }
        }

        override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
            if (!playWhenReady && reason == Player.PLAY_WHEN_READY_CHANGE_REASON_AUDIO_BECOMING_NOISY &&
                (preparedToken != null || mixingToken != null)
            ) {
                val speed = primary?.playbackParameters?.speed ?: 1.0f
                cancelMix(speed)
                onMixInterruptedCallback?.invoke()
            }
        }

        override fun onPlaybackSuppressionReasonChanged(playbackSuppressionReason: Int) {
            if (com.ytmrs.lossless.BuildConfig.DEBUG) {
                val deck = primary
                val slotIdx = deck?.let { deckSlots[it] } ?: -1
                android.util.Log.d("MixTrace", "{\"type\":\"primary_suppression\",\"slot\":$slotIdx,\"supp\":$playbackSuppressionReason,\"pwr\":${deck?.playWhenReady},\"playing\":${deck?.isPlaying}}")
            }
        }

        override fun onIsPlayingChanged(isPlaying: Boolean) {
            if (com.ytmrs.lossless.BuildConfig.DEBUG) {
                val deck = primary
                val slotIdx = deck?.let { deckSlots[it] } ?: -1
                android.util.Log.d("MixTrace", "{\"type\":\"primary_playing\",\"slot\":$slotIdx,\"playing\":$isPlaying,\"pwr\":${deck?.playWhenReady},\"state\":${deck?.playbackState},\"supp\":${deck?.playbackSuppressionReason}}")
            }
            val active = primary ?: return
            val secondary = standby ?: return
            if (mixingToken != null && sharedOverlap == null && !usingSharedEngineMix) {
                if (!isPlaying && active.playbackState != Player.STATE_ENDED && secondary.isPlaying) {
                    secondary.pause()
                } else if (isPlaying && !secondary.isPlaying && active.playbackState == Player.STATE_READY) {
                    secondary.play()
                }
            }
        }
    }

    internal fun bind(
        deckA: ExoPlayer,
        deckB: ExoPlayer,
        mediaSession: MediaSession,
        attrs: AudioAttributes,
        pcmA: LocalPcmDeck,
        pcmB: LocalPcmDeck,
        engine: SharedPcmMixerEngine
    ) {
        primary = deckA
        standby = deckB
        session = mediaSession
        audioAttrs = attrs
        pcmDecks[deckA] = pcmA
        pcmDecks[deckB] = pcmB
        deckSlots[deckA] = 0
        deckSlots[deckB] = 1
        mixerEngine = engine
        engine.activateSlot(0)
        pendingDebugTapPath?.let { path ->
            if (com.ytmrs.lossless.BuildConfig.DEBUG && path.isNotBlank()) {
                engine.enableDebugOutputTap(java.io.File(path))
            }
        }
        deckA.addListener(primaryListener)
        deckB.addListener(standbyListener)
        deckA.volume = AutoMixPlanner.playbackLevel(protectHeadroom)
    }

    fun configureHeadroom(settings: AppSettings) {
        protectHeadroom = settings.protectMixHeadroom && settings.transitionMode != TransitionMode.OFF
        sharedMixerSetting = settings.sharedPcmMixer && settings.transitionMode != TransitionMode.OFF
        if (mixingToken == null) {
            usePcmGain = protectHeadroom
            sharedMixerEnabled = sharedMixerSetting
            mixerEngine?.setProtectHeadroom(protectHeadroom)
            primary?.volume = AutoMixPlanner.playbackLevel(protectHeadroom)
        }
    }

    fun setOnActiveDeckChanged(cb: ((Player) -> Unit)?) {
        onActiveChanged = cb
    }

    fun setOnMixInterrupted(cb: (() -> Unit)?) {
        onMixInterruptedCallback = cb
    }

    fun prepareStandby(
        token: MixPrepareToken,
        item: MediaItem,
        seekMs: Long,
        onReady: () -> Unit,
        onFailed: () -> Unit
    ) {
        val sb = standby ?: return
        if (mixingToken != null) return
        preparedToken = token
        prepareStartedMs = android.os.SystemClock.elapsedRealtime()
        lastCueMs = seekMs
        preparedReady = false
        onPreparedCallback = onReady
        onFailedCallback = onFailed
        if (sharedMixerEnabled) {
            deckSlots[sb]?.let { slotIdx ->
                mixerEngine?.slot(slotIdx)?.let { s ->
                    s.role = SharedPcmMixerEngine.DeckRole.STANDBY_PREROLL
                    s.resetForFlush(seekMs.coerceAtLeast(0L) * 1000L)
                }
            }
        }
        configureStandby(sb)
        sb.playWhenReady = false
        sb.volume = 0f
        sb.setMediaItem(item)
        sb.prepare()
        if (seekMs > 0L) {
            sb.seekTo(seekMs)
        }
    }

    fun isStandbyReadyFor(token: MixPrepareToken): Boolean {
        val sb = standby ?: return false
        return preparedToken == token && sb.playbackState == Player.STATE_READY
    }

    private var lastCueMs = -1L

    fun alignStandbyCue(token: MixPrepareToken, cueMs: Long): Boolean {
        val deck = standby ?: return false
        if (!isStandbyReadyFor(token)) return false
        if (cueMs != lastCueMs) {
            lastCueMs = cueMs
            if (sharedMixerEnabled) {
                deckSlots[deck]?.let { slotIdx ->
                    mixerEngine?.slot(slotIdx)?.resetForFlush(cueMs.coerceAtLeast(0L) * 1000L)
                }
            }
            deck.seekTo(cueMs)
            return false
        }
        return true
    }

    internal fun prerollStandbyPcm(token: MixPrepareToken, cueMs: Long) {
        val sb = standby ?: return
        val eng = mixerEngine ?: return
        if (!sharedMixerEnabled || !isStandbyReadyFor(token)) return
        val slotIdx = deckSlots[sb] ?: return
        val slot = eng.slot(slotIdx)
        val cueUs = cueMs.coerceAtLeast(0L) * 1000L
        if (slot.role == SharedPcmMixerEngine.DeckRole.STANDBY_PREROLL && slot.targetCueUs != cueUs) {
            slot.resetForFlush(cueUs)
            sb.seekTo(cueMs)
        }
        if (!sb.playWhenReady) {
            configureStandby(sb)
            sb.volume = 0f
            sb.play()
        }
    }

    internal fun beginSharedMix(
        token: MixPrepareToken,
        plan: AutoMixPlan,
        leadMs: Long,
        bassSwap: Boolean = true,
        filterSweep: Boolean = false,
        vocalDuckDb: Float = 0f,
        outgoingTrimGain: Float = 1f,
        incomingTrimGain: Float = 1f,
        targetActivePosUs: Long = Long.MIN_VALUE,
        echoOut: Boolean = false,
        timeline: TransitionTimeline? = null
    ): Boolean {
        val p = primary ?: return false
        val sb = standby ?: return false
        val eng = mixerEngine ?: return false
        if (!sharedMixerEnabled || !isStandbyReadyFor(token) || plan.blendMs <= 0) return false
        if (p.playbackState != Player.STATE_READY && !p.isPlaying) return false
        val slotIdx = deckSlots[sb] ?: return false
        val standbySlot = eng.slot(slotIdx)
        if (standbySlot.role == SharedPcmMixerEngine.DeckRole.IDLE) {
            standbySlot.role = SharedPcmMixerEngine.DeckRole.STANDBY_PREROLL
            standbySlot.targetCueUs = plan.entrySkipMs.toLong() * 1000L
        }
        if (!sb.playWhenReady) {
            configureStandby(sb)
            sb.volume = 0f
            sb.play()
        }
        val speed = eng.playbackSpeedFactor()
        val renderPosUs = p.currentPosition.coerceAtLeast(0L) * 1000L + (eng.getOutputLatencyUs() * speed).toLong()
        val compensatedLeadUs = if (targetActivePosUs > 0L) {
            (targetActivePosUs - renderPosUs).coerceAtLeast(0L)
        } else {
            leadMs.coerceAtLeast(0L) * 1000L
        }
        val leadFrames = ((compensatedLeadUs.toDouble() * eng.outputRate()) / (1_000_000.0 * speed)).toLong()
        if (!eng.scheduleMix(
                token = token,
                plan = plan,
                leadFrames = leadFrames,
                protectHeadroom = protectHeadroom,
                bassSwap = bassSwap,
                filterSweep = filterSweep,
                vocalDuckDb = vocalDuckDb,
                outgoingTrimGain = outgoingTrimGain,
                incomingTrimGain = incomingTrimGain,
                echoOut = echoOut,
                timeline = timeline?.takeIf {
                    it.strategy == DjStrategy.PHRASE_BLEND && plan.kind == MixPlanKind.PHRASE_MIX &&
                        p.currentMediaItem?.mediaId == token.fromId && sb.currentMediaItem?.mediaId == token.toId &&
                        it.durationMs == plan.blendMs && it.entrySkipMs == plan.entrySkipMs && PlaybackAutomation.supports(it)
                }
            )
        ) return false
        mixingToken = token
        activePlan = plan
        protectActiveMix = protectHeadroom
        promoted = false
        usingSharedEngineMix = true
        sharedEngineCompletedToken = null
        return true
    }

    internal fun onSharedMixerCompleted(token: MixPrepareToken) {
        sharedEngineCompletedToken = token
    }

    /** The outgoing Media3 sink owns every overlap frame. B stays silent until handoff. */
    internal fun beginLocalPcmMix(token: MixPrepareToken, plan: AutoMixPlan, head: LocalPcmHead, durationMs: Long): Boolean {
        val p = primary ?: return false
        val b = standby ?: return false
        val deck = pcmDecks[p] ?: return false
        val format = deck.format ?: return false
        if (!usePcmGain || !isStandbyReadyFor(token) || !p.isPlaying ||
            format.rate != head.sampleRate || format.channels != head.channels || head.startUs !in 0L..1000L ||
            p.playbackParameters.speed != 1f || plan.initialTempoRatio != 1f
        ) return false
        val blendFrames = (plan.blendMs.toLong() * format.rate / 1000).toInt()
        val cue = ((plan.entrySkipMs * 1000L - head.startUs) * format.rate / 1_000_000).toInt().coerceAtLeast(0)
        if (blendFrames < 2 || cue + blendFrames > head.sampleCount / format.channels) return false
        val startFrame = (durationMs - plan.blendMs).coerceAtLeast(0L) * format.rate / 1000
        val overlap = LocalPcmOverlap(head, startFrame, blendFrames, cue)
        activePlan = plan
        mixingToken = token
        protectActiveMix = protectHeadroom
        promoted = false
        sharedCueMs = plan.entrySkipMs.toLong()
        sharedOverlap = overlap
        b.seekTo(sharedCueMs + plan.blendMs)
        deck.overlap = overlap
        return true
    }

    fun beginMix(token: MixPrepareToken, plan: AutoMixPlan, baseSpeed: Float): Boolean {
        val p = primary ?: return false
        val sb = standby ?: return false
        if (!isStandbyReadyFor(token) || plan.blendMs <= 0) return false
        if (p.playbackState != Player.STATE_READY && !p.isPlaying) return false

        mixingToken = token
        activePlan = plan
        protectActiveMix = protectHeadroom
        promoted = false
        anchorStandbyPosMs = sb.currentPosition.coerceAtLeast(0L)

        configureStandby(sb)
        sb.playbackParameters = PlaybackParameters((baseSpeed * plan.initialTempoRatio).coerceIn(0.5f, 2.0f), 1.0f)
        sb.volume = 0f
        sb.play()
        return true
    }

    /** Advances active AutoMix from shared mixer frame clock or standby deck clock. */
    fun tickMix(
        baseSpeed: Float,
        onProgress: (Float) -> Unit,
        onPromoteCompleted: (MixPrepareToken) -> Unit
    ) {
        val tok = mixingToken ?: return
        val plan = activePlan ?: return
        val p = primary ?: return
        val sb = standby ?: return

        if (usingSharedEngineMix) {
            val eng = mixerEngine
            if (eng != null) {
                val prog = eng.currentMixProgress()
                onProgress(prog)
                if (sharedEngineCompletedToken == tok && !promoted) {
                    promoted = true
                    completeSwap(baseSpeed)
                    onPromoteCompleted(tok)
                }
                return
            }
        }

        sharedOverlap?.let { local ->
            val progress = ((p.currentPosition * local.head.sampleRate / 1000 - local.startFrame).toFloat() /
                local.frameCount).coerceIn(0f, 1f)
            onProgress(progress)
            if (p.playbackState == Player.STATE_ENDED && !promoted) {
                promoted = true
                val played = local.consumed
                val position = sharedCueMs + played.toLong() * 1000 / local.head.sampleRate
                if (played != local.frameCount) sb.seekTo(position)
                if (com.ytmrs.lossless.BuildConfig.DEBUG) android.util.Log.d("MixAudio",
                    "event=shared_pcm_handoff frames=$played expected=${local.frameCount} rate=${local.head.sampleRate}")
                pcmDecks[p]?.overlap = null
                sharedOverlap = null
                completeSwap(baseSpeed)
                onPromoteCompleted(tok)
            }
            return
        }

        val elapsed = (sb.currentPosition - anchorStandbyPosMs).coerceAtLeast(0L)
        val rawProg = (elapsed.toFloat() / plan.blendMs.coerceAtLeast(1)).coerceIn(0f, 1f)
        val (gainA, gainB) = AutoMixPlanner.playbackGains(plan, rawProg, protectActiveMix)
        p.volume = gainA
        sb.volume = gainB

        val tempoMult = AutoMixPlanner.automixTempoAt(rawProg, plan.initialTempoRatio)
        sb.playbackParameters = PlaybackParameters((baseSpeed * tempoMult).coerceIn(0.5f, 2.0f), 1.0f)
        onProgress(rawProg)

        val aEnded = p.playbackState == Player.STATE_ENDED
        if ((rawProg >= 1.0f || aEnded) && !promoted) {
            promoted = true
            completeSwap(baseSpeed)
            onPromoteCompleted(tok)
        }
    }

    private fun completeSwap(baseSpeed: Float) {
        val oldActive = primary ?: return
        val newActive = standby ?: return
        val s = session ?: return
        val attrs = audioAttrs
        val wasSharedMix = usingSharedEngineMix
        val newSlotIdx = deckSlots[newActive] ?: -1
        val oldSlotIdx = deckSlots[oldActive] ?: -1
        if (wasSharedMix) {
            mixerEngine?.lifecycleTracer()?.let { tr ->
                if (newSlotIdx in 0..1) {
                    tr.record(newSlotIdx, tr.deck(newSlotIdx).generationId.get(), PcmLifecycleTracer.EventKind.BRIDGE_SWAP_BEGIN, oldSlotIdx.toLong(), newActive.playbackState.toLong(), if (newActive.playWhenReady) 1L else 0L)
                }
            }
            pollTraceEvents(force = true, reason = "swap_pre")
        }

        oldActive.removeListener(primaryListener)
        newActive.removeListener(standbyListener)
        val continuePlaying = oldActive.playWhenReady
        // Detach the session before clearing A so controllers never receive A's stop as B's state.
        primary = newActive
        standby = oldActive
        s.player = sessionPlayer(newActive)
        oldActive.playWhenReady = false
        oldActive.pause()
        oldActive.stop()
        oldActive.clearMediaItems()
        oldActive.volume = 1f
        oldActive.playbackParameters = PlaybackParameters(baseSpeed, 1f)
        configureStandby(oldActive)

        if (attrs != null) {
            newActive.setAudioAttributes(attrs, true)
        }
        // Headset-disconnect handling follows the active player, just like audio focus.
        newActive.setHandleAudioBecomingNoisy(true)
        usePcmGain = protectHeadroom
        sharedMixerEnabled = sharedMixerSetting
        if (wasSharedMix) {
            deckSlots[newActive]?.let { mixerEngine?.activateSlot(it, preserveRecovery = true) }
        }
        newActive.volume = AutoMixPlanner.playbackLevel(protectHeadroom)
        newActive.playbackParameters = PlaybackParameters(baseSpeed, 1f)
        newActive.addListener(primaryListener)
        oldActive.addListener(standbyListener)

        newActive.playWhenReady = continuePlaying
        if (!sharedMixerEnabled) {
            AudioFxBridge.attachSession(newActive.audioSessionId)
        } else {
            mixerEngine?.sessionId()?.takeIf { it != 0 }?.let(AudioFxBridge::attachSession)
        }
        onActiveChanged?.invoke(newActive)

        usingSharedEngineMix = false
        sharedEngineCompletedToken = null
        mixingToken = null
        activePlan = null
        preparedToken = null
        preparedReady = false
        if (wasSharedMix) {
            mixerEngine?.lifecycleTracer()?.let { tr ->
                if (newSlotIdx in 0..1) {
                    tr.record(newSlotIdx, tr.deck(newSlotIdx).generationId.get(), PcmLifecycleTracer.EventKind.BRIDGE_SWAP_END, oldSlotIdx.toLong(), newActive.playbackState.toLong(), if (newActive.playWhenReady) 1L else 0L)
                }
            }
            pollTraceEvents(force = true, reason = "swap_post")
        }
    }

    fun cancelMix(baseSpeed: Float) {
        val hadActiveMix = mixingToken != null || preparedToken != null
        sharedOverlap = null
        pcmDecks.values.forEach { it.overlap = null }
        mixerEngine?.cancelMix()
        usingSharedEngineMix = false
        sharedEngineCompletedToken = null
        mixingToken = null
        activePlan = null
        preparedToken = null
        preparedReady = false
        onPreparedCallback = null
        onFailedCallback = null
        promoted = false

        standby?.let { sb ->
            sb.playWhenReady = false
            sb.pause()
            sb.stop()
            sb.clearMediaItems()
            sb.volume = 1f
            sb.playbackParameters = PlaybackParameters(baseSpeed, 1f)
            configureStandby(sb)
        }
        if (hadActiveMix) {
            usePcmGain = protectHeadroom
            sharedMixerEnabled = sharedMixerSetting
            primary?.let { p ->
                p.volume = AutoMixPlanner.playbackLevel(protectHeadroom)
                p.playbackParameters = PlaybackParameters(baseSpeed, 1f)
            }
        }
    }

    private fun configureStandby(player: ExoPlayer) {
        player.setHandleAudioBecomingNoisy(false)
        audioAttrs?.let { attrs ->
            player.setAudioAttributes(attrs, false)
        }
    }

    fun isMixing(): Boolean = mixingToken != null

    @Volatile private var pendingDebugTapPath: String? = null

    fun isActiveDeckLowWater(): Boolean =
        sharedMixerEnabled && (mixerEngine?.isActiveDeckLowWater() == true)

    fun isActiveDeckHealthyForBackgroundWork(): Boolean =
        !sharedMixerEnabled || (mixerEngine?.isActiveDeckHealthyForBackgroundWork() ?: true)

    fun setDebugOutputTapPath(path: String?) {
        if (!com.ytmrs.lossless.BuildConfig.DEBUG) return
        pendingDebugTapPath = path?.takeIf { it.isNotBlank() }
        val eng = mixerEngine ?: return
        if (path.isNullOrBlank()) eng.disableDebugOutputTap()
        else eng.enableDebugOutputTap(java.io.File(path))
    }

    fun currentPrimary(): Player? = primary

    fun unbind() {
        primary?.removeListener(primaryListener)
        primary?.removeListener(standbyListener)
        standby?.removeListener(primaryListener)
        standby?.removeListener(standbyListener)
        primary?.release()
        standby?.release()
        mixerEngine?.shutdown()
        mixerEngine = null
        pendingDebugTapPath = null
        deckSlots.clear()
        pcmDecks.values.forEach { it.overlap = null }
        pcmDecks.clear()
        sharedOverlap = null
        activeSessionWrappers.clear()
        primary = null
        standby = null
        session = null
        usingSharedEngineMix = false
        sharedEngineCompletedToken = null
        mixingToken = null
        activePlan = null
        preparedToken = null
        preparedReady = false
        onActiveChanged = null
        onMixInterruptedCallback = null
    }
}

class PlaybackService : MediaSessionService() {
    private var mediaSession: MediaSession? = null

    @OptIn(UnstableApi::class)
    override fun onCreate() {
        super.onCreate()
        val http = OkHttpClient.Builder()
            .addNetworkInterceptor { chain ->
                chain.proceed(com.ytmrs.lossless.data.nctMediaRequest(chain.request()))
            }
            .followRedirects(true)
            .followSslRedirects(true)
            .connectTimeout(20, TimeUnit.SECONDS)
            .readTimeout(30, TimeUnit.SECONDS)
            .build()

        val okHttpFactory = OkHttpDataSource.Factory(http)
            .setUserAgent(YtmEngine.VISIONOS_UA)
        val dataSourceFactory = DefaultDataSource.Factory(this, okHttpFactory)
        val mediaSourceFactory = DefaultMediaSourceFactory(dataSourceFactory)

        val attrs = AudioAttributes.Builder()
            .setUsage(C.USAGE_MEDIA)
            .setContentType(C.AUDIO_CONTENT_TYPE_MUSIC)
            .build()

        val pcmA = LocalPcmDeck()
        val pcmB = LocalPcmDeck()
        val engine = SharedPcmMixerEngine(
            onAudioSessionId = { id ->
                if (AutoMixDeckBridge.usesSharedMixer() && id != 0) {
                    AudioFxBridge.attachSession(id)
                }
            },
            onMixCompleted = { tok ->
                AutoMixDeckBridge.onSharedMixerCompleted(tok)
            },
            isAnalysisActive = { AudioPcmAnalyzer.isAnalyzing() }
        )

        fun buildLoadControl() = DefaultLoadControl.Builder()
            .setBufferDurationsMs(15_000, 45_000, 250, 750)
            .build()

        val deckA = ExoPlayer.Builder(
            this,
            MixRenderersFactory(this, pcmA, engine, 0, AutoMixDeckBridge::usesSharedMixer, AutoMixDeckBridge::usesPcmGain)
        )
            .setMediaSourceFactory(mediaSourceFactory)
            .setLoadControl(buildLoadControl())
            .setAudioAttributes(attrs, true)
            .setHandleAudioBecomingNoisy(true)
            .build()

        val deckB = ExoPlayer.Builder(
            this,
            MixRenderersFactory(this, pcmB, engine, 1, AutoMixDeckBridge::usesSharedMixer, AutoMixDeckBridge::usesPcmGain)
        )
            .setMediaSourceFactory(mediaSourceFactory)
            .setLoadControl(buildLoadControl())
            .setAudioAttributes(attrs, false)
            .setHandleAudioBecomingNoisy(false)
            .build()

        if (com.ytmrs.lossless.BuildConfig.DEBUG) {
            deckA.addAnalyticsListener(MixAudioMetrics("A", 0) { AutoMixDeckBridge.lifecycleTracer() })
            deckB.addAnalyticsListener(MixAudioMetrics("B", 1) { AutoMixDeckBridge.lifecycleTracer() })
        }
        AudioFxBridge.attachSession(deckA.audioSessionId)
        val callback = object : MediaSession.Callback {
            override fun onConnect(
                session: MediaSession,
                controller: MediaSession.ControllerInfo
            ): MediaSession.ConnectionResult {
                val base = super.onConnect(session, controller)
                val playerCmds = base.availablePlayerCommands.buildUpon()
                    .add(Player.COMMAND_SEEK_TO_NEXT)
                    .add(Player.COMMAND_SEEK_TO_NEXT_MEDIA_ITEM)
                    .add(Player.COMMAND_SEEK_TO_PREVIOUS)
                    .add(Player.COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM)
                    .build()
                return MediaSession.ConnectionResult.accept(base.availableSessionCommands, playerCmds)
            }

            override fun onMediaButtonEvent(
                session: MediaSession,
                controllerInfo: MediaSession.ControllerInfo,
                intent: Intent
            ): Boolean {
                @Suppress("DEPRECATION")
                val keyEvent = intent.getParcelableExtra<KeyEvent>(Intent.EXTRA_KEY_EVENT)
                if (keyEvent != null && keyEvent.action == KeyEvent.ACTION_DOWN) {
                    when (keyEvent.keyCode) {
                        KeyEvent.KEYCODE_MEDIA_NEXT -> {
                            session.player.seekToNext()
                            return true
                        }
                        KeyEvent.KEYCODE_MEDIA_PREVIOUS -> {
                            session.player.seekToPrevious()
                            return true
                        }
                    }
                }
                return super.onMediaButtonEvent(session, controllerInfo, intent)
            }
        }
        val openPlayer = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java)
                .setAction(MainActivity.ACTION_NOW_PLAYING)
                .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val session = MediaSession.Builder(this, AutoMixDeckBridge.sessionPlayer(deckA))
            .setSessionActivity(openPlayer)
            .setCallback(callback)
            .build()
        mediaSession = session
        AutoMixDeckBridge.bind(deckA, deckB, session, attrs, pcmA, pcmB, engine)
    }

    override fun onGetSession(controllerInfo: MediaSession.ControllerInfo): MediaSession? {
        return mediaSession
    }

    @OptIn(UnstableApi::class)
    override fun onTaskRemoved(rootIntent: Intent?) {
        AutoMixDeckBridge.cancelMix(1.0f)
        mediaSession?.player?.let { p ->
            p.playWhenReady = false
            p.pause()
            p.stop()
            p.clearMediaItems()
        }
        AudioFxBridge.releaseFx()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
        super.onTaskRemoved(rootIntent)
    }

    @OptIn(UnstableApi::class)
    override fun onDestroy() {
        AudioFxBridge.releaseFx()
        mediaSession?.run {
            release()
            mediaSession = null
        }
        AutoMixDeckBridge.unbind()
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }
}
