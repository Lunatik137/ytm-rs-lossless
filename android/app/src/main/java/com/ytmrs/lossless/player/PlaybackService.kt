package com.ytmrs.lossless.player

import android.content.Intent
import android.media.audiofx.BassBoost
import android.media.audiofx.Equalizer
import android.media.audiofx.LoudnessEnhancer
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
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

        val player = ExoPlayer.Builder(this)
            .setMediaSourceFactory(mediaSourceFactory)
            .setAudioAttributes(attrs, true)
            .setHandleAudioBecomingNoisy(true)
            .build()

        player.addListener(object : Player.Listener {
            override fun onAudioSessionIdChanged(audioSessionId: Int) {
                AudioFxBridge.attachSession(audioSessionId)
            }
        })
        AudioFxBridge.attachSession(player.audioSessionId)

        mediaSession = MediaSession.Builder(this, player).build()
    }

    override fun onGetSession(controllerInfo: MediaSession.ControllerInfo): MediaSession? {
        return mediaSession
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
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

    override fun onDestroy() {
        AudioFxBridge.releaseFx()
        mediaSession?.run {
            player.playWhenReady = false
            player.stop()
            player.clearMediaItems()
            player.release()
            release()
            mediaSession = null
        }
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }
}
