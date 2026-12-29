package com.ytmrs.lossless

import com.ytmrs.lossless.data.*
import com.ytmrs.lossless.player.AppUiState
import com.ytmrs.lossless.player.PlayerViewModel
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.ResponseBody.Companion.toResponseBody
import okhttp3.RequestBody.Companion.toRequestBody
import org.junit.Assert.*
import org.junit.Test
import com.ytmrs.lossless.player.withLearnedGrid
import kotlinx.coroutines.launch
import java.io.File
import java.nio.file.Files

class CoreLogicTest {
    @Test
    fun podcastHistoryAndQueuePreserveAccountAndSelectionOrder() {
        val a = SpotifyPodcastEpisode("a", "First")
        val b = SpotifyPodcastEpisode("b", "Second")
        val c = SpotifyPodcastEpisode("c", "Third")
        val feed = SpotifyPodcastFeed(episodes = listOf(a, b, c),
            sections = listOf(SpotifyPodcastSection("history", "Recently played", listOf("b","a","b"))))
        assertEquals(listOf(b, a), feed.accountHistory)
        val queue = PodcastPlaybackQueue(a)
        listOf(a, b, c, b).forEach { queue.enqueue(it) }
        assertEquals(listOf(b,c), queue.upcoming)
        queue.move(1,0)
        assertEquals(c, queue.take("c"))
        assertEquals(listOf(b), queue.upcoming)
    }

    @Test
    fun spotifySectionTranscriptUsesOuterTimeAndNextSentence() {
        val cues = PodcastTranscriptEngine.parseSpotifyTranscript("""{"data":{"transcript":{"section":[
            {"startMs":"1000","text":{"sentence":{"startMs":0,"text":"Một"}}},
            {"startMs":4200,"text":{"sentence":{"text":"Hai"}}}
        ]}}}""", 8000)
        assertEquals(listOf("Một", "Hai"), cues.map { it.text })
        assertEquals(listOf(1.0, 4.2), cues.map { it.start })
        assertEquals(listOf(4.2, 8.0), cues.map { it.end })
    }

    @Test
    fun mediaTapOpensCurrentPlayerWithoutChangingQueueOrNavigation() {
        val empty = AppUiState(tab = MainTab.SEARCH)
        assertSame(empty, empty.fromMediaSession())
        val items = listOf(TrackItem(id = "previous"), TrackItem(id = "current"))
        for (playing in listOf(false, true)) {
            val state = empty.copy(queue = items, queueIndex = 1, positionMs = 87000L,
                isPlaying = playing, sourceSheetOpen = true, detailTrack = items.first())
            val opened = state.fromMediaSession()
            assertEquals(state.copy(nowPlayingOpen = true, sourceSheetOpen = false, detailTrack = null), opened)
            assertEquals(opened, opened.fromMediaSession())
            assertEquals(MainTab.SEARCH, opened.copy(nowPlayingOpen = false).tab)
        }
    }

    @Test
    fun lateSeekKeepsFullOverlapOrShortensOnlyTheMissedTransition() {
        val planner = com.ytmrs.lossless.player.AutoMixPlanner
        val plan = com.ytmrs.lossless.player.AutoMixPlan(
            com.ytmrs.lossless.player.MixPlanKind.BEAT_MATCH, 4800, 80, 1.03f, 124f, true
        )
        assertSame(plan, planner.fitAfterSeek(plan, 8000))
        val late = planner.fitAfterSeek(plan, 2100)
        assertEquals(2100, late.blendMs)
        assertEquals(80, late.entrySkipMs)
        assertEquals(1f, late.initialTempoRatio, 0f)
        assertFalse(late.matched)
        assertEquals(0, planner.fitAfterSeek(plan, -5).blendMs)
        val cut = plan.copy(blendMs = 0, matched = false)
        assertSame(cut, planner.fitAfterSeek(cut, 5000))
    }

    @org.junit.Test
    fun playbackAndOfflineInterpolationHonorNonUniformKeyframePositions() {
        val base = com.ytmrs.lossless.player.AutoMixStrategies.buildStrategyTimeline(
            com.ytmrs.lossless.player.DjStrategy.BASS_HANDOFF, null, null
        ).copy(eligible = true)
        val first = base.sampledCurve.first().copy(tempoRatio = 1f)
        val last = base.sampledCurve.last().copy(tempoRatio = 1f)
        val knot = first.copy(normT = 0.25f, tempoRatio = 1.06f)
        val timeline = base.copy(sampledCurve = listOf(first, knot, last))
        val wire = Json { encodeDefaults = true }
        val encoded = wire.encodeToString(timeline)
        assertTrue(encoded.contains("\"strategy\":\"BASS_HANDOFF\""))
        assertTrue(encoded.contains("\"sampledCurve\":"))
        assertTrue(encoded.contains("\"stemA\":"))
        assertEquals(timeline, wire.decodeFromString<com.ytmrs.lossless.player.TransitionTimeline>(encoded))
        assertTrue(com.ytmrs.lossless.player.PlaybackAutomation.supports(timeline))
        val playback = com.ytmrs.lossless.player.PlaybackAutomation(timeline, 401, 48_000, 2)
        assertEquals(1.06f, playback.tempoAt(100), 0.000001f)
        assertEquals(1.04f, playback.tempoAt(200), 0.000001f)
        for (frame in 0L..400L) {
            assertEquals(
                com.ytmrs.lossless.player.AutoMixAutomation.evaluateKeyframeAt(timeline, frame / 400f).tempoRatio,
                playback.tempoAt(frame), 0.000001f
            )
        }
        assertFalse(com.ytmrs.lossless.player.PlaybackAutomation.supports(
            timeline.copy(sampledCurve = listOf(first, knot, knot, last))
        ))
        assertFalse(com.ytmrs.lossless.player.PlaybackAutomation.supports(
            timeline.copy(sampledCurve = listOf(first, knot.copy(gainA = Float.NaN), last))
        ))
    }
    @org.junit.Test
    fun wsolaDrainsAllUnityFramesAfterEndOfInput() {
        val channels = 2
        val frames = 5_321
        val input = FloatArray(frames * channels) { index ->
            (index % 89 - 44) / 100f
        }
        val output = FloatArray(input.size)
        val stretcher = com.ytmrs.lossless.player.WsolaTimeStretcher(44_100, channels)
        assertEquals(frames, stretcher.pushInput(input, 0, frames))

        var written = stretcher.pullOutput(output, 0, 256)
        assertTrue(written > 0)
        stretcher.finishInput()
        while (written < frames) {
            val produced = stretcher.pullOutput(output, written, minOf(256, frames - written))
            if (produced == 0) break
            written += produced
        }

        assertEquals(frames, written)
        assertEquals(0, stretcher.pullOutput(FloatArray(channels), 0, 1))
        for (index in input.indices) {
            assertEquals(input[index], output[index], 0.000001f)
        }
    }

    @Test
    fun validatesFlacStreamInfoBeforeReportingHiRes() {
        val header = ByteArray(42)
        "fLaC".toByteArray().copyInto(header)
        header[7] = 34
        val packed = (96000L shl 12) or (1 shl 9).toLong() or (23 shl 4).toLong()
        for (i in 0..3) header[18 + i] = (packed shr (24 - 8 * i)).toByte()
        assertEquals(FlacFormat(96000, 2, 24), flacStreamInfo(header))
        assertNull(flacStreamInfo(header.copyOf(21)))
        header[4] = 4
        assertNull(flacStreamInfo(header))
    }

    @Test
    fun streamCacheRespectsEarlierCdnSignatureDeadlines() {
        val now = java.time.Instant.parse("2025-01-01T12:00:00Z").toEpochMilli()
        val host = "https://example.test/song.flac"
        assertEquals(now + 600000, streamCacheDeadline(host, now))
        assertEquals(now + 60000, streamCacheDeadline(host + "?Expires=" + (now / 1000 + 120), now))
        assertEquals(now + 30000, streamCacheDeadline(host + "?X-Amz-Date=20250101T120000Z&X-Amz-Expires=90", now))
        assertEquals(now, streamCacheDeadline(host + "?X-Goog-Expires=90", now))
    }

    @Test
    fun sharedPcmMixHasFrameExactBoundariesAcrossBufferPartitions() {
        val a = FloatArray(24) { .8f }
        val b = FloatArray(24) { -.8f }
        val full = FloatArray(24)
        com.ytmrs.lossless.player.FrameMixKernel(48000, 2, 3, 7, true).mix(a, b, full, 12)
        val split = com.ytmrs.lossless.player.FrameMixKernel(48000, 2, 3, 7, true)
        val first = FloatArray(10)
        val second = FloatArray(14)
        split.mix(a.copyOfRange(0, 10), b.copyOfRange(0, 10), first, 5)
        split.mix(a.copyOfRange(10, 24), b.copyOfRange(10, 24), second, 7)
        assertArrayEquals(full, first + second, 0f)
        assertEquals(.8f, full[6], 0f)
        assertTrue(full[8] < .8f)
        assertEquals(-.8f, full[18], 0f)
        assertTrue(full.all { kotlin.math.abs(it) <= 1f })
    }

    @Test
    fun similarRadioCombinesPoolsAndAvoidsConsecutiveArtists() {
        val seed = TrackItem(id = "seed", title = "Song", artist = "Artist A")
        val a = TrackItem(id = "a1", title = "First", artist = "Artist A")
        val b = TrackItem(id = "b1", title = "Second", artist = "Artist B")
        val moreA = TrackItem(id = "a2", title = "Third", artist = "Artist A")
        val mixed = interleaveRadioPools(seed, listOf(
            listOf(seed.copy(id = "duplicate-seed"), a, moreA),
            listOf(b, a.copy(id = "duplicate-track"))
        ), limit = 30)
        assertEquals(listOf("a1", "b1", "a2"), mixed.map { it.id })
    }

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
    fun recordingMatchRejectsLookalikeTracks() {
        val original = TrackItem(id = "sp:original", title = "Vết Mưa", artist = "Vũ Cát Tường",
            durationSec = 264, spotify = true, isrc = "VNA0R2600001")
        assertEquals(0.0, LosslessMatching.scoreMatch(original, "Vết Mưa", "Vũ Khác", 264), 0.0)
        assertEquals(0.0, LosslessMatching.scoreMatch(original, "Vết Mưa (Live)", "Vũ Cát Tường", 264), 0.0)
        assertEquals(0.0, LosslessMatching.scoreMatch(original, "Vết Mưa", "Vũ Cát Tường", 241), 0.0)
        assertEquals(0.0, LosslessMatching.scoreMatch(original, "Vết Mưa", "Vũ Cát Tường", 264, "VNA0R2600002"), 0.0)
        assertTrue(LosslessMatching.scoreMatch(original, "Vũ Cát Tường - Vet Mua (Official Music Video)", "Vũ Cát Tường - Topic", 264) > 0.9)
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
    fun learnedBeatGridKeepsBeatConfidenceIndependentOfMeter() {
        val logits = FloatArray(100) { -5f }
        for (at in listOf(7, 8, 30, 55, 80)) logits[at] = 3f
        val downbeat = FloatArray(100) { -5f }.also { it[29] = 5f }
        val grid = com.ytmrs.lossless.player.BeatThisRuntime.postprocess(logits, downbeat)
        assertEquals(listOf(150f, 600f, 1100f, 1600f), grid.beats)
        assertEquals(listOf(600f), grid.downbeats)
        val stable = com.ytmrs.lossless.player.BeatThisRuntime.Grid((0..16).map { 100f + it * 500 }, listOf(100f))
        val learned = com.ytmrs.lossless.player.BeatAnalysis().withLearnedGrid(stable, false)
        assertEquals(120f, learned.bpm ?: 0f, 0.001f)
        assertEquals(100, learned.beatPhaseMs)
        assertTrue(learned.confidence >= 0.65f)
        assertEquals(0f, learned.rhythm?.downbeatConfidence ?: -1f, 0f)
        assertEquals(null, learned.rhythm?.meter)
        val planner = com.ytmrs.lossless.player.AutoMixPlanner
        assertTrue(planner.beatEligibility(learned, learned).eligible)
        assertEquals("missing_outgoing_meter", planner.phraseRejection(learned, learned, 16000, 8000))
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

        val fixed = com.ytmrs.lossless.player.AutoMixPlanner.planAutoMix(
            TransitionMode.AUTOMIX, 6, false, false, tail122.copy(endRmsDb = -20f),
            head126.copy(startRmsDb = -21f), 16_000L, allowBeatSync = false
        )
        assertEquals(com.ytmrs.lossless.player.MixPlanKind.CROSSFADE, fixed.kind)
        assertEquals(4000, fixed.blendMs)
        assertEquals(0, fixed.entrySkipMs)
        val planner = com.ytmrs.lossless.player.AutoMixPlanner
        val level = planner.playbackLevel(true)
        assertEquals(level to 0f, planner.playbackGains(fixed, 0f, true))
        assertEquals(0f to level, planner.playbackGains(fixed, 1f, true))
        for (step in 0..100) {
            val (outgoing, incoming) = planner.playbackGains(fixed, step / 100f, true)
            assertTrue(outgoing + incoming <= level + 0.000001f)
        }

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
        assertEquals(1.03f, com.ytmrs.lossless.player.AutoMixPlanner.automixTempoAt(0.3f, 1.03f), 0.001f)
        assertEquals(1.0f, com.ytmrs.lossless.player.AutoMixPlanner.automixTempoAt(1.0f, 1.03f), 0.001f)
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
    fun smartQueuePreservesLockedAndUnmeasuredOccurrences() {
        fun edges(bpm: Float) = com.ytmrs.lossless.player.BeatAnalysis(bpm = bpm, confidence = 1f).let {
            com.ytmrs.lossless.player.TrackEdges(it, it)
        }
        val input = listOf(edges(120f), edges(95f), edges(120f), null, edges(95f), edges(120f))
        val order = com.ytmrs.lossless.player.SmartQueue.order(input, setOf(4))
        assertEquals(input.indices.toList(), order.sorted())
        assertEquals(0, order[0])
        assertEquals(3, order[3])
        assertEquals(4, order[4])
        assertEquals(120f, input[order[1]]!!.head.bpm!!, 0f)
        assertEquals(listOf(0, 1, 2), com.ytmrs.lossless.player.SmartQueue.order(List(3) { null }, emptySet()))
    }

    @Test
    fun localKeySeparatesMajorTriadsFromSilence() {
        val bank = com.ytmrs.lossless.player.Tonality(48000)
        repeat(96000) { frame ->
            val phase = 2 * Math.PI * frame / 48000
            bank.sample(((kotlin.math.sin(261.63 * phase) + kotlin.math.sin(329.63 * phase) +
                kotlin.math.sin(392.0 * phase)) / 3).toFloat())
        }
        val key = requireNotNull(bank.estimate())
        assertEquals(0, key.root)
        assertFalse(key.minor)
        assertNull(com.ytmrs.lossless.player.Tonality(48000).estimate())
    }

    @Test
    fun accentedTripleMeterHasDownbeatsAndUnaccentedPulseIsAmbiguous() {
        val strong = FloatArray(2400)
        val even = FloatArray(2400)
        for (beat in 0 until 48) {
            strong[beat * 50] = if (beat % 3 == 0) 8f else 1f
            even[beat * 50] = 1f
        }
        val levels = FloatArray(2400) { -20f }
        val rhythm = com.ytmrs.lossless.player.measureRhythm(levels, strong, 10, 500f, 0)
        assertEquals(3, rhythm.meter)
        assertEquals(listOf(0, 1500, 3000), rhythm.downbeatsMs.take(3))
        assertNull(com.ytmrs.lossless.player.measureRhythm(levels, even, 10, 500f, 0).meter)
    }

    @Test
    fun subBinPulseGridPreservesPhaseThroughSixteenSeconds() {
        for (bpm in listOf(120, 124)) {
            val period = 60000.0 / bpm
            val flux = FloatArray(1600)
            for (beat in 0..35) {
                val bin = Math.round((170 + beat * period) / 10).toInt()
                if (bin in flux.indices) flux[bin] = 1f
            }
            val result = com.ytmrs.lossless.player.AutoMixPlanner.estimateBpmWithConfidence(flux, 10)
            val measuredPeriod = 60000.0 / requireNotNull(result.bpm)
            for (beat in 0..31) {
                val error = kotlin.math.abs(result.beatPhaseMs + beat * measuredPeriod - (170 + beat * period))
                assertTrue("tempo=$bpm beat=$beat errorMs=$error", error < 20)
            }
        }
    }

    @Test
    fun autoMixTokenGuardsWideTempoGapFallbackAndRemainingCap() {
        val tok = com.ytmrs.lossless.player.MixPrepareToken("songA", "songB", 7L)
        assertEquals(tok, com.ytmrs.lossless.player.MixPrepareToken("songA", "songB", 7L))
        assertNotEquals(tok, com.ytmrs.lossless.player.MixPrepareToken("songA", "songB", 8L))
        assertNotEquals(tok, com.ytmrs.lossless.player.MixPrepareToken("songA", "songC", 7L))

        val tail128 = com.ytmrs.lossless.player.BeatAnalysis(bpm = 128f, confidence = 0.8f, beatPeriodMs = 469)
        val head90 = com.ytmrs.lossless.player.BeatAnalysis(bpm = 90f, confidence = 0.8f, beatPeriodMs = 667, leadingSilenceMs = 200)
        // Tempo delta > 4% falls back cleanly to short equal-power blend without stretching pitch/tempo.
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

        // Tempo glide stays inside +/- 4% bounds across [0, 1].
        assertEquals(0.96f, com.ytmrs.lossless.player.AutoMixPlanner.automixTempoAt(0.2f, 0.80f), 0.001f)
        assertEquals(1.04f, com.ytmrs.lossless.player.AutoMixPlanner.automixTempoAt(0.2f, 1.25f), 0.001f)
    }

    @Test
    fun pcmRingBufferHandlesWrapAroundBackpressureAndEos() {
        val ring = com.ytmrs.lossless.player.PcmRingBuffer(1024, 2)
        assertEquals(1024, ring.capacityFrames)
        val first = FloatArray(700 * 2) { i -> (i / 2).toFloat() }
        assertEquals(700, ring.write(first, 0, 700))
        val out = FloatArray(500 * 2)
        assertEquals(500, ring.read(out, 0, 500))
        assertEquals(0f, out[0], 0f)
        assertEquals(499f, out[499 * 2], 0f)

        // Write past wrap boundary without overflowing capacity (200 remaining + 824 free = 824 max).
        val second = FloatArray(900 * 2) { i -> 1000f + (i / 2) }
        assertEquals(824, ring.write(second, 0, 900))
        assertEquals(0, ring.availableToWrite())
        ring.markEos()
        assertTrue(ring.isEos())

        val tail = FloatArray(1024 * 2)
        assertEquals(1024, ring.read(tail, 0, 1024))
        assertEquals(500f, tail[0], 0f)
        assertEquals(1000f + 823f, tail[1023 * 2], 0f)
    }

    @Test
    fun polyphaseResamplerPreservesRateRatiosAndSmoothContinuity() {
        for ((inRate, outRate) in listOf(44_100 to 48_000, 44_100 to 96_000, 96_000 to 192_000)) {
            val res = com.ytmrs.lossless.player.PolyphaseResampler(inRate, outRate, 2)
            val totalIn = inRate / 2 // 0.5 s sine
            val input = FloatArray(totalIn * 2) { i ->
                val f = i / 2
                (0.5 * kotlin.math.sin(2.0 * Math.PI * 440.0 * f / inRate)).toFloat()
            }
            val out = FloatArray(((totalIn.toLong() * outRate) / inRate + 128).toInt() * 2)
            var inPos = 0
            var outPos = 0
            while (inPos < totalIn) {
                val n = minOf(1024, totalIn - inPos)
                res.pushInput(input, inPos, n)
                inPos += n
                while (res.availableOutputFrames() > 0) {
                    outPos += res.pullOutput(out, outPos, res.availableOutputFrames())
                }
            }
            val expectedOut = (totalIn.toDouble() * outRate) / inRate
            assertTrue("in=$inRate out=$outRate got=$outPos exp=$expectedOut",
                kotlin.math.abs(outPos - expectedOut) <= 64.0)
            var maxJump = 0f
            for (f in 1 until outPos) {
                maxJump = maxOf(maxJump, kotlin.math.abs(out[f * 2] - out[(f - 1) * 2]))
            }
            assertTrue("Smooth resampled output ($inRate->$outRate): maxJump=$maxJump", maxJump < 0.08f)
        }
    }

    @Test
    fun wsolaTimeStretcherLocksTempoAndDynamicEqLimitsCorrelatedSines() {
        val rate = 48_000
        val frames = rate * 4
        val pcmA = FloatArray(frames * 2)
        val pcmB = FloatArray(frames * 2)
        for (f in 0 until frames) {
            val s = (0.7 * kotlin.math.sin(2.0 * Math.PI * 440.0 * f / rate) +
                0.4 * kotlin.math.sin(2.0 * Math.PI * 1000.0 * f / rate)).toFloat() * 1.41f // +3 dB hot correlated
            pcmA[f * 2] = s; pcmA[f * 2 + 1] = s
            pcmB[f * 2] = s; pcmB[f * 2 + 1] = s
        }
        val plan = com.ytmrs.lossless.player.AutoMixPlan(
            kind = com.ytmrs.lossless.player.MixPlanKind.BEAT_MATCH,
            blendMs = 2000,
            entrySkipMs = 0,
            initialTempoRatio = 0.9677419f,
            effectiveBBpm = 120f,
            matched = true
        )
        val mixed = com.ytmrs.lossless.player.SharedPcmMixerEngine.renderOffline(
            pcmA = pcmA, rateA = rate, pcmB = pcmB, rateB = rate, plan = plan,
            outputRate = rate, contextFrames = rate / 2, protectHeadroom = true,
            bassSwap = true, filterSweep = true, vocalDuckDb = -2.5f
        )
        assertTrue(mixed.size >= rate * 2)
        var maxAbs = 0f
        var maxJump = 0f
        for (i in mixed.indices) {
            val a = kotlin.math.abs(mixed[i])
            if (a > maxAbs) maxAbs = a
            if (i >= 2) maxJump = maxOf(maxJump, kotlin.math.abs(mixed[i] - mixed[i - 2]))
        }
        assertTrue("Limiter must enforce -1 dBTP ceiling (0.895): maxAbs=$maxAbs", maxAbs <= 0.895f)
        assertTrue("Continuous overlap output without click: maxJump=$maxJump", maxJump < 0.25f)
    }

    @Test
    fun lowDownbeatConfidenceNeverBlocksBeatMatchAndHalfTimeNormalizes() {
        // 200 BPM (>190) half-time normalizes to 100 BPM; strong beat probs + weak/ambiguous downbeats.
        val beats = (0 until 24).map { it * 300f } // 200 BPM
        val grid = com.ytmrs.lossless.player.BeatThisRuntime.Grid(
            beats = beats,
            downbeats = listOf(0f, 2400f),
            beatProbs = List(beats.size) { 0.95f },
            downbeatProbs = List(beats.size) { 0.12f }
        )
        val base = com.ytmrs.lossless.player.BeatAnalysis(
            startRmsDb = -14f, endRmsDb = -14f, lowEnergyRatio = 0.4f, midEnergyRatio = 0.4f, highEnergyRatio = 0.2f
        )
        val enriched = base.withLearnedGrid(grid, isTail = false, levelsDb = FloatArray(900) { -14f })
        assertEquals(100f, requireNotNull(enriched.bpm), 0.1f)
        assertTrue("Beat confidence stays strong: ${enriched.confidence}", enriched.confidence >= 0.65f)
        val elig = com.ytmrs.lossless.player.AutoMixPlanner.beatEligibility(enriched, enriched)
        assertTrue("Low downbeat confidence must NOT block BEAT_MATCH", elig.eligible)

        // Phrase mix must still reject when downbeat/meter/phrase confidence is insufficient.
        val headWithUnclearMeter = enriched.copy()
        val plan = com.ytmrs.lossless.player.AutoMixPlanner.planAutoMix(
            mode = TransitionMode.AUTOMIX, crossfadeSecs = 5, repeatOne = false, sequentialAlbum = false,
            tailA = enriched, headB = headWithUnclearMeter, remainingAMs = 16_000L
        )
        assertEquals(com.ytmrs.lossless.player.MixPlanKind.BEAT_MATCH, plan.kind)

        // Direct Viterbi test on clear 3/4 pattern picks meter = 3.
        val b34 = (0 until 18).map { it * 500f }
        val db34 = (0 until 18).map { i -> if (i % 3 == 0) 0.92f else 0.04f }
        val decoded34 = com.ytmrs.lossless.player.decodeViterbiBars(b34, List(18) { 0.95f }, db34)
        assertEquals(3, decoded34.meter)
        assertTrue(decoded34.downbeatConfidence >= 0.45f)
    }

    @Test
    fun generalizedFallbackSelectorBalancesFixedCrossfadeAndAdaptiveWithoutHardcodedIds() {
        // Similar hot edges + clean match -> FIXED 4s CROSSFADE is a valid Beat-free candidate
        val hotA = com.ytmrs.lossless.player.BeatAnalysis(
            bpm = 135f, confidence = 0.35f, endRmsDb = -12f, startRmsDb = -12f,
            vocalActivityMean = 0.10f, lowEnergyRatio = 0.4f, midEnergyRatio = 0.4f, highEnergyRatio = 0.2f
        )
        val hotB = hotA.copy(bpm = 92f)
        val denseChoice = com.ytmrs.lossless.player.AutoMixPlanner.planAutoMix(
            TransitionMode.AUTOMIX, 5, false, false, hotA, hotB, 16_000L
        )
        assertEquals(com.ytmrs.lossless.player.MixPlanKind.CROSSFADE, denseChoice.kind)
        assertEquals(4000, denseChoice.blendMs)

        // Large energy jump + sparse tail prefers ADAPTIVE_FADE / SHORT_EQUAL_POWER_FALLBACK
        val sparseB = hotB.copy(startRmsDb = -34f)
        val mismatched = com.ytmrs.lossless.player.AutoMixPlanner.planAutoMix(
            TransitionMode.AUTOMIX, 5, false, false, hotA, sparseB, 16_000L
        )
        assertTrue(mismatched.kind == com.ytmrs.lossless.player.MixPlanKind.ADAPTIVE_FADE ||
            mismatched.kind == com.ytmrs.lossless.player.MixPlanKind.SHORT_EQUAL_POWER_FALLBACK)

        // Loudness trims bounded within +-3.5 dB and vocal ducking bounded in [-3.5, 0].
        val (outTrim, inTrim) = com.ytmrs.lossless.player.AutoMixPlanner.loudnessMatchTrims(-8f, -20f)
        assertTrue(outTrim < 1.0f && inTrim > 1.0f && inTrim <= 1.50f)
        val duck = com.ytmrs.lossless.player.AutoMixPlanner.vocalDuckDb(
            hotA.copy(vocalActivityMean = 0.85f), hotB.copy(vocalActivityMean = 0.75f)
        )
        assertTrue(duck in -3.5f..-0.5f)
    }

    @Test
    fun queueAwareSessionPlayerForwardsDefaultPlaybackCallbacksAndActions() {
        val registered = mutableListOf<androidx.media3.common.Player.Listener>()
        val looperField = android.os.Looper::class.java
        // Dynamic proxy implementing ExoPlayer avoids Robolectric Looper requirement for listener dispatch check.
        val deck = java.lang.reflect.Proxy.newProxyInstance(
            androidx.media3.exoplayer.ExoPlayer::class.java.classLoader,
            arrayOf(androidx.media3.exoplayer.ExoPlayer::class.java)
        ) { _, method, args ->
            when (method.name) {
                "addListener" -> { registered.add(args!![0] as androidx.media3.common.Player.Listener); null }
                "removeListener" -> { registered.remove(args!![0] as androidx.media3.common.Player.Listener); null }
                "getAvailableCommands" -> androidx.media3.common.Player.Commands.Builder().add(androidx.media3.common.Player.COMMAND_PLAY_PAUSE).build()
                "getApplicationLooper" -> null
                "getPlaybackState" -> androidx.media3.common.Player.STATE_READY
                "isPlaying" -> true
                "getPlayWhenReady" -> true
                else -> when (method.returnType) {
                    java.lang.Boolean.TYPE -> false
                    java.lang.Integer.TYPE -> 0
                    java.lang.Long.TYPE -> 0L
                    java.lang.Float.TYPE -> 0f
                    else -> null
                }
            }
        } as androidx.media3.exoplayer.ExoPlayer

        val wrapper = com.ytmrs.lossless.player.AutoMixDeckBridge.QueueAwareSessionPlayer(deck, { true }, { true })
        var seenState = -1
        var seenPlaying = false
        var seenCmdCallbacks = 0

        wrapper.addListener(object : androidx.media3.common.Player.Listener {
            override fun onPlaybackStateChanged(playbackState: Int) { seenState = playbackState }
            override fun onIsPlayingChanged(isPlaying: Boolean) { seenPlaying = isPlaying }
            override fun onAvailableCommandsChanged(availableCommands: androidx.media3.common.Player.Commands) {
                seenCmdCallbacks++
            }
        })

        registered.toList().forEach {
            it.onPlaybackStateChanged(androidx.media3.common.Player.STATE_READY)
            it.onIsPlayingChanged(true)
        }
        assertEquals(androidx.media3.common.Player.STATE_READY, seenState)
        assertTrue(seenPlaying)
        assertEquals(0, seenCmdCallbacks)
        assertTrue(wrapper.hasNextMediaItem())
        assertTrue(wrapper.hasPreviousMediaItem())
        assertEquals(1, wrapper.nextMediaItemIndex)
        assertEquals(0, wrapper.previousMediaItemIndex)
    }

    @Test
    fun sharedMixerSchedulesOverlapInOutputFramesAtEveryUserSpeed() {
        val speeds = listOf(0.75f, 1f, 1.25f, 1.5f, 2f)
        val expected = listOf(384_000L, 288_000L, 230_400L, 192_000L, 144_000L)
        assertEquals(expected, speeds.map { com.ytmrs.lossless.player.SharedPcmMixerEngine.overlapOutputFrames(6_000, 48_000, it) })
    }

    @Test
    fun timeStretcherHonorsUserSpeedOutsideBeatMatchRange() {
        val input = FloatArray(48_000 * 2) { kotlin.math.sin(it / 10.0).toFloat() }
        val output = FloatArray(1024)
        fun outputFrames(speed: Float): Int {
            val stretch = com.ytmrs.lossless.player.WsolaTimeStretcher(48_000)
            stretch.setTempoRatio(speed)
            var offset = 0
            var produced = 0
            while (offset < 48_000) {
                val accepted = stretch.pushInput(input, offset, minOf(1024, 48_000 - offset))
                offset += accepted
                val frames = stretch.pullOutput(output, 0, 512)
                produced += frames
                assertTrue(accepted > 0 || frames > 0)
            }
            while (true) {
                val frames = stretch.pullOutput(output, 0, 512)
                if (frames == 0) break
                produced += frames
            }
            return produced
        }
        for (speed in listOf(0.75f, 1f, 1.25f, 1.5f, 2f)) {
            // WSOLA needs lookahead at EOF. This test verifies the steady ratio,
            // with up to one input window and one generated hop left pending.
            val expected = 48_000 / speed
            assertTrue("$speed produced an unexpected duration", kotlin.math.abs(outputFrames(speed) - expected) < 5_000)
        }
    }

    @Test
    fun phraseSearchPrefersADownbeatWithLessVocalOverlap() {
        val evidence = com.ytmrs.lossless.player.RhythmEvidence(
            observedBeatsMs = emptyList(), localTempoBpm = emptyList(), driftPercent = null,
            meter = 4, meterConfidence = 0.9f, downbeatsMs = emptyList(),
            sectionChangesMs = emptyList(), sectionRisesMs = emptyList(),
            downbeatConfidence = 0.9f, phraseConfidence = 0.9f
        )
        val a = com.ytmrs.lossless.player.BeatAnalysis(
            bpm = 120f, confidence = 0.9f, beatPeriodMs = 500, sliceStartMs = 100_000L,
            rhythm = evidence.copy(downbeatsMs = listOf(0, 8000), sectionChangesMs = listOf(60, 8070)),
            vocalActivityProfile = List(32) { if (it < 16) 0.9f else 0f }
        )
        val b = com.ytmrs.lossless.player.BeatAnalysis(
            bpm = 120f, confidence = 0.9f, beatPeriodMs = 500,
            rhythm = evidence.copy(downbeatsMs = listOf(0, 4000), sectionRisesMs = listOf(4000)),
            vocalActivityProfile = List(32) { 0.8f }
        )
        val planner = com.ytmrs.lossless.player.AutoMixPlanner
        val plan = planner.planAutoMix(com.ytmrs.lossless.data.TransitionMode.AUTOMIX, 5,
            false, false, a, b, 116_000L)
        assertEquals(com.ytmrs.lossless.player.MixPlanKind.PHRASE_MIX, plan.kind)
        assertEquals(8000, plan.blendMs)
        assertEquals(0, plan.entrySkipMs)
        assertEquals("outgoing_end_before_analysis_slice", planner.phraseRejection(a, b, 16_000L, 8000))
    }

    @Test
    fun footeSsmPhraseMixSupports34And44WhileRejectingCrossMeter() {
        fun makeGrid(beatsCount: Int, meter: Int, lowA: Float, lowB: Float): com.ytmrs.lossless.player.BeatAnalysis {
            val beats = (0 until beatsCount).map { it * 500f }
            val dbs = (0 until beatsCount).filter { it % meter == 0 }.map { it * 500f }
            val steps = beatsCount
            val feats = FloatArray(steps * 16)
            for (s in 0 until steps) {
                val secB = s >= steps / 2
                val base = s * 16
                if (secB) { feats[base + 7] = 1f; feats[base + 11] = 0.8f } else { feats[base + 0] = 1f; feats[base + 4] = 0.8f }
                val l = if (secB) lowB else lowA
                feats[base + 12] = l; feats[base + 13] = 0.45f; feats[base + 14] = 0.55f - l; feats[base + 15] = -14f
            }
            val grid = com.ytmrs.lossless.player.BeatThisRuntime.Grid(
                beats = beats,
                downbeats = dbs,
                beatProbs = List(beats.size) { 0.95f },
                downbeatProbs = List(beats.size) { i -> if (i % meter == 0) 0.92f else 0.05f }
            )
            return com.ytmrs.lossless.player.BeatAnalysis(
                startRmsDb = -14f, endRmsDb = -14f, structuralFeatures = feats, structuralStepMs = 500
            ).withLearnedGrid(grid, false)
        }

        val tail34 = makeGrid(24, 3, 0.20f, 0.40f)
        val head34 = makeGrid(24, 3, 0.18f, 0.42f)
        assertEquals(3, tail34.rhythm?.meter)
        assertTrue((tail34.rhythm?.phraseConfidence ?: 0f) >= 0.40f)
        val phrasePlan = com.ytmrs.lossless.player.AutoMixPlanner.planAutoMix(
            TransitionMode.AUTOMIX, 5, false, false, tail34, head34, 12_000L, 8000
        )
        assertEquals(com.ytmrs.lossless.player.MixPlanKind.PHRASE_MIX, phrasePlan.kind)
        assertEquals(6000, phrasePlan.blendMs) // 4 bars of 3/4 @ 120 BPM = 6000 ms

        val head44 = makeGrid(24, 4, 0.18f, 0.42f)
        assertEquals("meter_mismatch", com.ytmrs.lossless.player.AutoMixPlanner.phraseRejection(tail34, head44, 12_000L, 8000))
    }

    @Test
    fun echoOutStaysBounded() {
        val sr = 48_000
        val pcm = FloatArray(sr * 6 * 2) { i -> (0.65 * kotlin.math.sin(2.0 * Math.PI * 440.0 * (i / 2) / sr)).toFloat() }
        val plan = com.ytmrs.lossless.player.AutoMixPlan(
            com.ytmrs.lossless.player.MixPlanKind.ADAPTIVE_FADE, 3000, 0, 1f, 120f, false
        )
        val rendered = com.ytmrs.lossless.player.SharedPcmMixerEngine.renderOffline(
            pcm, sr, pcm, sr, plan, sr, sr, true, true, true, -2f, 1f, 1f, true
        )
        assertTrue(rendered.all { it.isFinite() })
        val peak = rendered.maxOf { kotlin.math.abs(it) }
        assertTrue("EchoOut peak exceeded -1 dBTP: $peak", peak <= 0.896f)
    }

    @Test
    fun smartQueue5JourneysStudioPresetsAndStabilityTelemetryWork() {
        fun mkEdge(rms: Float, artist: String) = com.ytmrs.lossless.player.TrackEdges(
            head = com.ytmrs.lossless.player.BeatAnalysis(bpm = 120f, confidence = 0.9f, startRmsDb = rms, endRmsDb = rms),
            tail = com.ytmrs.lossless.player.BeatAnalysis(bpm = 120f, confidence = 0.9f, startRmsDb = rms, endRmsDb = rms),
            durationMs = 180_000L, artist = artist, genre = "House", album = artist
        )
        val list = listOf(mkEdge(-12f, "A"), mkEdge(-22f, "B"), mkEdge(-10f, "C"), mkEdge(-18f, "D"))
        for (journey in com.ytmrs.lossless.player.EnergyJourney.entries) {
            val ord = com.ytmrs.lossless.player.SmartQueue.order(list, setOf(0, 3), journey)
            assertEquals(list.size, ord.size)
            assertEquals(0, ord[0])
            assertEquals(3, ord[3])
        }

        val cfg = com.ytmrs.lossless.player.StudioMixConfig()
        val autoPlan = com.ytmrs.lossless.player.AutoMixPlan(
            com.ytmrs.lossless.player.MixPlanKind.BEAT_MATCH, 6000, 200, 0.99f, 120f, true
        )
        for (preset in com.ytmrs.lossless.player.StudioPreset.entries) {
            val p = cfg.appliedPreset(preset, autoPlan)
            val roundtrip = com.ytmrs.lossless.player.StudioMixConfig.deserialize(p.serialize())
            assertEquals(p, roundtrip)
        }
        val legacy = com.ytmrs.lossless.player.StudioMixConfig.deserialize("4200,350")
        assertEquals(4200, legacy?.overlapMs)
        assertEquals(350, legacy?.cueInMs)

        val engine = com.ytmrs.lossless.player.SharedPcmMixerEngine()
        val snap = engine.stabilityTelemetry()
        assertEquals(0, snap.ringStarvationDeckA)
        assertEquals(0, snap.dspDeadlineMisses)
        assertEquals(0, snap.audioTrackUnderruns)
        engine.resetTelemetry()
        assertEquals(0L, engine.stabilityTelemetry().totalBlocksRendered)
    }

    @Test
    fun postSwapRecoveryAndMediaIdGuardPreventDoubleSkip() {
        val engine = com.ytmrs.lossless.player.SharedPcmMixerEngine()
        engine.seedPostMixRecoveryForTest(slotIndex = 1, recoveryFrames = 192_000L)
        engine.activateSlot(1, preserveRecovery = true)
        assertEquals(192_000L, engine.remainingPostMixRecoveryFrames())
        engine.activateSlot(1, preserveRecovery = false)
        assertEquals(0L, engine.remainingPostMixRecoveryFrames())

        assertFalse(com.ytmrs.lossless.player.PlayerViewModel.shouldTickAutoMixForMedia("track-A", "track-B"))
        assertFalse(com.ytmrs.lossless.player.PlayerViewModel.shouldTickAutoMixForMedia(null, "track-B"))
        assertFalse(com.ytmrs.lossless.player.PlayerViewModel.shouldTickAutoMixForMedia("track-B", null))
        assertTrue(com.ytmrs.lossless.player.PlayerViewModel.shouldTickAutoMixForMedia("track-B", "track-B"))
    }

    @Test
    fun androidUpdaterSelectsStableReleaseVerifiesMetadataAndHandlesDownloadEdgeCases() {
        val digestHex = "a".repeat(64)
        val feedJson = """
            [
              {
                "tag_name": "v9.9.9",
                "draft": true,
                "prerelease": false,
                "body": "Draft build",
                "assets": [{"name": "Spotube-9.9.9-android.apk", "browser_download_url": "https://example.invalid/draft.apk", "size": 100}]
              },
              {
                "tag_name": "v0.4.8-rc.1",
                "draft": false,
                "prerelease": true,
                "body": "Pre",
                "assets": [{"name": "Spotube-0.4.8-rc.1-android.apk", "browser_download_url": "https://example.invalid/pre.apk", "size": 100}]
              },
              {
                "tag_name": "v0.4.7",
                "draft": false,
                "prerelease": false,
                "body": "Release notes 0.4.7",
                "assets": [
                  {"name": "Spotube-setup-0.4.7-win64.exe", "browser_download_url": "https://example.invalid/win.exe", "size": 200},
                  {"name": "Spotube-0.4.7-android.apk", "browser_download_url": "https://example.invalid/apk", "size": 1234, "digest": "sha256:$digestHex"},
                  {"name": "SHA256SUMS.txt", "browser_download_url": "https://example.invalid/sums", "size": 120}
                ]
              },
              {
                "tag_name": "v0.4.6",
                "draft": false,
                "prerelease": false,
                "body": "Current",
                "assets": [{"name": "Spotube-0.4.6-android.apk", "browser_download_url": "https://example.invalid/old.apk", "size": 1200}]
              }
            ]
        """.trimIndent()

        val selected = com.ytmrs.lossless.update.AppUpdater.selectLatestStableRelease(feedJson, "0.4.6")
        assertNotNull(selected)
        assertEquals("0.4.7", selected!!.version)
        assertEquals("Spotube-0.4.7-android.apk", selected.apkName)
        assertEquals(digestHex, selected.expectedSha256)
        assertEquals("Release notes 0.4.7", selected.releaseNotes)
        assertNull(com.ytmrs.lossless.update.AppUpdater.selectLatestStableRelease(feedJson, "0.4.7"))
        assertNull(com.ytmrs.lossless.update.AppUpdater.selectLatestStableRelease(feedJson, "0.5.0"))

        val sums = "$digestHex  Spotube-0.4.7-android.apk\n${"b".repeat(64)} *Spotube-setup-0.4.7-win64.exe\n"
        assertEquals(digestHex, com.ytmrs.lossless.update.AppUpdater.parseSha256Sums(sums, "Spotube-0.4.7-android.apk"))

        assertTrue(com.ytmrs.lossless.update.AppUpdater.shouldAutoCheck(1_000_000L, 0L, enabled = true))
        assertFalse(com.ytmrs.lossless.update.AppUpdater.shouldAutoCheck(1_000_000L, 900_000L, enabled = true))
        assertTrue(
            com.ytmrs.lossless.update.AppUpdater.shouldAutoCheck(
                nowMs = 900_000L + com.ytmrs.lossless.update.AppUpdater.AUTO_CHECK_INTERVAL_MS,
                lastCheckMs = 900_000L,
                enabled = true
            )
        )
        assertFalse(com.ytmrs.lossless.update.AppUpdater.shouldAutoCheck(1_000_000_000L, 0L, enabled = false))

        assertTrue(
            com.ytmrs.lossless.update.AppUpdater.verifyApkMetadata(
                apkPackageId = "com.ytmrs.lossless",
                expectedPackageId = "com.ytmrs.lossless",
                apkVersionCode = 47L,
                currentVersionCode = 46L,
                apkCertSha256s = setOf(digestHex),
                installedCertSha256s = setOf(digestHex)
            ).isSuccess
        )
        assertTrue(
            com.ytmrs.lossless.update.AppUpdater.verifyApkMetadata(
                "com.evil.clone", "com.ytmrs.lossless", 47L, 46L, setOf(digestHex), setOf(digestHex)
            ).isFailure
        )
        assertTrue(
            com.ytmrs.lossless.update.AppUpdater.verifyApkMetadata(
                "com.ytmrs.lossless", "com.ytmrs.lossless", 46L, 46L, setOf(digestHex), setOf(digestHex)
            ).isFailure
        )
        assertTrue(
            com.ytmrs.lossless.update.AppUpdater.verifyApkMetadata(
                "com.ytmrs.lossless", "com.ytmrs.lossless", 47L, 46L, setOf("f".repeat(64)), setOf(digestHex)
            ).isFailure
        )

        // Mock HTTP server testing SHA-256 verification, missing checksum rejection, retry after network error, and cancel cleanup.
        val payload = "mock-android-apk-bytes".toByteArray()
        val md = java.security.MessageDigest.getInstance("SHA-256")
        val payloadSha = md.digest(payload).joinToString("") { "%02x".format(it) }
        val server = java.net.ServerSocket(0)
        val port = server.localPort
        val mode = java.util.concurrent.atomic.AtomicInteger(0) // 0=good, 1=bad_sha, 2=drop, 3=slow_cancel
        val srvThread = Thread {
            while (!server.isClosed) {
                val sock = try { server.accept() } catch (_: Exception) { break }
                try {
                    val reader = sock.getInputStream().bufferedReader()
                    val reqLine = reader.readLine().orEmpty()
                    while (reader.readLine()?.isNotEmpty() == true) {}
                    val out = sock.getOutputStream()
                    val m = mode.get()
                    if (reqLine.contains(" /sums ")) {
                        val h = if (m == 1) "0".repeat(64) else payloadSha
                        val body = "$h  Spotube-0.4.7-android.apk\n".toByteArray()
                        out.write("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: ${body.size}\r\n\r\n".toByteArray())
                        out.write(body)
                    } else if (reqLine.contains(" /apk ")) {
                        if (m == 2) {
                            sock.close()
                            continue
                        }
                        out.write("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: ${payload.size}\r\n\r\n".toByteArray())
                        if (m == 3) {
                            out.write(payload, 0, 4)
                            out.flush()
                            Thread.sleep(600)
                        } else {
                            out.write(payload)
                        }
                    }
                    out.flush()
                } catch (_: Exception) {
                } finally {
                    runCatching { sock.close() }
                }
            }
        }
        srvThread.start()

        val tmpDir = Files.createTempDirectory("spotube-android-upd-test").toFile()
        val http = OkHttpClient.Builder()
            .retryOnConnectionFailure(false)
            .connectionPool(okhttp3.ConnectionPool(0, 1, java.util.concurrent.TimeUnit.MILLISECONDS))
            .build()
        try {
            val relWithSums = com.ytmrs.lossless.update.ReleaseInfo(
                version = "0.4.7",
                tagName = "v0.4.7",
                releaseNotes = "notes",
                htmlUrl = "",
                apkName = "Spotube-0.4.7-android.apk",
                apkUrl = "http://127.0.0.1:$port/apk",
                apkSizeBytes = payload.size.toLong(),
                expectedSha256 = null,
                sha256SumsUrl = "http://127.0.0.1:$port/sums"
            )
            kotlinx.coroutines.runBlocking {
                // Bad checksum fails & removes file.
                mode.set(1)
                val badRes = runCatching {
                    com.ytmrs.lossless.update.AppUpdater.downloadAndVerifyFile(http, relWithSums, tmpDir, {})
                }
                assertTrue(badRes.isFailure)
                assertFalse(File(tmpDir, relWithSums.apkName).exists())

                // Network drop fails, then retry succeeds.
                mode.set(2)
                val netErr = runCatching {
                    com.ytmrs.lossless.update.AppUpdater.downloadAndVerifyFile(http, relWithSums, tmpDir, {})
                }
                assertTrue(netErr.isFailure)

                mode.set(0)
                var lastPct = 0
                val okFile = com.ytmrs.lossless.update.AppUpdater.downloadAndVerifyFile(http, relWithSums, tmpDir, { lastPct = it })
                assertTrue(okFile.isFile)
                assertEquals(100, lastPct)
                assertEquals(payloadSha, com.ytmrs.lossless.update.AppUpdater.computeSha256(okFile))

                // Missing SHA-256 fails.
                val noShaRel = relWithSums.copy(expectedSha256 = null, sha256SumsUrl = null)
                val noSha = runCatching {
                    com.ytmrs.lossless.update.AppUpdater.downloadAndVerifyFile(http, noShaRel, tmpDir, {})
                }
                assertTrue(noSha.isFailure)

                // Cancel mid-download removes .part and leaves no corrupt APK.
                File(tmpDir, relWithSums.apkName).delete()
                mode.set(3)
                var capturedCall: okhttp3.Call? = null
                val job = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.Dispatchers.IO).launch {
                    com.ytmrs.lossless.update.AppUpdater.downloadAndVerifyFile(
                        http = http,
                        release = relWithSums,
                        destDir = tmpDir,
                        onProgress = {},
                        onCallCreated = { capturedCall = it }
                    )
                }
                val startWait = System.currentTimeMillis()
                while (capturedCall == null && System.currentTimeMillis() - startWait < 3000L) {
                    Thread.sleep(15)
                }
                Thread.sleep(50)
                capturedCall?.cancel()
                job.cancel()
                runCatching { job.join() }
                assertFalse(File(tmpDir, "${relWithSums.apkName}.part").exists())
                assertFalse(File(tmpDir, relWithSums.apkName).exists())
            }
        } finally {
            runCatching { server.close() }
            tmpDir.deleteRecursively()
        }
    }

    @org.junit.Test
    fun updateFeedRetriesTemporaryFailuresButRespectsRateLimits() = kotlinx.coroutines.runBlocking {
        var calls = 0
        var retryAfter: String? = null
        val http = OkHttpClient.Builder()
            .addInterceptor { chain ->
                calls += 1
                val code = if (calls == 1) 503 else 200
                val response = okhttp3.Response.Builder()
                    .request(chain.request())
                    .protocol(okhttp3.Protocol.HTTP_1_1)
                    .code(code)
                    .message(if (code == 200) "OK" else "Service unavailable")
                    .body("[]".toResponseBody("application/json".toMediaType()))
                retryAfter?.let { response.header("Retry-After", it) }
                response.build()
            }
            .build()
        val url = "https://example.test/releases"
        assertNull(com.ytmrs.lossless.update.AppUpdater.fetchLatestRelease(http, url, "0.4.7"))
        assertEquals(2, calls)

        calls = 0
        retryAfter = "60"
        val error = runCatching {
            com.ytmrs.lossless.update.AppUpdater.fetchLatestRelease(http, url, "0.4.7")
        }.exceptionOrNull()
        assertTrue(error is java.io.IOException)
        assertEquals(1, calls)
    }


    @Test
    fun round5ConservativeZoneRescueAndBaselineDefault() {
        val def = com.ytmrs.lossless.player.MixPlannerOpts.default()
        val base = com.ytmrs.lossless.player.MixPlannerOpts.baseline()
        assertEquals(base, def)

        val v5 = com.ytmrs.lossless.player.MixPlannerOpts.fromTag("V5_zone")
        assertEquals(com.ytmrs.lossless.player.MixPlannerOpts.ablationV5Zone(), v5)
        assertTrue(v5.conservativeZoneRescue)
        assertTrue(v5.safeAmbientCueFallback)

        // Confident global grid (>= 0.65) is never overwritten by conservative zone rescue
        val steady = FloatArray(3500) { idx -> if (idx % 47 == 0) -6f else -20f }
        val gfSteady = com.ytmrs.lossless.player.AutoMixPlanner.analyzePcmLevelsForEdgeWithOpts(
            steady, windowMs = 10, silenceDb = -60f, isTail = false,
            opts = com.ytmrs.lossless.player.MixPlannerOpts.ablationGFComb()
        )
        val v5Steady = com.ytmrs.lossless.player.AutoMixPlanner.analyzePcmLevelsForEdgeWithOpts(
            steady, windowMs = 10, silenceDb = -60f, isTail = false,
            opts = v5
        )
        assertTrue(gfSteady.confidence >= 0.65f)
        assertEquals(gfSteady.confidence, v5Steady.confidence, 1e-6f)
        assertEquals(gfSteady.bpm, v5Steady.bpm)

        // Low global confidence (<0.65) with clean active 16s zone (>=0.72 clarity) is rescued cleanly
        val levels = FloatArray(3500) { idx ->
            when {
                idx < 1800 -> if (idx % 50 == 0) -10f else -20f
                idx % 37 == 0 -> -3f
                idx % 29 == 0 -> -4f
                else -> -20f
            }
        }
        val gf = com.ytmrs.lossless.player.AutoMixPlanner.analyzePcmLevelsForEdgeWithOpts(
            levels, windowMs = 10, silenceDb = -60f, isTail = false,
            opts = com.ytmrs.lossless.player.MixPlannerOpts.ablationGFComb()
        )
        val rescued = com.ytmrs.lossless.player.AutoMixPlanner.analyzePcmLevelsForEdgeWithOpts(
            levels, windowMs = 10, silenceDb = -60f, isTail = false,
            opts = v5
        )
        assertTrue("Expected low global conf (<0.65) & rescued >=0.72, got gf=${gf.confidence}, rescued=${rescued.confidence}",
            gf.confidence < 0.65f && rescued.bpm != null && rescued.confidence >= 0.72f)
    }
}
