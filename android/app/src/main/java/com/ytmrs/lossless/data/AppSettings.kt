package com.ytmrs.lossless.data

import android.content.SharedPreferences
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json

@Serializable
enum class TransitionMode(val label: String) {
    OFF("Tắt"),
    CROSSFADE("Crossfade"),
    AUTOMIX("AutoMix")
}

@Serializable
enum class ThemePreset(val label: String) {
    DEFAULT("Mặc định"),
    KAWARP("Kawarp Glow"),
    SPOTIFY_DARK("Spotify Dark"),
    AMOLED("AMOLED Đen tuyệt đối"),
    OCEAN("Ocean Blue"),
    SUNSET("Sunset Warm")
}

@Serializable
enum class EqPreset(val label: String, val bandMillibels: List<Int>) {
    FLAT("Mặc định (Flat)", listOf(0, 0, 0, 0, 0)),
    BASS_BOOST("Tăng Bass", listOf(550, 350, 0, 100, 200)),
    VOCAL("Giọng hát (Vocal)", listOf(-150, 100, 450, 350, 100)),
    ROCK("Rock", listOf(400, 200, -100, 300, 450)),
    POP("Pop", listOf(-100, 250, 400, 200, -100)),
    JAZZ("Jazz", listOf(300, 150, -150, 200, 350)),
    ELECTRONIC("Electronic", listOf(450, 300, 0, 250, 450))
}

@Serializable
data class AppSettings(
    // 1. Listening - Playback
    val parallelDownloads: Int = 2,
    val strictFlac: Boolean = false,
    val qualityMode: AudioQualityMode = AudioQualityMode.AUTO_LOSSLESS,
    val pinnedSource: AudioSourceId? = null,
    val autoplay: Boolean = true,
    val playbackSpeed: Float = 1.0f,
    val transitionMode: TransitionMode = TransitionMode.AUTOMIX,
    val crossfadeDurationSec: Int = 5,
    val experimentalDualClockBeatMix: Boolean = false,
    val onnxRhythmAnalysis: Boolean = false,
    val experimentalLocalPcmMixer: Boolean = false,
    val sharedPcmMixer: Boolean = true,
    val protectMixHeadroom: Boolean = true,
    val advancedVocalProtection: Boolean = true,

    // 2. Listening - Sound & EQ
    val normalizeVolume: Boolean = true,
    val eqEnabled: Boolean = false,
    val flowStage: FlowStage = FlowStage(),
    val songStages: Map<String, FlowStage> = emptyMap(),
    val eqPreset: EqPreset = EqPreset.FLAT,
    val eqBandsMb: List<Int> = listOf(0, 0, 0, 0, 0),
    val bassBoostStrength: Int = 0, // 0..1000

    // 3. Listening - Lyrics
    val lyricsTextScale: Float = 1.0f, // 0.7..1.6
    val audioTranscription: Boolean = false,
    val lyricsBold: Boolean = true,
    val lyricsCentered: Boolean = false,
    val lyricsGlow: Boolean = true,
    val lyricsDimDistant: Boolean = true,
    val lyricsBlurDistant: Boolean = true,
    val lyricsWordWave: Boolean = true,
    val lyricsOffsetMs: Int = 0, // -2000..2000
    val lyricsTranslateLang: String = "off", // "off", "vi", "en"
    val lyricsSourceOrder: List<LyricSourceId> = LyricSourceId.entries,
    val disabledLyricsSources: Set<LyricSourceId> = emptySet(),

    // 4. Look & Feel - Themes & Appearance
    val dynamicColor: Boolean = true,
    val kawarpMesh: Boolean = true,
    val themePreset: ThemePreset = ThemePreset.KAWARP,
    val showQualityBadge: Boolean = true,
    val keepScreenOnLyrics: Boolean = true,

    // 5. Sources
    val sourceQobuzHiRes: Boolean = true,
    val sourceMonochrome: Boolean = true,
    val sourceNetease: Boolean = true,
    val sourceQqMusic: Boolean = true,
    val sourceJiosaavn: Boolean = true,

    // 6. Updates
    val autoCheckUpdates: Boolean = true,
    val autoInstallUpdates: Boolean = false
) {
    fun clamped(): AppSettings = copy(
        flowStage = flowStage.bounded(),
        parallelDownloads = parallelDownloads.coerceIn(2, 6),
        pinnedSource = if (qualityMode == AudioQualityMode.YTM_ONLY) null else pinnedSource?.takeIf {
            it != AudioSourceId.AUTO && it != AudioSourceId.YOUTUBE && it != AudioSourceId.OFFLINE
        },
        playbackSpeed = playbackSpeed.coerceIn(0.75f, 2.0f),
        crossfadeDurationSec = crossfadeDurationSec.coerceIn(1, 12),
        bassBoostStrength = bassBoostStrength.coerceIn(0, 1000),
        lyricsTextScale = lyricsTextScale.coerceIn(0.7f, 1.6f),
        lyricsOffsetMs = lyricsOffsetMs.coerceIn(-2000, 2000),
        lyricsSourceOrder = (lyricsSourceOrder.distinct() + LyricSourceId.entries).distinct(),
        eqBandsMb = if (eqBandsMb.size == 5) {
            eqBandsMb.map { it.coerceIn(-1200, 1200) }
        } else {
            listOf(0, 0, 0, 0, 0)
        }
    )

    companion object {
        private const val KEY = "app_settings_v1"
        private val json = Json {
            ignoreUnknownKeys = true
            isLenient = true
            encodeDefaults = true
        }

        fun load(prefs: SharedPreferences): AppSettings {
            val raw = prefs.getString(KEY, null) ?: return AppSettings()
            return runCatching { json.decodeFromString<AppSettings>(raw).clamped() }
                .getOrDefault(AppSettings())
        }

        fun save(prefs: SharedPreferences, settings: AppSettings) {
            runCatching {
                prefs.edit().putString(KEY, json.encodeToString(settings.clamped())).apply()
            }
        }
    }
}
