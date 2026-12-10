package com.ytmrs.lossless

import com.ytmrs.lossless.data.*
import com.ytmrs.lossless.player.PlayerViewModel
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.RequestBody.Companion.toRequestBody
import org.junit.Assert.*
import org.junit.Test
import java.io.File
import java.nio.file.Files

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
            lyricsBlurDistant = true,
            lyricsWordWave = true,
            sourceQobuzHiRes = true,
            eqEnabled = true,
            eqPreset = EqPreset.BASS_BOOST
        )
        val encoded = json.encodeToString(original)
        val decoded = json.decodeFromString<AppSettings>(encoded)
        assertEquals(original, decoded)
    }

    @Test
    fun spotifyStrictChunkParserPairsMapsAndPrioritizesSearchChunks() {
        val sampleJs = """
            var a={1:"xpui-home",2:"xpui-routes-search",99:"ignored-noise"};
            var b={1:"deadbeef",2:"af0afc44"};
        """.trimIndent()
        val urls = SpotifyEngine.parseStrictChunkUrls(sampleJs)
        assertEquals(2, urls.size)
        assertTrue(urls.first().endsWith("xpui-routes-search.af0afc44.js"))
        assertTrue(urls.any { it.endsWith("xpui-home.deadbeef.js") })
    }

    @Test
    fun losslessResolverMatchesSecretWithFeatAndMillisecondDuration() {
        assertEquals(260, LosslessMatching.normalizeDurationSec(259764))
        assertEquals(227, LosslessMatching.normalizeDurationSec(227))
        assertEquals("SECRET", LosslessMatching.stripFeaturing("SECRET (feat. Quang Hùng MasterD, CODYNAMVO)"))

        val target = TrackItem(
            id = "sp:123",
            title = "SECRET (feat. Quang Hùng MasterD, CODYNAMVO, CONGB & Wren Evans)",
            artist = "TINH HÀ \"SAY HI\"",
            durationSec = 227,
            spotify = true
        )
        val qScore = LosslessMatching.scoreMatch(target, "SECRET", "TINH HÀ \"SAY HI\"", 227)
        assertTrue("Expected high score for SECRET on Qobuz, got $qScore", qScore >= 0.85)
    }

    @Test
    fun lyricsEngineParsesWordSyncedYrcAndSynthesizesWords() {
        val yrc = """
            [1000,2000](1000,400,0)Hello (1400,600,0)world
            [8500,1500](8500,1500,0)Again
        """.trimIndent()
        val yrcLines = LyricsParser.parseYrc(yrc, 12_000L)
        // Instrumental break (> 5000ms) between 3000ms and 8500ms should be inserted
        assertEquals(3, yrcLines.size)
        assertEquals("Hello world", yrcLines[0].text)
        assertEquals(2, yrcLines[0].words.size)
        assertTrue(yrcLines[1].instrumental)
        assertEquals("Again", yrcLines[2].text)

        val synth = LyricsParser.synthesizeWords("Em ơi đừng khóc", 1000L, 4000L)
        assertEquals(4, synth.size)
        assertTrue(synth.first().startMs == 1000L)
        assertTrue(synth.last().startMs > synth.first().startMs)
    }

    @Test
    fun lyricsParserPreservesSpacesAndBgVocalsInUnisonTtml() {
        val ttml = """
            <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata">
              <body><div>
                <p begin="0:14.030" end="0:15.741" ttm:agent="v4"><span begin="0:14.030" end="0:14.253">Kể</span> <span begin="0:14.253" end="0:14.468">từ</span> <span begin="0:14.468" end="0:14.721">khi</span> <span begin="0:14.721" end="0:14.916">gặp</span> <span begin="0:14.916" end="0:15.519">em</span><span ttm:role="x-bg"><span begin="0:15.441" end="0:15.741">em</span></span></p>
              </div></body>
            </tt>
        """.trimIndent()
        val lines = LyricsParser.parseTtml(ttml, 280_000L)
        // Intro >= 3500ms creates instrumental marker at index 0, sung line at index 1
        assertEquals(2, lines.size)
        assertTrue(lines[0].instrumental)
        val line = lines[1]
        assertEquals("Kể từ khi gặp em", line.text)
        assertEquals("v4", line.agent)
        assertEquals(6, line.words.size)
        assertEquals(14030L, line.words[0].startMs)
        assertFalse(line.words[0].isBg)
        assertTrue(line.words.last().isBg)
        assertEquals("em", line.words.last().text)
    }

    @Test
    fun downloadManagerCancelRemovesPartFilesAndLeavesNoFinalFile() {
        val tempDir = Files.createTempDirectory("dl-cancel-test").toFile()
        try {
            val dm = DownloadManager(tempDir, OkHttpClient())
            val trackId = "sp:secret123"
            val partFile = File(tempDir, "sp_secret123.flac.part")
            partFile.writeBytes(ByteArray(8192) { 1 })
            assertTrue(partFile.exists())

            dm.cancel(trackId)

            assertFalse(partFile.exists())
            assertNull(dm.getLocalFile(trackId))
        } finally {
            tempDir.deleteRecursively()
        }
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

    @Test
    fun googleImeFixTargetsOnlyAccountsGoogleUrls() {
        assertTrue(LoginActivity.shouldInstallGoogleImeFix("https://accounts.google.com/v3/signin/challenge/pwd"))
        assertTrue(LoginActivity.shouldInstallGoogleImeFix("https://accounts.google.com/ServiceLogin?service=youtube"))
        assertFalse(LoginActivity.shouldInstallGoogleImeFix("https://accounts.spotify.com/login"))
        assertFalse(LoginActivity.shouldInstallGoogleImeFix("https://music.youtube.com/"))
        assertFalse(LoginActivity.shouldInstallGoogleImeFix(null))
    }

    @Test
    fun jsonSafeHelpersHandleJsonNullAndMismatchedTypes() {
        val json = Json { ignoreUnknownKeys = true; isLenient = true }
        val payload = json.parseToJsonElement(
            """
            {
              "avatarImage": null,
              "images": {"items": [null, {"sources": [{"url": null, "width": 300}]}]},
              "ownerV2": {"data": null},
              "yrc": null,
              "performer": null,
              "count": "not-an-int"
            }
            """.trimIndent()
        ).objOrNull!!

        assertNull(JsonNull.objOrNull)
        assertNull(JsonNull.arrOrNull)
        assertNull(JsonNull.primOrNull)
        assertNull(payload["avatarImage"]?.objOrNull)
        assertNull(payload["images"]?.objOrNull?.get("items")?.arrOrNull?.firstOrNull()?.objOrNull)
        assertNull(payload["images"]?.objOrNull?.get("items")?.arrOrNull?.getOrNull(1)?.objOrNull?.get("sources")?.arrOrNull?.firstOrNull()?.objOrNull?.get("url")?.primOrNull?.contentOrNull)
        assertNull(payload["ownerV2"]?.objOrNull?.get("data")?.objOrNull)
        assertNull(payload["yrc"]?.objOrNull)
        assertNull(payload["performer"]?.objOrNull)
        assertNull(payload["images"]?.primOrNull)
        assertNull(payload["count"]?.arrOrNull)
        assertNull(payload["count"]?.primOrNull?.intOrNull)
    }

    @Test
    fun mergeLikedTracksPrependsLocalDedupesAndExcludesUnliked() {
        val local = listOf(
            TrackItem(id = "yt:new1", title = "Local New", artist = "A"),
            TrackItem(id = "yt:dup", title = "Dup Local", artist = "B")
        )
        val remote = listOf(
            TrackItem(id = "yt:dup", title = "Dup Remote", artist = "B"),
            TrackItem(id = "yt:removed", title = "Removed", artist = "C"),
            TrackItem(id = "yt:keep", title = "Keep", artist = "D")
        )
        val merged = PlayerViewModel.mergeLikedTracks(remote, local, setOf("yt:removed"))
        assertEquals(listOf("yt:new1", "yt:dup", "yt:keep"), merged.map { it.id })
        assertEquals("Dup Local", merged[1].title)
    }

    @Test
    fun ytmThumbUpscalerUpgradesGoogleAndYtimgUrls() {
        assertEquals(
            "https://lh3.googleusercontent.com/abc=w720-h720-l90-rj",
            YtmEngine.upscaleThumb("https://lh3.googleusercontent.com/abc=w60-h60-l90-rj", 720)
        )
        assertEquals(
            "https://yt3.ggpht.com/abc=w720-h720-p-l90-rj",
            YtmEngine.upscaleThumb("https://yt3.ggpht.com/abc=s88-c-k-c0x00ffffff-no-rj", 720)
        )
        assertEquals(
            "https://lh3.googleusercontent.com/x=w720-h720-l90-rj",
            YtmEngine.upscaleThumb("https://lh3.googleusercontent.com/x=w1440-h600-p-l90-rj", 720)
        )
        assertEquals(
            "https://i.ytimg.com/vi/abc123/hqdefault.jpg",
            YtmEngine.upscaleThumb("https://i.ytimg.com/vi/abc123/mqdefault.jpg?sqp=-oaymwEW", 720)
        )
        assertEquals(
            "https://i.scdn.co/image/ab67616d0000b2731234",
            YtmEngine.upscaleThumb("https://i.scdn.co/image/ab67616d0000b2731234", 720)
        )
    }

    @Test
    fun jioSaavnDesEcbDecryptsAndBuildsFoldedVietnameseQueriesAndQqMusicSettings() {
        assertEquals(
            "https://aac.saavncdn.com/123/test_96.mp4",
            LosslessMatching.saavnDecryptUrl("iPPGVzyogeiPwpro65A0eUaQggN+8+J4mELBR5ZydMKU+KewMUhPxQ==")
        )
        assertNull(LosslessMatching.saavnDecryptUrl("   "))
        assertNull(LosslessMatching.saavnDecryptUrl("not-valid-base64!!!"))

        val vnTrack = TrackItem(id = "sp:xr", title = "xương rồng (intro)", artist = "Dangrangto, DONAL")
        val queries = LosslessMatching.buildQueries(vnTrack)
        assertTrue(queries.contains("xương rồng (intro) Dangrangto"))
        assertTrue(queries.contains("xuong rong intro dangrangto"))

        val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
        val legacyJson = """{"qualityMode":"AUTO_LOSSLESS","sourceQobuzHiRes":true}"""
        val decoded = json.decodeFromString<AppSettings>(legacyJson)
        assertTrue(decoded.sourceQqMusic)
        assertTrue(AudioSourceId.entries.contains(AudioSourceId.QQ_MUSIC))
    }

    @Test
    fun searchHistoryRecordsQueriesTracksAndDeletesIndividually() {
        val t1 = TrackItem(id = "sp:1", title = "SECRET", artist = "TINH HA")
        val t2 = TrackItem(id = "yt:2", title = "Exit Sign", artist = "HIEUTHUHAI")

        var entries = PlayerViewModel.recordSearchQuery(emptyList(), "secret")
        entries = PlayerViewModel.recordSearchTrack(entries, t1)
        entries = PlayerViewModel.recordSearchTrack(entries, t2)
        entries = PlayerViewModel.recordSearchQuery(entries, "SECRET")

        // Newest first; "SECRET" deduplicates older "secret", tracks stay distinct
        assertEquals(3, entries.size)
        assertEquals("SECRET", entries[0].query)
        assertEquals("yt:2", entries[1].track?.id)
        assertEquals("sp:1", entries[2].track?.id)

        // Delete a single track without disturbing query or other track
        val afterTrackRemove = PlayerViewModel.removeSearchEntry(entries, RecentSearchEntry(track = t1))
        assertEquals(2, afterTrackRemove.size)
        assertEquals("SECRET", afterTrackRemove[0].query)
        assertEquals("yt:2", afterTrackRemove[1].track?.id)

        // Delete query without disturbing remaining track
        val afterQueryRemove = PlayerViewModel.removeSearchEntry(afterTrackRemove, RecentSearchEntry(query = "secret"))
        assertEquals(1, afterQueryRemove.size)
        assertEquals("yt:2", afterQueryRemove[0].track?.id)
    }

    @Test
    fun autoMixPlannerHandlesBpmMatchHalfTimeFallbackSequentialAlbumAndRepeatOne() {
        val tail122 = com.ytmrs.lossless.player.BeatAnalysis(
            bpm = 122f,
            confidence = 0.75f,
            beatPhaseMs = 0,
            beatPeriodMs = 492,
            leadingSilenceMs = 0,
            trailingSilenceMs = 200,
            naturalFadeMs = 1000
        )
        val head126 = com.ytmrs.lossless.player.BeatAnalysis(
            bpm = 126f,
            confidence = 0.72f,
            beatPhaseMs = 140,
            beatPeriodMs = 476,
            leadingSilenceMs = 400,
            trailingSilenceMs = 0,
            naturalFadeMs = 0
        )
        val beatPlan = com.ytmrs.lossless.player.AutoMixPlanner.planAutoMix(
            mode = TransitionMode.AUTOMIX,
            crossfadeSecs = 6,
            repeatOne = false,
            sequentialAlbum = false,
            tailA = tail122,
            headB = head126,
            remainingAMs = 16_000L
        )
        assertEquals(com.ytmrs.lossless.player.MixPlanKind.BEAT_MATCH, beatPlan.kind)
        assertTrue(beatPlan.matched)
        assertEquals(616, beatPlan.entrySkipMs)
        assertEquals(122f / 126f, beatPlan.initialTempoRatio, 0.002f)

        // Half-time / double-time match: 140 -> 71 BPM => 70 / 71
        val tail140 = tail122.copy(bpm = 140f)
        val head71 = head126.copy(bpm = 71f, leadingSilenceMs = 250, beatPhaseMs = 80, beatPeriodMs = 845)
        val halfPlan = com.ytmrs.lossless.player.AutoMixPlanner.planAutoMix(
            mode = TransitionMode.AUTOMIX,
            crossfadeSecs = 6,
            repeatOne = false,
            sequentialAlbum = false,
            tailA = tail140,
            headB = head71,
            remainingAMs = 16_000L
        )
        assertEquals(com.ytmrs.lossless.player.MixPlanKind.BEAT_MATCH, halfPlan.kind)
        assertEquals(70f / 71f, halfPlan.initialTempoRatio, 0.002f)

        // Low confidence -> short equal-power fallback keeping musical intro intact
        val fallbackPlan = com.ytmrs.lossless.player.AutoMixPlanner.planAutoMix(
            mode = TransitionMode.AUTOMIX,
            crossfadeSecs = 6,
            repeatOne = false,
            sequentialAlbum = false,
            tailA = tail122,
            headB = head126.copy(confidence = 0.05f),
            remainingAMs = 16_000L
        )
        assertEquals(com.ytmrs.lossless.player.MixPlanKind.SHORT_EQUAL_POWER_FALLBACK, fallbackPlan.kind)
        assertFalse(fallbackPlan.matched)
        assertEquals(1.0f, fallbackPlan.initialTempoRatio, 0.001f)
        assertEquals(400, fallbackPlan.entrySkipMs)

        // Sequential album & Repeat One stay gapless
        assertEquals(
            com.ytmrs.lossless.player.MixPlanKind.GAPLESS_SEQUENTIAL_ALBUM,
            com.ytmrs.lossless.player.AutoMixPlanner.planAutoMix(
                TransitionMode.AUTOMIX, 6, repeatOne = false, sequentialAlbum = true, tail122, head126, 16_000L
            ).kind
        )
        assertEquals(
            com.ytmrs.lossless.player.MixPlanKind.GAPLESS_REPEAT_ONE,
            com.ytmrs.lossless.player.AutoMixPlanner.planAutoMix(
                TransitionMode.AUTOMIX, 6, repeatOne = true, sequentialAlbum = false, tail122, head126, 16_000L
            ).kind
        )

        // Overlap headroom & tempo glide curve
        val midGains = com.ytmrs.lossless.player.AutoMixPlanner.automixGains(0.5f)
        assertTrue(midGains.first + midGains.second < 1.25f)
        assertEquals(1.05f, com.ytmrs.lossless.player.AutoMixPlanner.automixTempoAt(0.3f, 1.05f), 0.001f)
        assertEquals(1.0f, com.ytmrs.lossless.player.AutoMixPlanner.automixTempoAt(1.0f, 1.05f), 0.001f)
    }

    @Test
    fun sequentialAlbumCheckAndTransitionModeMigration() {
        val a1 = TrackItem(id = "t1", title = "One", artist = "Artist", album = "Album X")
        val a2 = TrackItem(id = "t2", title = "Two", artist = "Artist", album = "Album X")
        assertTrue(com.ytmrs.lossless.player.AutoMixPlanner.isSequentialAlbumPair(a1, a2, shuffled = false))
        assertFalse(com.ytmrs.lossless.player.AutoMixPlanner.isSequentialAlbumPair(a1, a2, shuffled = true))

        val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
        val decoded = json.decodeFromString<AppSettings>("""{"qualityMode":"AUTO_LOSSLESS"}""")
        assertEquals(TransitionMode.AUTOMIX, decoded.transitionMode)
        assertEquals(5, decoded.crossfadeDurationSec)
    }

    @Test
    fun autoMixTokenGuardsWideTempoGapFallbackAndRemainingCap() {
        val tok = com.ytmrs.lossless.player.MixPrepareToken("songA", "songB", 7L)
        assertEquals(tok, com.ytmrs.lossless.player.MixPrepareToken("songA", "songB", 7L))
        assertNotEquals(tok, com.ytmrs.lossless.player.MixPrepareToken("songA", "songB", 8L))
        assertNotEquals(tok, com.ytmrs.lossless.player.MixPrepareToken("songA", "songC", 7L))

        val tail128 = com.ytmrs.lossless.player.BeatAnalysis(bpm = 128f, confidence = 0.8f, beatPeriodMs = 469)
        val head90 = com.ytmrs.lossless.player.BeatAnalysis(bpm = 90f, confidence = 0.8f, beatPeriodMs = 667, leadingSilenceMs = 200)
        // Tempo delta > 8% falls back cleanly to short equal-power blend without stretching pitch/tempo.
        val wide = com.ytmrs.lossless.player.AutoMixPlanner.planAutoMix(
            mode = TransitionMode.AUTOMIX,
            crossfadeSecs = 9,
            repeatOne = false,
            sequentialAlbum = false,
            tailA = tail128,
            headB = head90,
            remainingAMs = 2_400L
        )
        assertEquals(com.ytmrs.lossless.player.MixPlanKind.SHORT_EQUAL_POWER_FALLBACK, wide.kind)
        assertEquals(1.0f, wide.initialTempoRatio, 0.001f)
        assertTrue(wide.blendMs <= 2_400)

        // Tempo glide stays inside +/- 8% bounds across [0, 1].
        assertEquals(0.92f, com.ytmrs.lossless.player.AutoMixPlanner.automixTempoAt(0.2f, 0.80f), 0.001f)
        assertEquals(1.08f, com.ytmrs.lossless.player.AutoMixPlanner.automixTempoAt(0.2f, 1.25f), 0.001f)
    }
}
