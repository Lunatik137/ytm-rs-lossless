package com.ytmrs.lossless

import com.ytmrs.lossless.data.*
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.RequestBody.Companion.toRequestBody
import org.junit.Assert.*
import org.junit.Test

class CoreLogicTest {

    @Test
    fun appSettingsClampsOutOfRangeValues() {
        val raw = AppSettings(
            playbackSpeed = 5.0f,
            bassBoostStrength = 2500,
            lyricsTextScale = 0.2f,
            lyricsOffsetMs = -9000,
            eqBandsMb = listOf(-5000, 0, 5000)
        )
        val clamped = raw.clamped()
        assertEquals(2.0f, clamped.playbackSpeed, 0.001f)
        assertEquals(1000, clamped.bassBoostStrength)
        assertEquals(0.7f, clamped.lyricsTextScale, 0.001f)
        assertEquals(-2000, clamped.lyricsOffsetMs)
        assertEquals(listOf(0, 0, 0, 0, 0), clamped.eqBandsMb)
    }

    @Test
    fun appSettingsRoundTripsJson() {
        val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
        val original = AppSettings(
            qualityMode = AudioQualityMode.AUTO_LOSSLESS,
            dynamicColor = true,
            kawarpMesh = true,
            themePreset = ThemePreset.KAWARP,
            lyricsTranslateLang = "vi",
            eqEnabled = true,
            eqPreset = EqPreset.BASS_BOOST
        )
        val encoded = json.encodeToString(original)
        val decoded = json.decodeFromString<AppSettings>(encoded)
        assertEquals(original, decoded)
    }

    @Test
    fun resolvedAudioFormatsQualityBadgesCleanly() {
        val hiRes = ResolvedAudio(
            codec = "FLAC",
            lossless = true,
            bitDepth = 24,
            sampleRate = 48000,
            sourceLabel = "Monochrome FLAC"
        )
        assertEquals("FLAC 24b/48.0k", hiRes.qualityBadge())

        val hq = ResolvedAudio(
            codec = "MP3",
            lossless = false,
            bitrateKbps = 320,
            sourceLabel = "NetEase HQ"
        )
        assertEquals("MP3 320k", hq.qualityBadge())

        val offlineFlac = hiRes.copy(isLocal = true)
        assertEquals("FLAC 24b/48.0k · Offline", offlineFlac.qualityBadge())
    }

    @Test
    fun spotifyJsonBodyUsesExactApplicationJsonWithoutCharset() {
        val body = """{"client_data":{}}"""
            .toByteArray(Charsets.UTF_8)
            .toRequestBody("application/json".toMediaType())
        assertEquals("application/json", body.contentType()?.toString())
    }
}
