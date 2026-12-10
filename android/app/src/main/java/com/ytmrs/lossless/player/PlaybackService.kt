package com.ytmrs.lossless.player

import android.content.Intent
import android.media.audiofx.BassBoost
import android.media.audiofx.Equalizer
import android.media.audiofx.LoudnessEnhancer
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaSessionService
import com.ytmrs.lossless.data.AppSettings
import com.ytmrs.lossless.data.YtmEngine
import okhttp3.OkHttpClient
import java.util.concurrent.TimeUnit

object AudioFxBridge {
    @Volatile
    private var sessionId: Int = 0
    private var equalizer: Equalizer? = null
    private var bassBoost: BassBoost? = null
    private var loudness: LoudnessEnhancer? = null
    private var lastSettings: AppSettings? = null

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
                le.enabled = settings.normalizeVolume
                if (settings.normalizeVolume) {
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

    private var preparedToken: MixPrepareToken? = null
    private var preparedReady = false
    private var mixingToken: MixPrepareToken? = null
    private var activePlan: AutoMixPlan? = null
    private var anchorStandbyPosMs: Long = 0L
    private var promoted = false
    private var onPreparedCallback: (() -> Unit)? = null
    private var onFailedCallback: (() -> Unit)? = null
    private var onActiveChanged: ((Player) -> Unit)? = null
    private var onMixInterruptedCallback: (() -> Unit)? = null

    private val standbyListener = object : Player.Listener {
        override fun onPlaybackStateChanged(playbackState: Int) {
            if (playbackState == Player.STATE_READY && preparedToken != null && !preparedReady) {
                preparedReady = true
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

    private val primaryListener = object : Player.Listener {
        override fun onAudioSessionIdChanged(audioSessionId: Int) {
            val current = session?.player as? ExoPlayer ?: return
            if (current.audioSessionId == audioSessionId) {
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

        override fun onIsPlayingChanged(isPlaying: Boolean) {
            val active = primary ?: return
            val secondary = standby ?: return
            if (mixingToken != null) {
                if (!isPlaying && active.playbackState != Player.STATE_ENDED && secondary.isPlaying) {
                    secondary.pause()
                } else if (isPlaying && !secondary.isPlaying && active.playbackState == Player.STATE_READY) {
                    secondary.play()
                }
            }
        }
    }

    fun bind(
        deckA: ExoPlayer,
        deckB: ExoPlayer,
        mediaSession: MediaSession,
        attrs: AudioAttributes
    ) {
        primary = deckA
        standby = deckB
        session = mediaSession
        audioAttrs = attrs
        deckA.addListener(primaryListener)
        deckB.addListener(standbyListener)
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
        preparedReady = false
        onPreparedCallback = onReady
        onFailedCallback = onFailed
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

    fun beginMix(token: MixPrepareToken, plan: AutoMixPlan, baseSpeed: Float): Boolean {
        val p = primary ?: return false
        val sb = standby ?: return false
        if (!isStandbyReadyFor(token) || plan.blendMs <= 0) return false
        if (p.playbackState != Player.STATE_READY && !p.isPlaying) return false

        mixingToken = token
        activePlan = plan
        promoted = false
        anchorStandbyPosMs = sb.currentPosition.coerceAtLeast(0L)

        configureStandby(sb)
        sb.playbackParameters = PlaybackParameters((baseSpeed * plan.initialTempoRatio).coerceIn(0.5f, 2.0f), 1.0f)
        sb.volume = 0.001f
        sb.play()
        return true
    }

    /** Advances active AutoMix strictly from deck B's playback clock. */
    fun tickMix(
        baseSpeed: Float,
        onProgress: (Float) -> Unit,
        onPromoteCompleted: (MixPrepareToken) -> Unit
    ) {
        val tok = mixingToken ?: return
        val plan = activePlan ?: return
        val p = primary ?: return
        val sb = standby ?: return

        val elapsed = (sb.currentPosition - anchorStandbyPosMs).coerceAtLeast(0L)
        val rawProg = (elapsed.toFloat() / plan.blendMs.coerceAtLeast(1)).coerceIn(0f, 1f)
        val (gainA, gainB) = AutoMixPlanner.automixGains(rawProg)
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

        oldActive.removeListener(primaryListener)
        newActive.removeListener(standbyListener)
        val continuePlaying = oldActive.playWhenReady
        // Detach the session before clearing A so controllers never receive A's stop as B's state.
        primary = newActive
        standby = oldActive
        s.player = newActive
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
        newActive.volume = 1f
        newActive.playbackParameters = PlaybackParameters(baseSpeed, 1f)
        newActive.addListener(primaryListener)
        oldActive.addListener(standbyListener)

        newActive.playWhenReady = continuePlaying
        AudioFxBridge.attachSession(newActive.audioSessionId)
        onActiveChanged?.invoke(newActive)

        mixingToken = null
        activePlan = null
        preparedToken = null
        preparedReady = false
    }

    fun cancelMix(baseSpeed: Float) {
        val hadActiveMix = mixingToken != null || preparedToken != null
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
            primary?.let { p ->
                p.volume = 1f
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

    fun currentPrimary(): Player? = primary

    fun unbind() {
        primary?.removeListener(primaryListener)
        primary?.removeListener(standbyListener)
        standby?.removeListener(primaryListener)
        standby?.removeListener(standbyListener)
        primary?.release()
        standby?.release()
        primary = null
        standby = null
        session = null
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

        val deckA = ExoPlayer.Builder(this)
            .setMediaSourceFactory(mediaSourceFactory)
            .setAudioAttributes(attrs, true)
            .setHandleAudioBecomingNoisy(true)
            .build()

        val deckB = ExoPlayer.Builder(this)
            .setMediaSourceFactory(mediaSourceFactory)
            .setAudioAttributes(attrs, false)
            .setHandleAudioBecomingNoisy(false)
            .build()

        AudioFxBridge.attachSession(deckA.audioSessionId)
        val session = MediaSession.Builder(this, deckA).build()
        mediaSession = session
        AutoMixDeckBridge.bind(deckA, deckB, session, attrs)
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
