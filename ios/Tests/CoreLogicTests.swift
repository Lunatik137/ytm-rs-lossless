import XCTest
import AVFoundation
import Combine
@testable import YtmRsLossless

final class CoreLogicTests: XCTestCase {
    func testLiveMixUsesHarmonyEnergyAndDuration() {
        let a = BeatAnalysis(bpm: 120, confidence: 0.9, beatPeriodMs: 500,
                             key: MixKey(root: 0, minor: false), endRmsDb: -16)
        var b = BeatAnalysis(bpm: 120, confidence: 0.9, beatPhaseMs: 100, beatPeriodMs: 500,
                             leadingSilenceMs: 350, key: MixKey(root: 9, minor: true), startRmsDb: -15)
        func plan(_ remaining: Int64 = 9000) -> AutoMixPlan {
            AutoMixPlanner.planAutoMix(mode: .AUTOMIX, crossfadeSecs: 5, repeatOne: false,
                                       sequentialAlbum: false, tailA: a, headB: b, remainingAMs: remaining)
        }
        XCTAssertEqual(plan().blendMs, 4000)
        XCTAssertEqual(plan().entrySkipMs, 600)
        XCTAssertEqual(plan(1100).blendMs, 1100)
        b.startRmsDb = -13
        XCTAssertEqual(plan().blendMs, 2000)
        b.startRmsDb = -16
        b.key = MixKey(root: 1, minor: false)
        XCTAssertEqual(plan().blendMs, 2000)
        b.key = nil
        XCTAssertEqual(plan().blendMs, 2000)
        b.confidence = 0
        XCTAssertEqual(plan().kind, .shortEqualPowerFallback)
    }

    func testMixTonalityAndEdgeEnergy() throws {
        var detector = MixTonality()
        XCTAssertNil(detector.key)
        for i in 0..<8000 {
            let t = Double(i) * 2 * Double.pi / 8000
            let chord = sin(261.626 * t) + sin(329.628 * t) + sin(391.995 * t)
            detector.add(Float(chord / 4), rate: 8000)
        }
        XCTAssertEqual(detector.key, MixKey(root: 0, minor: false))
        let levels = [Float](repeating: -20, count: 60) + [Float](repeating: -16, count: 60)
        let analysis = AutoMixPlanner.analyzePcmLevels(levelsDb: [-90] + levels + [-90])
        XCTAssertEqual(try XCTUnwrap(analysis.startRmsDb), -20, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(analysis.endRmsDb), -16, accuracy: 0.01)
    }

    func testSpotifyArtworkUsesMasterThenHDThenOriginal() throws {
        let original = try XCTUnwrap(URL(string: "https://i.scdn.co/image/ab67616d00001e02abc123"))
        XCTAssertEqual(ArtworkURL.spotifyVariants(original, pixels: 1500).map { $0.lastPathComponent },
                       ["ab67616d000082c1abc123", "ab67616d0000b273abc123", original.lastPathComponent])
        let other = try XCTUnwrap(URL(string: "https://example.org/image/ab67616d00001e02abc123"))
        XCTAssertEqual(ArtworkURL.spotifyVariants(other, pixels: 1500), [other])
        XCTAssertEqual(AudioSourceId.NCT.rawValue, "nct.flow.lossless")
    }

    func testEmbeddedFlacPictureKeepsAudio() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var data = Data("fLaC".utf8)
        data.append(contentsOf: [128, 0, 0, 34])
        data.append(Data(repeating: 0, count: 34))
        data.append(contentsOf: [1, 2, 3])
        try data.write(to: url)
        try SpotifyPicture.insert(Data([4, 5]), width: 1, height: 1, file: url, format: "flac")
        let updated = try Data(contentsOf: url)
        XCTAssertEqual(updated[42], 134)
        XCTAssertEqual(updated[45], 44)
        XCTAssertEqual(Array(updated.suffix(5)), [4, 5, 1, 2, 3])
    }

    @MainActor
    func testRepeatedTabSwitchesOnlyPublishChangesAndKeepOneEntryPerTab() {
        let navigation = MainNavigation()
        var changes = 0
        let subscription = navigation.$selected.dropFirst().sink { _ in changes += 1 }
        for _ in 0..<100 {
            for tab in MainTab.allCases {
                navigation.select(tab)
                navigation.select(tab)
            }
        }
        XCTAssertEqual(changes, MainTab.allCases.count * 100 - 1)
        XCTAssertEqual(navigation.visited, Set(MainTab.allCases))
        navigation.resetForPlatformChange()
        XCTAssertEqual(navigation.visited, [.SETTINGS])
        XCTAssertEqual(navigation.selected, .SETTINGS)
        subscription.cancel()
    }

    func testQueueReorderingPreservesThePlayingTrackAcrossItsOriginalPosition() {
        XCTAssertEqual(PlayerStore.playingIndexAfterMove(3, from: 1, to: 5), 2)
        XCTAssertEqual(PlayerStore.playingIndexAfterMove(3, from: 5, to: 1), 4)
        XCTAssertEqual(PlayerStore.playingIndexAfterMove(3, from: 3, to: 5), 5)
        XCTAssertEqual(PlayerStore.playingIndexAfterMove(3, from: 4, to: 6), 3)
    }

    func testPodcastBackGestureAcceptsRightwardPullAndFlickOnly() {
        var scroll = PodcastBackGesture()
        scroll.update(CGSize(width: 2, height: 20))
        scroll.update(CGSize(width: 110, height: 25))
        XCTAssertEqual(scroll.offset, 0)
        XCTAssertFalse(scroll.shouldClose(CGSize(width: 110, height: 25), projected: 180))
        XCTAssertTrue(PodcastBackGesture().shouldClose(CGSize(width: 100, height: 20), projected: 110))
        XCTAssertTrue(PodcastBackGesture().shouldClose(CGSize(width: 32, height: -4), projected: 165))
        XCTAssertFalse(PodcastBackGesture().shouldClose(CGSize(width: 32, height: 0), projected: 42))
        XCTAssertFalse(PodcastBackGesture().shouldClose(CGSize(width: 100, height: 120), projected: 190))
        XCTAssertFalse(PodcastBackGesture().shouldClose(CGSize(width: -110, height: 0), projected: -200))
    }

    func testMusicAndPodcastDismissWithLongPullOrFastDownwardFlick() {
        XCTAssertTrue(PlayerSurfaceSwipe.shouldDismiss(distance: 101, projected: 101))
        XCTAssertTrue(PlayerSurfaceSwipe.shouldDismiss(distance: 30, projected: 160))
        XCTAssertFalse(PlayerSurfaceSwipe.shouldDismiss(distance: 25, projected: 180))
        XCTAssertFalse(PlayerSurfaceSwipe.shouldDismiss(distance: 60, projected: 120))
        XCTAssertFalse(PlayerSurfaceSwipe.shouldDismiss(distance: -150, projected: -200))
    }

    func testMusicAndPodcastDismissDirectionStaysLockedDuringScrollBounce() {
        let start = CGSize(width: 1, height: 15)
        let drift = CGSize(width: 90, height: 105)
        let pull = PlayerSurfaceSwipe.podcastDirection(locked: nil, translation: start, atTop: true)
        XCTAssertEqual(pull, .dismiss)
        XCTAssertEqual(PlayerSurfaceSwipe.podcastDirection(locked: pull, translation: drift, atTop: false), .dismiss)
        let scroll = PlayerSurfaceSwipe.podcastDirection(locked: nil, translation: start, atTop: false)
        XCTAssertEqual(PlayerSurfaceSwipe.podcastDirection(locked: scroll, translation: start, atTop: true), .scroll)
    }

    func testArtworkSwipePagesHorizontallyAndPreservesVerticalGestures() {
        XCTAssertEqual(PlayerSurfaceSwipe(translation: CGSize(width: -72, height: 12),
                                          allowsPaging: true, allowsDismissal: false), .page)
        XCTAssertEqual(PlayerSurfaceSwipe(translation: CGSize(width: 72, height: -12),
                                          allowsPaging: true, allowsDismissal: true), .page)
        XCTAssertEqual(PlayerSurfaceSwipe(translation: CGSize(width: 5, height: 70),
                                          allowsPaging: true, allowsDismissal: true), .dismiss)
        XCTAssertEqual(PlayerSurfaceSwipe(translation: CGSize(width: 5, height: 70),
                                          allowsPaging: true, allowsDismissal: false), .scroll)
        XCTAssertEqual(PlayerSurfaceSwipe(translation: CGSize(width: 5, height: -70),
                                          allowsPaging: true, allowsDismissal: true), .scroll)
    }

    func testArtworkURLsNormalizeProviderReferencesAndKeepDistinctFallbacks() {
        let fallback = "https://i.ytimg.com/vi/NKrBzHU_6Fk/hqdefault.jpg"
        XCTAssertEqual(ArtworkURL.candidates(primary: "//i.ytimg.com/vi/NKrBzHU_6Fk/hqdefault.jpg", fallback: fallback)
            .map(\.absoluteString), [fallback, "https://i.ytimg.com/vi/NKrBzHU_6Fk/mqdefault.jpg"])
        XCTAssertEqual(ArtworkURL.remote(" spotify:image:cover123 ")?.absoluteString, "https://i.scdn.co/image/cover123")
        XCTAssertEqual(ArtworkURL.remote("http://i.scdn.co/image/cover123")?.absoluteString, "https://i.scdn.co/image/cover123")
        XCTAssertNil(ArtworkURL.remote("file:///tmp/cover.png"))
    }

    @MainActor
    func testPlayerPageHoldsItsOffsetForSmallTouchJitterAndResetsAfterSettling() {
        let motion = PlayerPageMotion()
        motion.track(-128)
        motion.track(-127.8)
        motion.track(-128.1)
        XCTAssertEqual(motion.dragOffset, -128)
        motion.track(-133)
        XCTAssertEqual(motion.dragOffset, -133)
        motion.reset()
        XCTAssertEqual(motion.dragOffset, 0)
    }

    func testMusicAndPodcastUpwardSwipeRequiresVerticalPullOrFlick() {
        func minimizes(_ x: CGFloat, _ y: CGFloat, _ projected: CGFloat) -> Bool {
            PlayerSurfaceSwipe.shouldMinimizeUp(translation: CGSize(width: x, height: y),
                                               projected: CGSize(width: x, height: projected))
        }
        XCTAssertTrue(minimizes(12, -110, -125))
        XCTAssertTrue(minimizes(-4, -35, -160))
        XCTAssertFalse(minimizes(0, -20, -180))
        XCTAssertFalse(minimizes(0, -70, -90))
        XCTAssertFalse(minimizes(120, -110, -200))
        XCTAssertFalse(minimizes(0, 130, 180))
    }

    func testPlayerPageSwipeMinimizesOnlyFromFirstMusicOrPodcastTab() {
        for index in 0...2 {
            XCTAssertEqual(NowPlayingPageSwipe.minimizesPlayer(from: index, width: 400,
                                                               translation: 120, projected: 140), index == 0)
        }
        XCTAssertTrue(NowPlayingPageSwipe.minimizesPlayer(from: 0, width: 400, translation: 32, projected: 190))
        XCTAssertFalse(NowPlayingPageSwipe.minimizesPlayer(from: 0, width: 400, translation: 20, projected: 35))
        XCTAssertFalse(NowPlayingPageSwipe.minimizesPlayer(from: 0, width: 400, translation: -120, projected: -145))
    }

    func testPlayerPageSwipeMovesBetweenQueueAndLyricsInBothDirections() {
        XCTAssertEqual(NowPlayingPageSwipe.targetIndex(from: 0, count: 3, width: 400, translation: -120, projected: -135), 1)
        XCTAssertEqual(NowPlayingPageSwipe.targetIndex(from: 1, count: 3, width: 400, translation: -45, projected: -180), 2)
        XCTAssertEqual(NowPlayingPageSwipe.targetIndex(from: 2, count: 3, width: 400, translation: 45, projected: 180), 1)
        XCTAssertEqual(NowPlayingPageSwipe.targetIndex(from: 1, count: 3, width: 400, translation: 120, projected: 135), 0)
    }

    func testPlayerPageSwipeStaysOnPageForShortDragsAndAtEitherBoundary() {
        XCTAssertEqual(NowPlayingPageSwipe.targetIndex(from: 1, count: 3, width: 400, translation: -25, projected: -53), 1)
        XCTAssertEqual(NowPlayingPageSwipe.targetIndex(from: 0, count: 3, width: 400, translation: 650, projected: 850), 0)
        XCTAssertEqual(NowPlayingPageSwipe.targetIndex(from: 2, count: 3, width: 400, translation: -650, projected: -850), 2)
    }

    @MainActor
    func testPlaybackClockPublishesOneSnapshotAndSkipsUnchangedTicks() {
        let clock = PlaybackClock()
        var snapshots: [PlaybackTime] = []
        let subscription = clock.$time.dropFirst().sink { snapshots.append($0) }

        clock.update(positionMs: 1_250, durationMs: 180_000)
        clock.update(positionMs: 1_250, durationMs: 180_000)
        clock.update(positionMs: 34_000)

        XCTAssertEqual(snapshots, [
            PlaybackTime(positionMs: 1_250, durationMs: 180_000),
            PlaybackTime(positionMs: 34_000, durationMs: 180_000)
        ])
        subscription.cancel()
    }

    func testNowPlayingTimingRestoresPositionOnBackgroundEntry() {
        let playing = NowPlayingTiming(position: 10, duration: 30, rate: 1.5, uptime: 100)
        XCTAssertEqual(playing.projectedPosition(at: 104), 16)
        XCTAssertEqual(playing.projectedPosition(at: 120), 30)
        let paused = NowPlayingTiming(position: 10, duration: 30, rate: 0, uptime: 100)
        XCTAssertEqual(paused.projectedPosition(at: 120), 10)
    }

    func testNowPlayingTimingSyncsWhenRateDurationOrPositionChangesUnexpectedly() {
        let last = NowPlayingTiming(position: 10, duration: 180, rate: 1.5, uptime: 100)
        XCTAssertFalse(NowPlayingTiming(position: 13, duration: 180, rate: 1.5, uptime: 102).needsSync(after: last))
        XCTAssertTrue(NowPlayingTiming(position: 13, duration: 180, rate: 0, uptime: 102).needsSync(after: last))
        XCTAssertTrue(NowPlayingTiming(position: 13, duration: 181, rate: 1.5, uptime: 102).needsSync(after: last))
        XCTAssertTrue(NowPlayingTiming(position: 35, duration: 180, rate: 1.5, uptime: 102).needsSync(after: last))
    }

    func testMiniPlayerSwipesChangeTrackInBothDirections() {
        XCTAssertEqual(MiniPlayerTrackSwipe(translation: 76, projected: 80), .previous)
        XCTAssertEqual(MiniPlayerTrackSwipe(translation: -76, projected: -80), .next)
        XCTAssertEqual(MiniPlayerTrackSwipe(translation: 30, projected: 130), .previous)
        XCTAssertEqual(MiniPlayerTrackSwipe(translation: -30, projected: -130), .next)
        XCTAssertNil(MiniPlayerTrackSwipe(translation: 25, projected: 42))
        XCTAssertNil(MiniPlayerTrackSwipe(translation: 30, projected: -140))
    }

    func testYouTubeVideoThumbnailFallbackDoesNotReplaceProvidedArtwork() {
        let noArtwork = TrackItem(id: "NKrBzHU_6Fk", title: "Tựa bài")
        XCTAssertEqual(noArtwork.artworkURL, "https://i.ytimg.com/vi/NKrBzHU_6Fk/hqdefault.jpg")
        let withArtwork = TrackItem(id: noArtwork.id, thumb: "https://example.com/art.jpg")
        XCTAssertEqual(withArtwork.artworkURL, "https://example.com/art.jpg")
        XCTAssertNil(TrackItem(id: noArtwork.id, spotify: true).artworkURL)
        XCTAssertNil(TrackItem(id: "MPREplaylist").youtubeThumbnailURL)
        XCTAssertEqual(TrackItem(id: "yt:NKrBzHU_6Fk", thumb: "invalid").artworkURL, noArtwork.artworkURL)
    }

    func testExactYouTubeVideoKeepsIdentityForVideoResultsAndLegacyParodies() {
        let video = TrackItem(id: "NKrBzHU_6Fk", title: "Music Video", youtubeVideoOnly: true)
        let restoredParody = TrackItem(id: "NKrBzHU_6Fk", title: "Cha Tày Rồi Đúng Không (Cha Già Rồi Đúng Không Parody)")
        let catalogSong = TrackItem(id: "NKrBzHU_6Fk", title: "Catalog song")
        XCTAssertTrue(video.requiresExactYouTubeVideo)
        XCTAssertTrue(restoredParody.requiresExactYouTubeVideo)
        XCTAssertFalse(catalogSong.requiresExactYouTubeVideo)
        XCTAssertFalse(TrackItem(id: "sp:spotify", youtubeVideoOnly: true).requiresExactYouTubeVideo)
    }

    func testPlaybackSessionKeepsCurrentTrackAndTimestampAfterEncoding() throws {
        let snapshot = PlaybackSession(
            queue: [TrackItem(id: "first"), TrackItem(id: "second")],
            index: 1, positionMs: 31_250, durationMs: 180_000
        )
        let encoded = try JSONEncoder().encode(snapshot)
        let restored = try JSONDecoder().decode(PlaybackSession.self, from: encoded)
        XCTAssertEqual(restored.queue[restored.index].id, "second")
        XCTAssertEqual(restored.positionMs, 31_250)
    }

    func testKaraokeSelectsCurrentLineForTimedLyricsIncludingInstrumentals() {
        let lyrics = LyricsResponse(lines: [
            LyricLine(startMs: 1_000, text: "First"),
            LyricLine(startMs: 2_000, text: "♪", instrumental: true),
            LyricLine(startMs: 3_000, text: "Second"),
            LyricLine(startMs: 4_000, text: "Third"),
            LyricLine(startMs: 5_000, text: "Fourth"),
            LyricLine(startMs: 6_000, text: "Fifth")
        ])
        XCTAssertNil(lyrics.activeLineIndex(at: 0))
        XCTAssertEqual(lyrics.activeLineIndex(at: 2_000), 1)
        XCTAssertEqual(lyrics.activeLineIndex(at: 3_500), 2)
        XCTAssertEqual(lyrics.activeLineIndex(at: 7_000), 5)
    }

    func testLyricsPreviewFallsBackToNonEmptyPlainLines() {
        let lyrics = LyricsResponse(plain: "  First\n\n Second\r\nThird\nFourth\nFifth")
        XCTAssertEqual(lyrics.plainPreviewLines, ["First", "Second", "Third", "Fourth"])
        XCTAssertTrue(LyricsResponse().plainPreviewLines.isEmpty)
    }

    func testLiquidGlassDefaultsOnAndPreservesTheSavedPreference() throws {
        let decoder = JSONDecoder()
        XCTAssertTrue(try decoder.decode(AppSettings.self, from: Data("{}".utf8)).liquidGlass)
        let legacy = Data(#"{"navigationLiquidGlass":false}"#.utf8)
        XCTAssertFalse(try decoder.decode(AppSettings.self, from: legacy).liquidGlass)

        var settings = AppSettings()
        settings.liquidGlass = false
        let saved = try JSONEncoder().encode(settings)
        XCTAssertFalse(try decoder.decode(AppSettings.self, from: saved).liquidGlass)
    }

    func testMySpotiBridgeLoadsTheBundledStoreCatalog() async throws {
        let snapshot = try await MySpoti.manage("snapshot")
        let entry = try XCTUnwrap(snapshot.entries.first { $0.id == "audio.lossless.flac" })
        XCTAssertFalse(entry.name.isEmpty)
        XCTAssertTrue(snapshot.repos.contains { $0.url == entry.repoUrl })
    }

    func testQueueMixKeepsPlayedTracksAndDuplicatesOutOfSuggestions() {
        let seed = TrackItem(id: "seed", artist: "A", album: "Album")
        let alreadyPlayed = TrackItem(id: "played", artist: "A", album: "Album")
        let next = TrackItem(id: "next", artist: "A", album: "Album")
        let unrelated = TrackItem(id: "other", artist: "A", album: "Other")
        let result = QueueMix.album.candidates(
            [seed, next, alreadyPlayed, unrelated, next], seed: seed, excluding: [alreadyPlayed]
        )
        XCTAssertEqual(result.map(\.id), ["next"])
    }

    func testQueueMixDiversifiesArtistsWithoutReorderingTheirTracks() {
        let seed = TrackItem(id: "seed", artist: "A")
        let tracks = [TrackItem(id: "a1", artist: "A"), TrackItem(id: "a2", artist: "A"),
                      TrackItem(id: "b1", artist: "B"), TrackItem(id: "b2", artist: "B")]
        XCTAssertEqual(QueueMix.ai.candidates(tracks, seed: seed, excluding: []).map(\.id),
                       ["a1", "b1", "a2", "b2"])
    }

    func testQueueMixRetainsAllEligibleTracksBeyondPreviousLimits() {
        let seed = TrackItem(id: "seed", artist: "A")
        let tracks = (0..<64).map { TrackItem(id: "track-\($0)", artist: $0.isMultiple(of: 2) ? "A" : "B") }
        for mode in [QueueMix.similar, .ai] {
            let upcoming = mode.candidates(tracks + [seed, tracks[0]], seed: seed, excluding: [])
            XCTAssertEqual(upcoming.map(\.id), tracks.map(\.id))
        }
    }

    func testSourcePriorityAppendsMissingBuiltInSourcesAndRemovesDuplicates() throws {
        var settings = AppSettings()
        settings.preferredSourceOrder = [.NETEASE, .NETEASE, .OFFLINE]
        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(restored.orderedSources, [.NETEASE, .QOBUZ_HIRES, .MONOCHROME, .QQ_MUSIC, .JIOSAAVN])
        XCTAssertFalse(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).lyricsRomanized)
    }

    func testAppSettingsClampsOutOfRangeValues() {
        let raw = AppSettings(
            playbackSpeed: 5.0,
            eqBandsMb: [-5000, 0, 5000],
            bassBoostStrength: 2500,
            lyricsTextScale: 0.2,
            lyricsOffsetMs: -9000
        )
        let clamped = raw.clamped()
        XCTAssertEqual(clamped.playbackSpeed, 2.0, accuracy: 0.001)
        XCTAssertEqual(clamped.bassBoostStrength, 1000)
        XCTAssertEqual(Double(clamped.lyricsTextScale), 0.7, accuracy: 0.001)
        XCTAssertEqual(clamped.lyricsOffsetMs, -2000)
        XCTAssertEqual(clamped.eqBandsMb, [0, 0, 0, 0, 0])
    }

    func testAppSettingsRoundTripsJson() throws {
        let original = AppSettings(
            qualityMode: .YTM_ONLY,
            eqEnabled: true,
            eqPreset: .VOCAL,
            lyricsTranslateLang: "vi",
            themePreset: .OCEAN
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(decoded, original)
    }

    func testJsonSafeHandlesNSNullAndMismatchedTypes() {
        let raw = """
        {
          "avatarImage": null,
          "images": {"items": [null, {"sources": [{"url": null, "width": 300}]}]},
          "ownerV2": {"data": null},
          "yrc": null,
          "performer": null,
          "count": "not-an-int",
          "flag": true
        }
        """
        let obj = JsonSafe.parseObject(Data(raw.utf8))
        XCTAssertNotNil(obj)
        XCTAssertNil(JsonSafe.dict(obj?["avatarImage"]))
        let items = JsonSafe.array(JsonSafe.dict(obj?["images"])?["items"])
        XCTAssertEqual(items?.count, 2)
        XCTAssertNil(JsonSafe.dict(items?.first))
        XCTAssertNil(JsonSafe.dict(JsonSafe.dict(obj?["ownerV2"])?["data"]))
        XCTAssertNil(JsonSafe.dict(obj?["yrc"]))
        XCTAssertNil(JsonSafe.dict(obj?["performer"]))
        XCTAssertNil(JsonSafe.string(obj?["images"]))
        XCTAssertNil(JsonSafe.int(obj?["count"]))
        XCTAssertNil(JsonSafe.int(obj?["flag"]))
        XCTAssertEqual(JsonSafe.bool(obj?["flag"]), true)
    }

    func testLosslessMatchingVietnameseAndIsrc() {
        let target = TrackItem(
            id: "sp:123",
            title: "Đừng Làm Trái Tim Anh Đau (feat. Sơn Tùng M-TP)",
            artist: "Sơn Tùng M-TP",
            durationSec: 278,
            spotify: true,
            isrc: "VN0123456789"
        )
        let isrcScore = LosslessMatching.scoreMatch(
            target: target,
            candTitle: "Other",
            candArtist: "Other",
            candDurSec: 200,
            candIsrc: "VN0123456789"
        )
        XCTAssertEqual(isrcScore, 1.0, accuracy: 0.001)

        let titleScore = LosslessMatching.scoreMatch(
            target: target,
            candTitle: "Dung Lam Trai Tim Anh Dau",
            candArtist: "Son Tung M-TP",
            candDurSec: 279,
            candIsrc: nil
        )
        XCTAssertGreaterThan(titleScore, 0.90)
        XCTAssertEqual(LosslessMatching.normalizeDurationSec(278_400), 278)

        // Reject same-title tracks by a different artist (even when sharing common Vietnamese tokens like "Anh")
        let timEm = TrackItem(id: "sp:timem", title: "Tìm Em (feat. Bảo Anh)", artist: "Hngle, Bảo Anh", durationSec: 210)
        XCTAssertEqual(
            LosslessMatching.scoreMatch(target: timEm, candTitle: "Tìm Em", candArtist: "Tuấn Anh", candDurSec: 210),
            0.0,
            accuracy: 0.001
        )
        XCTAssertEqual(
            LosslessMatching.scoreMatch(target: timEm, candTitle: "Tìm Em", candArtist: "Hngle", candDurSec: 344),
            0.0,
            accuracy: 0.001
        )
        XCTAssertGreaterThan(
            LosslessMatching.scoreMatch(target: timEm, candTitle: "Tìm Em", candArtist: "Hngle, Bảo Anh", candDurSec: 211),
            0.90
        )

        // Match OST / soundtrack / pipe-suffixed titles while still rejecting remix mismatches
        let ost = TrackItem(
            id: "sp:dasayviem",
            title: "Đã Say Vì Em - Original Soundtrack From \"Yêu Trước Ngày Cưới\"",
            artist: "Song Luân",
            durationSec: 218
        )
        XCTAssertGreaterThan(
            LosslessMatching.scoreMatch(target: ost, candTitle: "Đã Say Vì Em", candArtist: "Song Luân", candDurSec: 218),
            0.90
        )
        XCTAssertGreaterThan(
            LosslessMatching.scoreMatch(target: ost, candTitle: "Đã Say Vì Em (Yêu Trước Ngày Cưới OST)", candArtist: "Song Luân - Topic", candDurSec: 219),
            0.90
        )
        XCTAssertGreaterThan(
            LosslessMatching.scoreMatch(target: ost, candTitle: "Đã Say Vì Em | Song Luân | OST Yêu Trước Ngày Cưới", candArtist: "Song Luân", candDurSec: 218),
            0.90
        )
        XCTAssertEqual(
            LosslessMatching.scoreMatch(target: ost, candTitle: "Đã Say Vì Em (Remix)", candArtist: "Song Luân", candDurSec: 218),
            0.0,
            accuracy: 0.001
        )

        // Tier-2 YouTube fallback: matches official MV with artist alias/intro while still blocking wrong-artist short titles & reactions
        let thmm = TrackItem(id: "sp:thmm", title: "Trăng Hoa Mây Mưa", artist: "Bình Gold", durationSec: 194)
        XCTAssertGreaterThan(
            LosslessMatching.scoreYouTubeFallback(target: thmm, candTitle: "Donald Gold - Trăng Hoa Mây Mưa", candArtist: "Donald Gold", candDurSec: 207),
            0.50
        )
        XCTAssertEqual(
            LosslessMatching.scoreYouTubeFallback(target: thmm, candTitle: "Trăng Hoa Mây Mưa - Bình Gold (Reaction)", candArtist: "Stan Kout", candDurSec: 588),
            0.0,
            accuracy: 0.001
        )
        XCTAssertGreaterThan(
            LosslessMatching.scoreYouTubeFallback(target: ost, candTitle: "MV Đã Say Vì Em - Song Luân | OST Yêu Trước Ngày Cưới", candArtist: "Vie Channel", candDurSec: 235),
            0.0
        )
        XCTAssertEqual(
            LosslessMatching.scoreYouTubeFallback(target: timEm, candTitle: "Tìm Em", candArtist: "Tuấn Anh", candDurSec: 210),
            0.0,
            accuracy: 0.001
        )
    }

    func testLyricsParserLrcYrcAndTtml() {
        let lrc = "[00:12.50]Hello\n[00:16.00]World"
        let lrcLines = LyricsParser.finalizeLines(LyricsParser.parseLrc(lrc), songDurMs: 30_000)
        XCTAssertEqual(lrcLines.count, 4) // intro + 2 lines + outro
        XCTAssertTrue(lrcLines[0].instrumental)
        XCTAssertEqual(lrcLines[1].text, "Hello")
        XCTAssertTrue(lrcLines[3].instrumental)

        let yrc = "[1000,2000](1000,500,0)Hi (1500,1500,0)there"
        let yrcLines = LyricsParser.parseYrc(yrc, songDurMs: 10_000)
        XCTAssertEqual(yrcLines.count, 2) // 1 vocal line + outro
        XCTAssertEqual(yrcLines[0].words.count, 2)
        XCTAssertEqual(yrcLines[0].words[0].text, "Hi ")
        XCTAssertTrue(yrcLines[1].instrumental)

        let ttml = """
        <p begin="1.0s" end="4.0s" ttm:agent="v2">
          <span begin="1.0s" end="2.0s">Secret </span>
          <span begin="2.0s" end="3.5s">night</span>
        </p>
        """
        let ttmlLines = LyricsParser.parseTtml(ttml, songDurMs: 10_000)
        XCTAssertEqual(ttmlLines.count, 2) // 1 vocal line + outro
        XCTAssertEqual(ttmlLines[0].agent, "v2")
        XCTAssertEqual(ttmlLines[0].words.count, 2)
        XCTAssertTrue(ttmlLines[1].instrumental)

        let plainLines = LyricsParser.synthesizePlainLines("Dòng một\nDòng hai\n\nDòng ba\nNguồn: LyricFind", songDurMs: 180_000)
        XCTAssertEqual(plainLines.filter { !$0.instrumental }.count, 3)
        XCTAssertTrue(plainLines.filter { !$0.instrumental }.allSatisfy { !$0.words.isEmpty && $0.endMs > $0.startMs })

        let plainNct = LyricsParser.decodeNctLrc(Data("[00:05.00]Xin chào\n[00:09.00]Thế giới".utf8))
        XCTAssertEqual(LyricsParser.parseLrc(plainNct ?? "").count, 2)

        // LRC pacing: long instrumental gaps insert mid-song and trailing outro instrumental breaks and cap word sweep duration.
        let gappedLrc = "[00:02.00]Sabe quebrar ficar por lá\n[00:22.00]Ou se eu não dissesse"
        let gappedLines = LyricsParser.finalizeLines(LyricsParser.parseLrc(gappedLrc), songDurMs: 120_000)
        XCTAssertEqual(gappedLines.count, 4) // line1 + mid instrumental + line2 + outro instrumental
        XCTAssertTrue(gappedLines[1].instrumental)
        XCTAssertTrue(gappedLines[3].instrumental)
        XCTAssertLessThanOrEqual(gappedLines[0].endMs - gappedLines[0].startMs, 6_200)
        XCTAssertLessThanOrEqual(gappedLines[2].endMs - gappedLines[2].startMs, 6_200)
    }

    func testOriginalRetimedSpeedEditParsingAndScaling() {
        let slowed = LyricsSpeedEdit.parseOriginalTitle("SABE QUEBRAR (Super Slowed)")
        XCTAssertEqual(slowed?.originalTitle, "SABE QUEBRAR")
        XCTAssertEqual(slowed?.edit, .slowed)

        let reverb = LyricsSpeedEdit.parseOriginalTitle("Apple Vines [Slowed + Reverb]")
        XCTAssertEqual(reverb?.originalTitle, "Apple Vines")
        XCTAssertEqual(reverb?.edit, .slowed)

        let sped = LyricsSpeedEdit.parseOriginalTitle("NIGHTCORE - Blinding Lights")
        XCTAssertEqual(sped?.originalTitle, "Blinding Lights")
        XCTAssertEqual(sped?.edit, .spedUp)

        XCTAssertNil(LyricsSpeedEdit.parseOriginalTitle("See Tình (Cucak Remix)"))
        XCTAssertNotNil(LyricsSpeedEdit.slowed.ratio(editDurationSec: 134, originalDurationSec: 107))
        XCTAssertNil(LyricsSpeedEdit.slowed.ratio(editDurationSec: 90, originalDurationSec: 107))
        XCTAssertNotNil(LyricsSpeedEdit.spedUp.ratio(editDurationSec: 85, originalDurationSec: 107))

        let base = [LyricLine(startMs: 10_000, endMs: 14_000, text: "Hello world",
                              words: [LyricWord(startMs: 10_000, durMs: 2_000, text: "Hello"),
                                      LyricWord(startMs: 12_000, durMs: 2_000, text: "world")])]
        let scaled = LyricsSpeedEdit.scaleLines(base, ratio: 1.25)
        XCTAssertEqual(scaled[0].startMs, 12_500)
        XCTAssertEqual(scaled[0].endMs, 17_500)
        XCTAssertEqual(scaled[0].words[1].startMs, 15_000)
        XCTAssertEqual(scaled[0].words[1].durMs, 2_500)
    }

    func testCaptionReflowFormatting() {
        func makeTokens(_ text: String, startMs: Int64 = 5_000, stepMs: Int64 = 280) -> [YtmEngine.CaptionToken] {
            text.split(whereSeparator: \.isWhitespace).enumerated().map { idx, part in
                let s = startMs + Int64(idx) * stepMs
                return YtmEngine.CaptionToken(text: String(part), startMs: s, endMs: s + stepMs - 20)
            }
        }

        // 1. 11-word sentence stays on 1 clean line, no orphan tail and no trailing period
        let single = YtmEngine.reflowCaptionTokens(
            makeTokens("Bao nhiêu đứa bu lại mong được cha dù chỉ một lần."),
            songDurMs: 30_000
        ).filter { !$0.instrumental }
        XCTAssertEqual(single.count, 1)
        XCTAssertEqual(single[0].text, "Bao nhiêu đứa bu lại mong được cha dù chỉ một lần")

        // 2. Sentence boundary never bleeds tail word ("mua.") into next sentence ("Đằng sau...")
        //    and long sentence splits evenly with capitalized line starts and no 1–3 word orphan tails.
        let sample = "không nên mua. Đằng sau câu nói cả mâm toàn phốt là thằng bất hiếu trả từ tay anh Trịnh Ngọc Quang anh Quang Ngọc Trịnh bà mía ngon hơn cả khô gà loại hai. Alo Vũ con chổi à?"
        let lines = YtmEngine.reflowCaptionTokens(makeTokens(sample), songDurMs: 60_000).filter { !$0.instrumental }
        XCTAssertEqual(lines.first?.text, "Không nên mua")
        XCTAssertTrue(lines.dropFirst().first?.text.hasPrefix("Đằng sau") == true)
        XCTAssertEqual(lines.last?.text, "Alo Vũ con chổi à?")
        for line in lines {
            XCTAssertFalse(line.text.hasSuffix("."))
            XCTAssertTrue(line.text.first?.isUppercase == true)
            for idx in 0..<(max(0, line.words.count - 1)) {
                XCTAssertLessThanOrEqual(line.words[idx].startMs + line.words[idx].durMs, line.words[idx + 1].startMs)
            }
        }

        // 3. Spotify-style lyric line breaks: capitalized line starts split cleanly without chopping phrases in half.
        let lyricStream = "Lời hứa trôi theo gió bay Chỉ còn những đêm dài Mình anh cứ ngóng trông em hoài Chẳng thể nào níu giữ bước chân em lại"
        let lyricLines = YtmEngine.reflowCaptionTokens(makeTokens(lyricStream), songDurMs: 60_000).filter { !$0.instrumental }
        XCTAssertEqual(lyricLines.map(\.text), [
            "Lời hứa trôi theo gió bay",
            "Chỉ còn những đêm dài",
            "Mình anh cứ ngóng trông em hoài",
            "Chẳng thể nào níu giữ bước chân em lại"
        ])
    }

    func testLyricsCloudClientMemoryCache() {
        let client = LyricsCloudClient()

        let lines = [
            LyricLine(startMs: 5_000, endMs: 8_000, text: "Cha tày rồi đúng không?", words: [
                LyricWord(startMs: 5_000, durMs: 500, text: "Cha"),
                LyricWord(startMs: 5_500, durMs: 500, text: "tày")
            ])
        ]
        client.saveMemoryLyrics(key: "yt:NKrBzHU_6Fk", lines: lines)
        let restored = client.readMemoryLyrics(key: "yt:NKrBzHU_6Fk")
        XCTAssertEqual(restored?.count, 1)
        XCTAssertEqual(restored?.first?.text, "Cha tày rồi đúng không?")

        client.saveMemoryPodcastOffset(episodeId: "ep_123", offsetSec: 34.5, positionSec: 90.0)
        let offset = client.readMemoryPodcastOffset(episodeId: "ep_123")
        XCTAssertEqual(offset?.offsetSec ?? 0, 34.5, accuracy: 0.001)
        XCTAssertEqual(offset?.positionSec ?? 0, 90.0, accuracy: 0.001)
    }

    func testPodcastTranscriptDisplayReflow() {
        let cues = [
            PodcastPreviewCue(start: 0, end: 5, text: "Chào bạn, người có lẽ đang có cả trăm tap suy nghĩ đang mở trong đầu cảm ơn"),
            PodcastPreviewCue(start: 5, end: 11, text: "bạn vì đã quyết định mở thêm 1 tab này nữa và dành lựa chọn đó cho mình. Mong"),
            PodcastPreviewCue(start: 11, end: 17, text: "rằng âm thanh từ chiếc táp này sẽ đủ dịu dàng để bạn có thể tạm thời lớn đi những"),
            PodcastPreviewCue(start: 17, end: 22, text: "thông báo tương tác khác. Nhá và mình là hêu cảm ơn bạn đã đến với"),
            PodcastPreviewCue(start: 22, end: 27, text: "podcast thứ 14 của mình, rất vui vì được gặp lại mọi"),
            PodcastPreviewCue(start: 27, end: 32, text: "người khá là sớm trong số podcast lần này.")
        ]
        let display = PodcastTranscriptDisplay(PodcastTranscriptDisplay.reflowCues(cues))
        XCTAssertFalse(display.lines.isEmpty)
        // Sentence boundary after "mình." must start a new line with "Mong rằng..."
        XCTAssertTrue(display.lines.contains { $0.text.hasPrefix("Mong rằng") })
        // No line should end with dangling "những", "mọi", or "Mong"
        for line in display.lines {
            let lastWord = line.text.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? ""
            XCTAssertFalse(["những", "mọi", "Mong"].contains(lastWord), "Dangling line end: \(line.text)")
            XCTAssertTrue(line.text.first?.isUppercase == true, "Line must start capitalized: \(line.text)")
            for idx in 0..<(max(0, line.words.count - 1)) {
                XCTAssertLessThanOrEqual(line.words[idx].startMs + line.words[idx].durMs, line.words[idx + 1].startMs)
            }
        }
        XCTAssertEqual(
            PodcastTranscriptDisplay.decodeHtmlEntities("That&#x27;s right. I didn&#x27;t think it&apos;s &quot;19&quot;."),
            "That's right. I didn't think it's \"19\"."
        )

        let hasShow = SpotifyPodcastShow(id: "sh1", title: "Have A Sip", publisher: "Vietcetera", artwork: nil)
        let hasEp = SpotifyPodcastEpisode(
            id: "ep1",
            title: "Podcaster The Tri Way: Lúc cảm thấy đã hiểu mình lại là lúc không hiểu gì",
            description: "",
            artwork: nil,
            durationMs: 5_790_000,
            releaseDate: "2026-05-15",
            explicit: false,
            show: hasShow
        )
        XCTAssertTrue(PodcastCaptionMatch.title(
            "Lúc cảm thấy đã hiểu mình lại là lúc không hiểu gì - The Tri Way | Have A Sip #220",
            for: hasEp
        ))
    }

    func testResolvedAudioQualityBadge() {
        let hiRes = ResolvedAudio(codec: "FLAC", lossless: true, bitDepth: 24, sampleRate: 48000)
        XCTAssertEqual(hiRes.qualityBadge(), "FLAC 24b/48.0k")

        let aac = ResolvedAudio(codec: "AAC", lossless: false, bitrateKbps: 128)
        XCTAssertEqual(aac.qualityBadge(), "AAC 128k")

        let offline = ResolvedAudio(codec: "FLAC", lossless: true, bitDepth: 16, sampleRate: 44100, isLocal: true)
        XCTAssertEqual(offline.qualityBadge(), "FLAC 16b/44.1k · Offline")
    }

    func testSpotifyStrictChunkUrlScanner() {
        let fakeJs = #"e=>({101:"search",102:"home-page"}[e]+"."+{"101":"a1b2c3d4","102":"deadbeef"}[e]+".js")"#
        let urls = SpotifyEngine.parseStrictChunkUrls(fakeJs)
        XCTAssertTrue(urls.contains("https://open.spotifycdn.com/cdn/build/web-player/search.a1b2c3d4.js"))
        XCTAssertTrue(urls.contains("https://open.spotifycdn.com/cdn/build/web-player/home-page.deadbeef.js"))
    }

    func testMergeLikedTracksPreservesLocalAndExcludesUnliked() {
        let local = [
            TrackItem(id: "yt:new1", title: "Local New", artist: "A"),
            TrackItem(id: "yt:dup", title: "Dup Local", artist: "B")
        ]
        let remote = [
            TrackItem(id: "yt:dup", title: "Dup Remote", artist: "B"),
            TrackItem(id: "yt:removed", title: "Removed", artist: "C"),
            TrackItem(id: "yt:keep", title: "Keep", artist: "D")
        ]
        let merged = PlayerStore.mergeLikedTracks(remote: remote, local: local, unlikedIds: ["yt:removed"])
        XCTAssertEqual(merged.map { $0.id }, ["yt:new1", "yt:dup", "yt:keep"])
        XCTAssertEqual(merged[1].title, "Dup Local")
    }

    func testYtmThumbUpscalerUpgradesGoogleAndYtimgUrls() {
        XCTAssertEqual(
            YtmEngine.upscaleThumb("https://lh3.googleusercontent.com/abc=w60-h60-l90-rj", px: 720),
            "https://lh3.googleusercontent.com/abc=w720-h720-l90-rj"
        )
        XCTAssertEqual(
            YtmEngine.upscaleThumb("https://yt3.ggpht.com/abc=s88-c-k-c0x00ffffff-no-rj", px: 720),
            "https://yt3.ggpht.com/abc=w720-h720-p-l90-rj"
        )
        XCTAssertEqual(
            YtmEngine.upscaleThumb("https://lh3.googleusercontent.com/x=w1440-h600-p-l90-rj", px: 720),
            "https://lh3.googleusercontent.com/x=w720-h720-l90-rj"
        )
        XCTAssertEqual(
            YtmEngine.upscaleThumb("https://i.ytimg.com/vi/abc123/mqdefault.jpg?sqp=-oaymwEW", px: 720),
            "https://i.ytimg.com/vi/abc123/hqdefault.jpg"
        )
        XCTAssertEqual(
            YtmEngine.upscaleThumb("https://i.scdn.co/image/ab67616d0000b2731234", px: 720),
            "https://i.scdn.co/image/ab67616d0000b2731234"
        )
    }

    func testJioSaavnDesEcbAndFoldedQueriesAndQqMusicBackwardCompat() throws {
        XCTAssertEqual(
            LosslessMatching.saavnDecryptUrl("iPPGVzyogeiPwpro65A0eUaQggN+8+J4mELBR5ZydMKU+KewMUhPxQ=="),
            "https://aac.saavncdn.com/123/test_96.mp4"
        )
        XCTAssertNil(LosslessMatching.saavnDecryptUrl("   "))
        XCTAssertNil(LosslessMatching.saavnDecryptUrl("not-valid-base64!!!"))

        let vnTrack = TrackItem(id: "sp:xr", title: "x\u{01B0}\u{01A1}ng r\u{1ED3}ng (intro)", artist: "Dangrangto, DONAL")
        let queries = LosslessMatching.buildQueries(vnTrack)
        XCTAssertTrue(queries.contains("x\u{01B0}\u{01A1}ng r\u{1ED3}ng (intro) Dangrangto"))
        XCTAssertTrue(queries.contains("xuong rong intro dangrangto"))

        let legacyJson = #"{"qualityMode":"AUTO_LOSSLESS","sourceQobuzHiRes":true}"#
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJson.utf8))
        XCTAssertTrue(decoded.sourceQqMusic)
        XCTAssertTrue(AudioSourceId.allCases.contains(.QQ_MUSIC))
    }

    @MainActor
    func testSearchHistoryRecordsQueriesTracksAndDeletesIndividually() {
        let t1 = TrackItem(id: "sp:1", title: "SECRET", artist: "TINH HA")
        let t2 = TrackItem(id: "yt:2", title: "Exit Sign", artist: "HIEUTHUHAI")

        var entries = PlayerStore.recordSearchQuery([], query: "secret")
        entries = PlayerStore.recordSearchTrack(entries, track: t1)
        entries = PlayerStore.recordSearchTrack(entries, track: t2)
        entries = PlayerStore.recordSearchQuery(entries, query: "SECRET")

        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries[0].query, "SECRET")
        XCTAssertEqual(entries[1].track?.id, "yt:2")
        XCTAssertEqual(entries[2].track?.id, "sp:1")

        let afterTrackRemove = PlayerStore.removeSearchEntry(entries, entry: RecentSearchEntry(track: t1))
        XCTAssertEqual(afterTrackRemove.count, 2)
        XCTAssertEqual(afterTrackRemove[0].query, "SECRET")
        XCTAssertEqual(afterTrackRemove[1].track?.id, "yt:2")

        let afterQueryRemove = PlayerStore.removeSearchEntry(afterTrackRemove, entry: RecentSearchEntry(query: "secret"))
        XCTAssertEqual(afterQueryRemove.count, 1)
        XCTAssertEqual(afterQueryRemove[0].track?.id, "yt:2")
    }

    func testAutoMixPlannerAndCurves() throws {
        let tail122 = BeatAnalysis(
            bpm: 122,
            confidence: 0.76,
            beatPhaseMs: 0,
            beatPeriodMs: 492,
            leadingSilenceMs: 0,
            trailingSilenceMs: 250,
            naturalFadeMs: 1000
        )
        let head126 = BeatAnalysis(
            bpm: 126,
            confidence: 0.72,
            beatPhaseMs: 120,
            beatPeriodMs: 476,
            leadingSilenceMs: 350,
            trailingSilenceMs: 0,
            naturalFadeMs: 0
        )
        let plan = AutoMixPlanner.planAutoMix(
            mode: .AUTOMIX,
            crossfadeSecs: 6,
            repeatOne: false,
            sequentialAlbum: false,
            tailA: tail122,
            headB: head126,
            remainingAMs: 16_000
        )
        XCTAssertEqual(plan.kind, .beatMatch)
        XCTAssertTrue(plan.matched)
        XCTAssertEqual(Double(plan.initialTempoRatio), Double(122.0 / 126.0), accuracy: 0.002)

        // Half-time / double-time: 140 -> 71 BPM => 70 / 71
        let tail140 = BeatAnalysis(bpm: 140, confidence: 0.75, beatPhaseMs: 0, beatPeriodMs: 428, leadingSilenceMs: 0, trailingSilenceMs: 0, naturalFadeMs: 1000)
        let head71 = BeatAnalysis(bpm: 71, confidence: 0.72, beatPhaseMs: 90, beatPeriodMs: 845, leadingSilenceMs: 200, trailingSilenceMs: 0, naturalFadeMs: 0)
        let halfPlan = AutoMixPlanner.planAutoMix(
            mode: .AUTOMIX,
            crossfadeSecs: 6,
            repeatOne: false,
            sequentialAlbum: false,
            tailA: tail140,
            headB: head71,
            remainingAMs: 16_000
        )
        XCTAssertEqual(halfPlan.kind, .beatMatch)
        XCTAssertEqual(Double(halfPlan.initialTempoRatio), Double(70.0 / 71.0), accuracy: 0.002)

        // Low confidence fallback keeps musical intro intact
        let lowConf = BeatAnalysis(bpm: 126, confidence: 0.05, beatPhaseMs: 120, beatPeriodMs: 476, leadingSilenceMs: 350, trailingSilenceMs: 0, naturalFadeMs: 0)
        let fb = AutoMixPlanner.planAutoMix(
            mode: .AUTOMIX,
            crossfadeSecs: 6,
            repeatOne: false,
            sequentialAlbum: false,
            tailA: tail122,
            headB: lowConf,
            remainingAMs: 16_000
        )
        XCTAssertEqual(fb.kind, .shortEqualPowerFallback)
        XCTAssertFalse(fb.matched)
        XCTAssertEqual(fb.entrySkipMs, 350)

        // Sequential album & Repeat One stay gapless
        XCTAssertEqual(
            AutoMixPlanner.planAutoMix(mode: .AUTOMIX, crossfadeSecs: 6, repeatOne: false, sequentialAlbum: true, tailA: tail122, headB: head126, remainingAMs: 16_000).kind,
            .gaplessSequentialAlbum
        )
        XCTAssertEqual(
            AutoMixPlanner.planAutoMix(mode: .AUTOMIX, crossfadeSecs: 6, repeatOne: true, sequentialAlbum: false, tailA: tail122, headB: head126, remainingAMs: 16_000).kind,
            .gaplessRepeatOne
        )

        // Overlap headroom + tempo glide
        let (ga, gb) = AutoMixPlanner.automixGains(0.5)
        XCTAssertTrue(ga + gb < 1.25)
        XCTAssertEqual(Double(AutoMixPlanner.automixTempoAt(0.3, initialRatio: 1.05)), 1.05, accuracy: 0.001)
        XCTAssertEqual(Double(AutoMixPlanner.automixTempoAt(1.0, initialRatio: 1.05)), 1.0, accuracy: 0.001)

        // Backward-compatible legacy settings migration
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"qualityMode":"AUTO_LOSSLESS"}"#.utf8))
        XCTAssertEqual(decoded.transitionMode, .AUTOMIX)
        XCTAssertEqual(decoded.crossfadeDurationSec, 5)
    }

    func testAutoMixTokenGuardsWideDeltaSequentialAlbumAndTransitionModes() throws {
        let tok = MixPrepareToken(fromId: "a", toId: "b", queueVersion: 11)
        XCTAssertEqual(tok, MixPrepareToken(fromId: "a", toId: "b", queueVersion: 11))
        XCTAssertNotEqual(tok, MixPrepareToken(fromId: "a", toId: "b", queueVersion: 12))
        XCTAssertNotEqual(tok, MixPrepareToken(fromId: "a", toId: "c", queueVersion: 11))

        let tail128 = BeatAnalysis(bpm: 128, confidence: 0.8, beatPeriodMs: 469)
        let head90 = BeatAnalysis(bpm: 90, confidence: 0.8, beatPeriodMs: 667, leadingSilenceMs: 250)
        let wide = AutoMixPlanner.planAutoMix(
            mode: .AUTOMIX,
            crossfadeSecs: 9,
            repeatOne: false,
            sequentialAlbum: false,
            tailA: tail128,
            headB: head90,
            remainingAMs: 2_300
        )
        XCTAssertEqual(wide.kind, .shortEqualPowerFallback)
        XCTAssertEqual(wide.initialTempoRatio, 1.0, accuracy: 0.001)
        XCTAssertLessThanOrEqual(wide.blendMs, 2_300)

        let t1 = TrackItem(id: "1", title: "Track 1", artist: "Artist A", album: "LP 1")
        let t2 = TrackItem(id: "2", title: "Track 2", artist: "Artist A", album: "LP 1")
        XCTAssertTrue(AutoMixPlanner.isSequentialAlbumPair(curr: t1, next: t2, shuffled: false))
        XCTAssertFalse(AutoMixPlanner.isSequentialAlbumPair(curr: t1, next: t2, shuffled: true))

        for mode in TransitionMode.allCases {
            let s = AppSettings(transitionMode: mode, crossfadeDurationSec: 8)
            let raw = try JSONEncoder().encode(s)
            let round = try JSONDecoder().decode(AppSettings.self, from: raw)
            XCTAssertEqual(round.transitionMode, mode)
            XCTAssertEqual(round.crossfadeDurationSec, 8)
        }
    }

    @MainActor
    func testPlayerEndsAndRestartsAtTheSameBoundaryForThreePasses() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let silence = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 176_400))
        silence.frameLength = silence.frameCapacity
        silence.floatChannelData?[0].update(repeating: 0, count: Int(silence.frameLength))
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: silence)
        }

        let engine = AudioPlayerEngine()
        defer { engine.stopImmediately(clearNowPlaying: true) }
        let finished = expectation(description: "Three one-second passes")
        var passes = 0
        engine.onEnded = { [weak engine] in
            guard let engine else { return }
            XCTAssertEqual(Double(engine.currentPositionMs), 1000, accuracy: 100)
            passes += 1
            if passes < 3 {
                engine.restartFromBeginning {}
            } else {
                finished.fulfill()
            }
        }
        engine.loadAndPlay(url: url, seekToMs: 0, speed: 1, normalizeVolume: false, isHls: false,
                           expectedDurationMs: 1000, track: TrackItem(id: "repeat-fixture"))
        await fulfillment(of: [finished], timeout: 25)
        XCTAssertEqual(passes, 3)
    }

    func testPlaybackDurationClampsRepeatedTimelineAndRestoredPosition() {
        let duration = PlaybackDuration.youtube(approxMs: 574_000, lengthSeconds: 191, fallbackMs: 0)
        XCTAssertEqual(duration, 191_000)
        for reported: Int64 in [191_000, 382_000, 574_000, 764_000] {
            XCTAssertEqual(PlaybackDuration.resolve(reportedMs: reported, expectedMs: duration), duration)
        }
        XCTAssertEqual(PlaybackDuration.resumePosition(405_000, durationMs: duration), 0)
        XCTAssertEqual(PlaybackDuration.resumePosition(duration, durationMs: duration), 0)
        XCTAssertEqual(PlaybackDuration.resumePosition(83_000, durationMs: duration), 83_000)
        XCTAssertEqual(PlaybackDuration.resumePosition(83_000, durationMs: 0), 83_000)
    }

    func testPlaybackDurationClampsYouTubeEstimatesButPreservesConfirmedLongMixes() {
        XCTAssertEqual(PlaybackDuration.youtube(approxMs: 382_000, lengthSeconds: nil, fallbackMs: 191_000), 191_000)
        XCTAssertEqual(PlaybackDuration.youtube(approxMs: 191_420, lengthSeconds: 191, fallbackMs: 0), 191_420)
        XCTAssertEqual(PlaybackDuration.youtube(approxMs: 574_000, lengthSeconds: 574, fallbackMs: 191_000), 574_000)
        XCTAssertEqual(PlaybackDuration.youtube(approxMs: nil, lengthSeconds: 3600, fallbackMs: 0), 3_600_000)
        XCTAssertEqual(PlaybackDuration.youtube(approxMs: nil, lengthSeconds: .max, fallbackMs: 0), 0)
    }

    func testPlaybackDurationClampsDoubledFragmentedMp4Duration() {
        // 3:19 track (199s) reported as 6:38 (398s) by AVPlayer on YouTube fMP4 itag 140
        XCTAssertEqual(PlaybackDuration.resolve(reportedMs: 398_000, expectedMs: 199_000), 199_000)
        // Short 10s track doubled to 20s
        XCTAssertEqual(PlaybackDuration.resolve(reportedMs: 20_000, expectedMs: 10_000), 10_000)
        // Normal slight variance (e.g. FLAC master 4s longer than metadata) keeps reported duration
        XCTAssertEqual(PlaybackDuration.resolve(reportedMs: 203_000, expectedMs: 199_000), 203_000)
        // Missing reported or expected durations fall back cleanly
        XCTAssertEqual(PlaybackDuration.resolve(reportedMs: 0, expectedMs: 199_000), 199_000)
        XCTAssertEqual(PlaybackDuration.resolve(reportedMs: 210_000, expectedMs: 0), 210_000)
    }

    func testSpotifyHomeShelfPodcastPhrasesTranslateBeforeDynamicPrefixes() {
        for label in ["Similar to your listening", "Tương tự your listening", "More like your listening history", "Similar to your listening history"] {
            XCTAssertEqual(SpotifyEngine.localizeHomeTitle(label), "Tương tự nội dung bạn đã nghe")
        }
        XCTAssertEqual(SpotifyEngine.localizeHomeTitle("Popular with listeners of Monsieur Tuna"),
                       "Phổ biến với người nghe Monsieur Tuna")
        XCTAssertEqual(SpotifyEngine.localizeHomeTitle("Similar to Your Favorite Show"), "Tương tự Your Favorite Show")
    }

    func testSpotifyHomeShelfMergingAndVietnameseLocalization() {
        let shelves = [
            ShelfItem(title: "Recently played", cards: [
                CardItem(title: "Happy Hits!", subtitle: "Spotify", kind: "playlist", id: "pl1")
            ]),
            ShelfItem(title: "More like Shiki", cards: [
                CardItem(title: "V-Pop", subtitle: "Spotify", kind: "playlist", id: "pl2"),
                CardItem(title: "Hip-hop Việt", subtitle: "Spotify", kind: "playlist", id: "pl3")
            ]),
            ShelfItem(title: "More like Shiki", cards: [
                CardItem(title: "Shiki Radio", subtitle: "Spotify", kind: "playlist", id: "pl4"),
                CardItem(title: "Hip-hop Việt", subtitle: "Spotify", kind: "playlist", id: "pl3")
            ]),
            ShelfItem(title: "Made For You", cards: [
                CardItem(title: "Heartbreak Mix", subtitle: "Spotify", kind: "playlist", id: "pl5")
            ]),
            ShelfItem(title: "Dành cho bạn", cards: [
                CardItem(title: "Sad Mix", subtitle: "Spotify", kind: "playlist", id: "pl6")
            ]),
            ShelfItem(title: "Fresh new music", cards: [
                CardItem(title: "Obito", subtitle: "Artist", kind: "artist", id: "ar1", round: true)
            ]),
            ShelfItem(title: "Today's biggest hits", cards: [
                CardItem(title: "Viral Hits", subtitle: "Spotify", kind: "playlist", id: "pl7")
            ]),
            ShelfItem(title: "Based on your recent listening", cards: [
                CardItem(title: "Hot Hits Vietnam", subtitle: "Spotify", kind: "playlist", id: "pl8")
            ]),
            ShelfItem(title: "Focus", cards: [
                CardItem(title: "lofi beats", subtitle: "Spotify", kind: "playlist", id: "pl9")
            ])
        ]

        let merged = SpotifyEngine.mergeHomeShelves(shelves)
        XCTAssertEqual(merged.map(\.title), [
            "Nghe gần đây",
            "Tương tự Shiki",
            "Dành cho bạn",
            "Nhạc mới phát hành",
            "Bản hit lớn nhất hôm nay",
            "Dựa trên nhạc bạn nghe gần đây",
            "Tập trung"
        ])
        XCTAssertEqual(merged[1].cards.map(\.id), ["pl2", "pl3", "pl4"])
        XCTAssertEqual(merged[2].cards.map(\.id), ["pl5", "pl6"])
        XCTAssertEqual(merged[3].cards.first?.subtitle, "Nghệ sĩ")
    }

    func testSpotifyPodcastTranscriptReadsWrappedSentenceAndPublisherSegments() {
        let wrapped = Data(#"{"transcript":{"sections":[{"text":{"sentence":{"startTimeMs":1250,"endTimeMs":3000,"text":"Hello"}}}]}}"#.utf8)
        let sentences = SpotifyEngine.parsePodcastTranscript(data: wrapped)
        XCTAssertEqual(sentences, [PodcastPreviewCue(start: 1.25, end: 3, text: "Hello")])
        let segments = Data(#"{"segments":[{"start":2,"end":3,"text":"Welcome"},{"start":7,"end":2,"text":"Invalid"}]}"#.utf8)
        XCTAssertEqual(SpotifyEngine.parsePodcastTranscript(data: segments), [PodcastPreviewCue(start: 2, end: 3, text: "Welcome")])
    }

    func testSpotifyPodcastTranscriptHandlesNestedMillisecondsAndAlternateLinks() {
        let json = #"{"data":{"transcript":{"segments":[{"start_ms":250,"text":"Hello"},{"startTimeMs":1500,"endMs":3000,"body":"World"}]}}}"#
        let cues = SpotifyEngine.parsePodcastTranscript(data: Data(json.utf8))
        XCTAssertEqual(cues, [.init(start: 0.25, end: 1.5, text: "Hello"), .init(start: 1.5, end: 3, text: "World")])
        let urls = SpotifyEngine.transcriptURLs(in: ["transcript": ["variants": [
            ["url": "https://example.org/a"], ["url": "https://example.org/a"],
            ["url": "http://example.org/b"], ["cdnUrl": "https://example.org/c"]
        ]]])
        XCTAssertEqual(urls.map(\.lastPathComponent), ["a", "c"])
    }

    func testSpotifyPodcastTranscriptReadsPublisherSeconds() {
        let json = #"{"segments":[{"startTime":1.25,"endTime":4,"body":"Hello"},{"startTime":9,"endTime":2,"body":"Invalid"}]}"#
        XCTAssertEqual(SpotifyEngine.parsePodcastTranscript(data: Data(json.utf8)),
                       [PodcastPreviewCue(start: 1.25, end: 4, text: "Hello")])
    }

    func testSpotifyPodcastTranscriptUsesSentenceTimingAndOmittedZero() {
        let data = Data("""
        {"section":[
          {"text":{"sentence":{"text":"Opening"}}},
          {"text":{"sentence":{"startMs":1800,"endMs":2500,"text":"Second"}}},
          {"startMs":3200,"text":{"sentence":{"startMs":0,"text":"Third"}}},
          {"startMs":4000,"text":{"sentence":{"startMs":4500,"text":"Fourth"}}}
        ]}
        """.utf8)
        let cues = SpotifyEngine.parsePodcastTranscript(data: data)
        XCTAssertEqual(cues.map(\.start), [0, 1.8, 3.2, 4.5])
        XCTAssertEqual(cues.dropFirst().first?.end, 2.5)
    }

    func testSpotifyPodcastTranscriptParsingSupportsReadAlongJsonAndWebVtt() {
        let json = """
        {
          "section": [
            {"startMs": 0, "text": {"sentence": {"text": "Xin chào các bạn"}}},
            {"startMs": 4500, "text": {"sentence": {"text": "Hôm nay kể chuyện ma"}}}
          ]
        }
        """
        let cues = SpotifyEngine.parsePodcastTranscript(data: Data(json.utf8), durationMs: 12_000)
        guard cues.count == 2 else { return XCTFail("Expected two transcript cues") }
        XCTAssertEqual(cues[0].text, "Xin chào các bạn")
        XCTAssertEqual(cues[0].start, 0, accuracy: 0.01)
        XCTAssertEqual(cues[0].end, 4.5, accuracy: 0.01)
        XCTAssertEqual(cues[1].text, "Hôm nay kể chuyện ma")
        XCTAssertEqual(cues[1].end, 12.0, accuracy: 0.01)

        let vtt = """
        WEBVTT

        00:00:01.000 -->   00:00:04.500 align:start
        Câu đầu tiên

        00:00:05.000 --> 00:00:09.000
        Câu thứ hai
        """
        let vttCues = SpotifyEngine.parsePodcastTranscript(data: Data(vtt.utf8))
        guard vttCues.count == 2 else { return XCTFail("Expected two WebVTT cues") }
        XCTAssertEqual(vttCues[0].text, "Câu đầu tiên")
        XCTAssertEqual(vttCues[0].end, 4.5, accuracy: 0.01)
        XCTAssertEqual(vttCues[1].start, 5.0, accuracy: 0.01)
    }
}
