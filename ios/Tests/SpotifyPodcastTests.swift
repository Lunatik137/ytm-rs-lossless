import XCTest
@testable import YtmRsLossless

final class SpotifyPodcastTests: XCTestCase {
    func testLibrarySubtitleIncludesPublisherOnlyWhenAvailable() {
        let show = SpotifyPodcastShow(id: "a", title: "Video", publisher: " Monsieur Tuna ", artwork: nil)
        XCTAssertEqual(show.librarySubtitle, "Podcast · Monsieur Tuna")
        let unknown = SpotifyPodcastShow(id: "b", title: "Video", publisher: "  ", artwork: nil)
        XCTAssertEqual(unknown.librarySubtitle, "Podcast")
    }

    func testFollowingFromLibraryShowsSelectionFirstAndUnfollowingKeepsOtherShows() {
        let a = SpotifyPodcastShow(id: "a", title: "A", publisher: "", artwork: nil)
        let b = SpotifyPodcastShow(id: "b", title: "B", publisher: "", artwork: nil)
        let c = SpotifyPodcastShow(id: "c", title: "C", publisher: "", artwork: nil)
        let initial = SpotifyPodcastShow.updatingLibrary([], with: [a], following: true)
        XCTAssertEqual(initial, [a])
        let shows = SpotifyPodcastShow.updatingLibrary(initial, with: [b, c, b], following: true)
        XCTAssertEqual(shows, [b, c, a])
        XCTAssertEqual(SpotifyPodcastShow.updatingLibrary(shows, with: [c], following: false), [b, a])
    }

    func testClipStartsNearPlayheadAndHandlesCannotCross() throws {
        var range = PodcastClipRange(position: 98, duration: 100)
        XCTAssertEqual(range.start, 85)
        XCTAssertEqual(range.end, 100)
        range.trimStart(to: 108)
        XCTAssertEqual(range.start, 99)
        range.trimEnd(to: 50, duration: 100)
        XCTAssertEqual(range.end, 100)
        let clip = SavedPodcastClip(episodeID: "episode", isPreview: true, range: range)
        XCTAssertEqual(try JSONDecoder().decode(SavedPodcastClip.self, from: JSONEncoder().encode(clip)), clip)
    }

    func testPlaylistQueueIncludesOnlyPlaylistEpisodesOnceFromSelectedPosition() {
        func episode(_ id: String, video: Bool) -> SpotifyPodcastEpisode {
            SpotifyPodcastEpisode(id: id, title: id, description: "", artwork: nil, durationMs: 0,
                                  releaseDate: "", explicit: false, show: nil, videoAvailable: video)
        }
        let audio = episode("a", video: false)
        let video = episode("b", video: true)
        let last = episode("c", video: false)
        let playlist = [audio, video, last, video, audio]
        var queue = PodcastPlaybackQueue(current: video, playlist: playlist)
        XCTAssertTrue(queue.startsInAudioMode)
        XCTAssertFalse(PodcastPlaybackQueue(current: video).startsInAudioMode)
        XCTAssertEqual(queue.upcoming.map(\.id), ["c", "a"])
        XCTAssertEqual(queue.take(id: "c"), last)
        XCTAssertEqual(queue.goBack(), video)
        XCTAssertEqual(PodcastPlaybackQueue(current: last, playlist: [audio, video, last]).upcoming, [audio, video])
        XCTAssertTrue(PodcastPlaybackQueue(current: audio, playlist: [audio]).upcoming.isEmpty)
    }

    func testRelatedShortsKeepVideoOrderWithoutConsumingPlaybackQueue() {
        func episode(_ id: String, video: Bool = true) -> SpotifyPodcastEpisode {
            SpotifyPodcastEpisode(id: id, title: id, description: "", artwork: nil, durationMs: 0,
                                  releaseDate: "", explicit: false, show: nil, videoAvailable: video)
        }
        var queue = PodcastPlaybackQueue(current: episode("current"))
        queue.append([episode("audio", video: false), episode("a"), episode("b"), episode("c"), episode("d")],
                     videoSession: false)
        let before = queue.upcoming
        let videos = queue.relatedShorts(currentID: "current", recommendations: [
            episode("current"), episode("b"), episode("audio2", video: false), episode("new")
        ])
        XCTAssertEqual(videos.map(\.id), ["a", "b", "c", "new", "d"])
        XCTAssertEqual(queue.upcoming, before)
    }

    func testPodcastQueueUsesTheReorderedNextEpisodeAndDoesNotReinsertPlayedEpisodes() throws {
        func episode(_ id: String, video: Bool?) -> SpotifyPodcastEpisode {
            SpotifyPodcastEpisode(id: id, title: id, description: "", artwork: nil, durationMs: 100_000,
                                  releaseDate: "", explicit: false, show: nil, videoAvailable: video)
        }
        let current = episode("current", video: true)
        let first = episode("first", video: true)
        let second = episode("second", video: nil)
        let audio = episode("audio", video: false)
        var queue = PodcastPlaybackQueue(current: current)
        queue.append([current, first, first, second, audio], videoSession: true)
        queue.move(from: 1, to: 0)
        let next = try XCTUnwrap(queue.upcoming.first)
        XCTAssertEqual(queue.take(id: next.id)?.id, second.id)
        queue.append([second, first], videoSession: true)
        XCTAssertEqual(queue.upcoming.map(\.id), [first.id])
        XCTAssertEqual(queue.goBack()?.id, current.id)
        XCTAssertNil(queue.goBack())
        XCTAssertEqual(queue.upcoming.map(\.id), [second.id, first.id])
    }
    private let showID = "1234567890123456789012"
    private let episodeID = "abcdefghijklmnopqrstuv"

    func testBookmarkRestoresOnlyLatestEpisodeWithModeAndBackgroundPosition() throws {
        let episode = SpotifyPodcastEpisode(id: episodeID, title: "Episode", description: "", artwork: nil,
                                            durationMs: 100_000, releaseDate: "", explicit: false, show: nil)
        let first = PodcastPlaybackProgress(positionMs: 12_000, durationMs: 100_000, paused: false, buffering: false)
        let history = try XCTUnwrap(SpotifyPodcastListeningEntry.updating([], episode: episode, progress: first))
        let last = PodcastPlaybackProgress(positionMs: 13_100, durationMs: 100_000, paused: false, buffering: false)
        XCTAssertNil(SpotifyPodcastListeningEntry.updating(history, episode: episode, progress: last))
        let flushed = try XCTUnwrap(SpotifyPodcastListeningEntry.updating(history, episode: episode, progress: last, force: true))
        let data = try JSONEncoder().encode(PodcastPlaybackBookmark(episodeID: episodeID, audioOnly: true))
        let bookmark = try JSONDecoder().decode(PodcastPlaybackBookmark.self, from: data)
        XCTAssertTrue(bookmark.audioOnly)
        XCTAssertEqual(bookmark.restoredEntry(in: flushed)?.resumePositionMs, 13_100)
        XCTAssertNil(bookmark.restoredEntry(in: []))
        XCTAssertNil(PodcastPlaybackBookmark(episodeID: "other", audioOnly: false).restoredEntry(in: flushed))
    }

    func testRecentDaysSortLocalDatesAndKeepUndatedItemsLast() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 7 * 3600)!
        let midnight = Date(timeIntervalSince1970: 17 * 3600)
        let dates: [Date?] = [nil, midnight.addingTimeInterval(-1), midnight, midnight.addingTimeInterval(4)]
        let days = SpotifyRecentDay.grouped(Array(dates.indices), calendar: calendar) { dates[$0] }
        XCTAssertEqual(days.map { $0.items }, [[3, 2], [1], [0]])
        XCTAssertNil(days.last?.id)
    }

    func testListeningHistoryKeepsRealProgressWithoutPersistingPreviewURLs() throws {
        let url = URL(string: "https://media.example.org/preview.mp4")!
        let episode = SpotifyPodcastEpisode(id: episodeID, title: "Episode", description: "", artwork: nil,
                                          durationMs: 100_000, releaseDate: "", explicit: false, show: nil,
                                          previewURL: url, videoPreview: true)
        let paused = PodcastPlaybackProgress(positionMs: 12_000, durationMs: 100_000, paused: true, buffering: false)
        XCTAssertNil(SpotifyPodcastListeningEntry.updating([], episode: episode, progress: paused))

        let playing = PodcastPlaybackProgress(positionMs: 12_000, durationMs: 100_000, paused: false, buffering: false)
        let history = try XCTUnwrap(SpotifyPodcastListeningEntry.updating([], episode: episode, progress: playing))
        let entry = try XCTUnwrap(history.first)
        XCTAssertNotNil(entry.playedAt)
        var legacy = entry
        legacy.playedAt = nil
        let data = try JSONEncoder().encode(legacy)
        let restored = try JSONDecoder().decode(SpotifyPodcastListeningEntry.self, from: data)
        XCTAssertNil(restored.playedAt)
        XCTAssertEqual(restored.resumePositionMs, entry.resumePositionMs)
        XCTAssertEqual(entry.resumePositionMs, 12_000)
        XCTAssertEqual(entry.fraction, 0.12, accuracy: 0.001)
        XCTAssertTrue(entry.episode.hasVideo)
        XCTAssertNil(entry.episode.previewURL)
        XCTAssertNil(SpotifyPodcastListeningEntry.updating(history, episode: episode, progress: playing))

        let completion = PodcastPlaybackProgress(positionMs: 100_000, durationMs: 100_000, paused: true, buffering: false)
        XCTAssertEqual(SpotifyPodcastListeningEntry.updating(history, episode: episode, progress: completion)?.first?.resumePositionMs, 0)
    }

    func testShortsPreferSpotifyHomeVideoOrderOverPublicChartFallback() {
        func episode(_ id: String, video: Bool = true) -> SpotifyPodcastEpisode {
            SpotifyPodcastEpisode(id: id, title: id, description: "", artwork: nil, durationMs: 0,
                                  releaseDate: "", explicit: false, show: nil, videoAvailable: video)
        }

        var feed = SpotifyPodcastFeed(
            episodes: [episode("chart"), episode("home-a"), episode("home-b"), episode("audio", video: false)],
            fromHome: true,
            sections: [.init(id: "home-0", title: "Episodes you might like", episodeIDs: ["audio", "home-b", "home-a"]),
                       .init(id: "home-1", title: "Similar to your interests", episodeIDs: ["home-b"])])

        XCTAssertEqual(feed.recommendedShorts.map(\.id), ["home-b", "home-a"])
        feed.sections = [.init(id: "home-0", title: "Episodes you might like", episodeIDs: ["audio"])]
        XCTAssertEqual(feed.recommendedShorts.map(\.id), ["chart", "home-a", "home-b"])
    }

    func testBackgroundAudioRecoveryIsBriefAndNeverOverridesAnExplicitPause() {
        let playing = PodcastPlaybackProgress(positionMs: 12_000, durationMs: 90_000, paused: false, buffering: false)
        let paused = PodcastPlaybackProgress(positionMs: 12_100, durationMs: 90_000, paused: true, buffering: false)
        var recovery = PodcastBackgroundPlayback()
        recovery.prepare(paused, at: 0)
        XCTAssertFalse(recovery.shouldResume(paused, at: 1))
        recovery.prepare(playing, at: 2)
        XCTAssertFalse(recovery.shouldResume(playing, at: 2.1))
        XCTAssertTrue(recovery.shouldResume(paused, at: 2.2))
        XCTAssertFalse(recovery.shouldResume(paused, at: 2.3))
        recovery.prepare(playing, at: 3)
        recovery.cancel()
        XCTAssertFalse(recovery.shouldResume(paused, at: 3.1))
        recovery.prepare(playing, at: 4)
        XCTAssertFalse(recovery.shouldResume(paused, at: 7))
        recovery.prepare(playing, at: 8)
        XCTAssertFalse(recovery.shouldResume(.init(positionMs: 90_000, durationMs: 90_000, paused: true, buffering: false), at: 8.1))
    }

    func testTranscriptPositionAdvancesOnlyDuringPlaybackAndStopsAtDuration() {
        let active = PodcastPlaybackProgress(positionMs: 2_000, durationMs: 3_000, paused: false, buffering: false)
        XCTAssertEqual(active.estimatedPosition(after: 0.25), 2.25)
        XCTAssertEqual(active.estimatedPosition(after: 2), 3)
        for paused in [true, false] {
            let idle = PodcastPlaybackProgress(positionMs: 2_000, durationMs: 3_000, paused: paused, buffering: !paused)
            XCTAssertEqual(idle.estimatedPosition(after: 0.25), 2)
        }
    }

    func testTranscriptUsesLyricMillisecondsAndKeepsSeekTimeIndependentOfOffset() throws {
        let cue = PodcastPreviewCue(start: 2.125, end: 4.5, text: "  Xin chào  ")
        let line = try XCTUnwrap(cue.lyricLine)
        XCTAssertEqual(line.text, "Xin chào")
        XCTAssertEqual(line.endMs, 4500)
        XCTAssertEqual(line.words.count, 2)
        XCTAssertEqual(line.words.first?.startMs, 2125)
        XCTAssertEqual(line.words.last.map { $0.startMs + $0.durMs }, 4500)
        let lyrics = LyricsResponse(lines: [line])
        XCTAssertNil(lyrics.activeLineIndex(at: 1925))
        XCTAssertEqual(lyrics.activeLineIndex(at: 1925 + 200), 0)
        XCTAssertEqual(Double(line.startMs) / 1000, cue.start)
        XCTAssertNil(PodcastPreviewCue(start: .nan, end: 1, text: "Invalid").lyricLine)
        XCTAssertNil(PodcastPreviewCue(start: 2, end: 1, text: "Invalid").lyricLine)
    }

    func testPreviewSpeechShowsThePhraseAtThePlayheadAndClearsDuringSilence() {
        let phrases = PodcastPreviewCue.phrases(from: [
            .init(start: 0.3, end: 0.6, text: "Xin"),
            .init(start: 0.6, end: 0.9, text: "chào"),
            .init(start: 1.8, end: 2.2, text: "bạn")
        ])
        XCTAssertEqual(phrases.first?.lyricLine?.words.map(\.startMs), [300, 600])
        XCTAssertEqual(PodcastPreviewCue.text(at: 0.7, in: phrases), "Xin chào")
        XCTAssertEqual(PodcastPreviewCue.text(at: 1.2, in: phrases), "")
        XCTAssertEqual(PodcastPreviewCue.text(at: 1.9, in: phrases), "bạn")
        XCTAssertEqual(PodcastPreviewCue.text(at: 2.2, in: phrases), "")
    }

    func testFollowerCountComesFromFollowerMetadataRatherThanRatings() {
        let show: [String: Any] = ["id": showID, "name": "Podcast",
                                   "rating": ["averageRating": ["totalRatings": 300]]]
        XCTAssertNil(SpotifyPodcastPayload.show(show)?.followerCount)
        var withFollowers = show
        withFollowers["followers"] = ["total": 1200]
        XCTAssertEqual(SpotifyPodcastPayload.show(withFollowers)?.followerCount, 1200)
    }

    func testVideoPreviewSkipsInvalidPrimaryAndPreservesAudioFallback() throws {
        let video = "https://media.example.org/preview.mp4"
        let audio = "https://media.example.org/preview.mp3"
        let row: [String: Any] = [
            "id": episodeID, "name": "Episode", "videoPreview": ["url": ""],
            "preview": ["video": ["url": "invalid"]],
            "mediaPreview": ["video": ["url": video]], "audioPreview": audio
        ]
        let episode = try XCTUnwrap(SpotifyPodcastPayload.episode(row))
        XCTAssertEqual(episode.shortVideoURL?.absoluteString, video)
        XCTAssertEqual(episode.audioPreviewURL?.absoluteString, audio)
        let progress = PodcastPlaybackProgress(positionMs: 12_000, durationMs: 100_000, paused: false, buffering: false)
        let history = try XCTUnwrap(SpotifyPodcastListeningEntry.updating([], episode: episode, progress: progress))
        XCTAssertNil(history.first?.episode.audioPreviewURL)
    }

    func testAudioPreviewUsesAlternateFieldsWhenPrimaryURLIsMissingOrInvalid() {
        let audio = "https://media.example.org/preview.mp3"
        var row: [String: Any] = ["id": episodeID, "name": "Episode", "preview": ["audio": ["url": ""]]]
        row["mediaPreview"] = ["audio": ["url": audio]]
        XCTAssertEqual(SpotifyPodcastPayload.episode(row)?.previewURL?.absoluteString, audio)
        row["mediaPreview"] = nil
        row["audioPreview"] = ["url": audio]
        XCTAssertEqual(SpotifyPodcastPayload.episode(row)?.previewURL?.absoluteString, audio)
        row["audioPreview"] = nil
        row["audio_preview_url"] = audio
        XCTAssertEqual(SpotifyPodcastPayload.episode(row)?.previewURL?.absoluteString, audio)
    }

    func testShortsNeverUseAnAudioPreviewEvenWhenSpotifyListsTheEpisodeAsVideo() throws {
        let audio = "https://media.example.org/preview.mp3"
        let video = "https://media.example.org/preview.mp4"
        let base: [String: Any] = ["id": episodeID, "name": "Episode", "mediaTypes": ["VIDEO"]]
        var metadataOnly = base
        metadataOnly["preview"] = ["audio": ["url": audio]]

        let episode = try XCTUnwrap(SpotifyPodcastPayload.episode(metadataOnly))
        XCTAssertTrue(episode.hasVideo)
        XCTAssertEqual(episode.previewURL?.absoluteString, audio)
        XCTAssertNil(episode.shortVideoURL)

        var playable = base
        playable["preview"] = ["audio": ["url": audio], "video": ["url": video]]
        XCTAssertEqual(SpotifyPodcastPayload.episode(playable)?.shortVideoURL?.absoluteString, video)
    }

    func testShortSwipeAdvancesOnePageAndIgnoresScrubbingAndSmallDrags() {
        XCTAssertEqual(PodcastShortSwipe.step(vertical: -30, horizontal: 4, projected: -400, height: 800), 1)
        XCTAssertEqual(PodcastShortSwipe.step(vertical: 270, horizontal: 32, projected: 290, height: 800), -1)
        XCTAssertEqual(PodcastShortSwipe.step(vertical: 30, horizontal: 200, projected: 500, height: 800), 0)
        XCTAssertEqual(PodcastShortSwipe.step(vertical: -30, horizontal: 3, projected: -40, height: 800), 0)
        XCTAssertEqual(PodcastShortSwipe.step(vertical: -30, horizontal: 3, projected: 400, height: 800), 0)
    }

    func testDiscoveryAlternatesPlayableVideoAndAudioWithoutDuplicates() {
        func episode(_ id: String, video: Bool = false) -> SpotifyPodcastEpisode {
            SpotifyPodcastEpisode(id: id, title: id, description: "", artwork: nil, durationMs: 0,
                                  releaseDate: "", explicit: false, show: nil, videoPreview: video)
        }
        let audio = episode("audio")
        let feed = SpotifyPodcastFeed(episodes: [audio, episode("second-audio"), audio,
                                                 episode("video", video: true), episode("extra-audio")])

        XCTAssertEqual(SpotifyPodcastFeed.interleave(feed.episodes).map(\.id),
                       ["video", "audio", "second-audio", "extra-audio"])
    }

    func testDiscoveryKeepsProviderSectionTitleAndInsertsShortsBetweenEpisodes() {
        let clip = URL(string: "https://media.example.org/preview.mp4")!
        func episode(_ id: String, video: Bool = false) -> SpotifyPodcastEpisode {
            SpotifyPodcastEpisode(id: id, title: id, description: "", artwork: nil, durationMs: 0,
                                  releaseDate: "", explicit: false, show: nil, previewURL: video ? clip : nil,
                                  videoPreview: video)
        }
        let section = SpotifyPodcastSection(id: "home-0", title: "Because you listened to Example",
                                            episodeIDs: ["audio", "video", "extra"])
        let feed = SpotifyPodcastFeed(episodes: [episode("audio"), episode("video", video: true), episode("extra")],
                                      fromHome: true, sections: [section])

        XCTAssertEqual(feed.discoveryRows.map(\.id), ["section-home-0", "episode-video", "episode-audio", "shorts", "episode-extra"])
        XCTAssertEqual(feed.videos.map(\.id), ["video"])
        if case .header(let header) = feed.discoveryRows.first {
            XCTAssertEqual(header.title, section.title)
        } else {
            XCTFail("Expected the provider section")
        }
    }

    func testPodcastMiniPlayerAndRemoteSeekUseTheSameTimeline() {
        let loaded = PodcastPlaybackSnapshot(position: 5, duration: 10, playing: true, ready: true)
        XCTAssertEqual(loaded.fraction, 0.5)
        XCTAssertEqual(loaded.seekTarget(loaded.position - 15), 0)
        XCTAssertEqual(loaded.seekTarget(loaded.position + 15), 10)
        XCTAssertEqual(loaded.seekTarget(4.25), 4.25)
        XCTAssertNil(loaded.seekTarget(.nan))
        let loading = PodcastPlaybackSnapshot(position: 5, duration: 0, playing: false, ready: false)
        XCTAssertEqual(loading.fraction, 0)
        XCTAssertNil(loading.seekTarget(5))
    }

    func testVideoTapRevealsHiddenToolsWithoutInterruptingPlayback() {
        let playing = PodcastPlaybackSnapshot(position: 5, duration: 60, playing: true, ready: true)
        XCTAssertFalse(playing.shouldToggleOnVideoTap(controlsVisible: false))
        XCTAssertTrue(playing.shouldToggleOnVideoTap(controlsVisible: true))

        let paused = PodcastPlaybackSnapshot(position: 5, duration: 60, playing: false, ready: true)
        XCTAssertTrue(paused.shouldToggleOnVideoTap(controlsVisible: false))
        let loading = PodcastPlaybackSnapshot(position: 0, duration: 0, playing: false, ready: false)
        XCTAssertFalse(loading.shouldToggleOnVideoTap(controlsVisible: true))
    }

    func testAutomaticPiPRequiresActivePlayback() {
        func canStart(paused: Bool = false, buffering: Bool = false, duration: Int = 60000) -> Bool {
            PodcastPlaybackProgress(positionMs: 0, durationMs: duration, paused: paused, buffering: buffering)
                .canStartAutomaticPiP
        }
        XCTAssertTrue(canStart())
        XCTAssertFalse(canStart(paused: true))
        XCTAssertFalse(canStart(buffering: true))
        XCTAssertFalse(canStart(duration: 0))
    }

    func testShortsAdvanceAtTheEndOfAFullEpisodeButNotAtTheEndOfATrailer() {
        func progress(_ position: Int, _ duration: Int, paused: Bool = false) -> PodcastPlaybackProgress {
            .init(positionMs: position, durationMs: duration, paused: paused, buffering: false)
        }
        XCTAssertFalse(progress(30_000, 30_000).finishedEpisode(expectedDurationMs: 300_000, previous: nil))
        XCTAssertFalse(progress(299_400, 300_000, paused: true).finishedEpisode(expectedDurationMs: 300_000, previous: nil))
        XCTAssertTrue(progress(300_000, 300_000).finishedEpisode(expectedDurationMs: 300_000, previous: nil))
        XCTAssertTrue(progress(0, 300_000, paused: true).finishedEpisode(expectedDurationMs: 300_000,
                                                                         previous: progress(299_500, 300_000)))
    }

    func testManualPreviewKeepsFocusUntilCardScrollsOutOfView() {
        var frames = ["selected": CGRect(x: 0, y: -100, width: 300, height: 200),
                      "center": CGRect(x: 0, y: 120, width: 300, height: 250)]
        XCTAssertEqual(PodcastFeedFocus.episode(in: frames, viewportHeight: 500, manualID: "selected"), "selected")
        frames["selected"] = CGRect(x: 0, y: -200, width: 300, height: 200)
        XCTAssertEqual(PodcastFeedFocus.episode(in: frames, viewportHeight: 500, manualID: "selected"), "center")
        XCTAssertNil(PodcastFeedFocus.episode(in: [:], viewportHeight: 500, manualID: "selected"))
    }

    func testFeedAutoplayIsAvailableWithAMinimizedPlayer() {
        XCTAssertTrue(PodcastFeedFocus.allowsPreview(hasPlayer: false, minimized: false))
        XCTAssertFalse(PodcastFeedFocus.allowsPreview(hasPlayer: true, minimized: false))
        XCTAssertTrue(PodcastFeedFocus.allowsPreview(hasPlayer: true, minimized: true))
    }

    func testAutoplayChoosesTheMostlyVisibleCardClosestToTheCenter() {
        let frames: [String: CGRect] = [
            "above": CGRect(x: 0, y: -160, width: 300, height: 200),
            "center": CGRect(x: 0, y: 120, width: 300, height: 250),
            "bottom": CGRect(x: 0, y: 385, width: 300, height: 150)
        ]

        XCTAssertEqual(PodcastFeedFocus.episode(in: frames, viewportHeight: 500), "center")
        XCTAssertNil(PodcastFeedFocus.episode(in: ["above": frames["above"]!], viewportHeight: 500))
        XCTAssertNil(PodcastFeedFocus.episode(in: frames, viewportHeight: 0))
    }

    func testPublicShowReadsServerStateAndDeduplicatesEpisodeLinks() throws {
        let entity = ["uri": "spotify:show:\(showID)", "name": "Book club", "publisher": ["name": "Readers"]] as [String: Any]
        let root = ["entities": ["items": ["spotify:show:\(showID)": entity]]]
        let encoded = try JSONSerialization.data(withJSONObject: root).base64EncodedString()
        let html = """
        <script id="initialState" type="text/plain">\(encoded)</script>
        <a href="/episode/\(episodeID)">First</a>
        <a href="https://open.spotify.com/intl-vi/episode/\(episodeID)?si=share">Duplicate</a>
        """
        let raw = try XCTUnwrap(SpotifyPublicPodcasts.entity(in: html, uri: "spotify:show:\(showID)"))
        XCTAssertEqual(SpotifyPodcastPayload.show(raw)?.publisher, "Readers")
        XCTAssertEqual(SpotifyPublicPodcasts.episodeIDs(in: html), [episodeID])
        XCTAssertEqual(SpotifyPublicPodcasts.showID(from: "https://open.spotify.com/intl-vi/show/\(showID)?si=share"), showID)
        XCTAssertNil(SpotifyPublicPodcasts.showID(from: "https://example.com/show/\(showID)"))
    }

    func testVideoCardsUseFullPlayerOnlyWhenVideoClipIsMissing() throws {
        var row: [String: Any] = ["id": episodeID, "name": "Video", "mediaTypes": ["AUDIO"]]
        XCTAssertFalse(try XCTUnwrap(SpotifyPodcastPayload.episode(row)).needsEmbeddedPreview)
        row["mediaTypes"] = ["AUDIO", "VIDEO"]
        XCTAssertTrue(try XCTUnwrap(SpotifyPodcastPayload.episode(row)).needsEmbeddedPreview)
        row["audio_preview_url"] = "https://example.org/clip.mp3"
        XCTAssertTrue(try XCTUnwrap(SpotifyPodcastPayload.episode(row)).needsEmbeddedPreview)
        row["video_preview_url"] = "https://example.org/clip.mp4"
        XCTAssertFalse(try XCTUnwrap(SpotifyPodcastPayload.episode(row)).needsEmbeddedPreview)
        XCTAssertEqual(SpotifyPodcastEpisode.feedPreviewLimitMs, 30_000)
    }

    func testPublicEpisodeReadsCreatorAndActualVideoPreview() throws {
        let row: [String: Any] = [
            "type": "PODCAST_EPISODE", "__typename": "Episode", "uri": "spotify:episode:\(episodeID)", "name": "A new episode",
            "showOrAudiobook": ["data": ["uri": "spotify:show:\(showID)", "name": "Book club", "publisher": ["name": "Readers"]]],
            "preview": ["video": ["url": "https://smart-preview-clips.spotifycdn.com/clip.mp4"]],
            "contentRatingsV2": ["labels": ["EXPLICIT"]]
        ]
        let episode = try XCTUnwrap(SpotifyPodcastPayload.episode(row))
        XCTAssertEqual(episode.show?.publisher, "Readers")
        XCTAssertEqual(episode.previewURL?.path, "/clip.mp4")
        XCTAssertTrue(episode.videoPreview)
        XCTAssertTrue(episode.explicit)

        var videoWithoutPreview = row
        videoWithoutPreview.removeValue(forKey: "preview")
        videoWithoutPreview["mediaTypes"] = ["AUDIO", "VIDEO"]
        let fullEpisode = try XCTUnwrap(SpotifyPodcastPayload.episode(videoWithoutPreview))
        XCTAssertTrue(fullEpisode.hasVideo)
        XCTAssertNil(fullEpisode.previewURL)
    }

    func testPagesReadsEntityWrappedEpisodesAndAdvances() throws {
        let show = SpotifyPodcastShow(id: showID, title: "Book club", publisher: "Readers", artwork: nil)
        let episode: [String: Any] = [
            "uri": "spotify:episode:\(episodeID)", "name": "Episode", "__typename": "Episode"
        ]
        let pages: [String: Any] = [
            "items": [["uid": "slot", "entity": ["data": episode]]],
            "totalCount": 277,
            "pagingInfo": ["nextOffset": 12]
        ]
        let response = ["data": ["podcastUnionV2": ["pages": pages]]]
        let page = try SpotifyPodcastPayload.showEpisodes(response, show: show, offset: 0, limit: 12)
        XCTAssertEqual(page.items.map(\.id), [episodeID])
        XCTAssertEqual(page.nextOffset, 12)
    }

    func testHomeReadsEpisodeAndItsShowWithoutDuplicatingEither() throws {
        let show: [String: Any] = [
            "__typename": "Podcast", "uri": "spotify:show:\(showID)", "name": "Book club",
            "publisher": ["name": "Readers"], "coverArt": ["sources": [["url": "https://i.scdn.co/image/cover"]]]
        ]
        let episode: [String: Any] = [
            "__typename": "Episode", "uri": "spotify:episode:\(episodeID)", "name": "First episode",
            "podcastV2": ["data": show], "duration": ["totalMilliseconds": 372_000],
            "releaseDate": ["isoString": "2026-12-18T00:00:00Z"]
        ]
        let items = [["content": ["data": episode]], ["content": ["data": show]], ["content": ["data": episode]]]
        let root: [String: Any] = ["data": ["home": ["sectionContainer": ["sections": [
            "items": [["data": ["title": ["transformedLabel": "Popular with listeners of Book club"]],
                       "sectionItems": ["items": items]]]
        ]]]]]

        let feed = try SpotifyPodcastPayload.home(root)

        XCTAssertTrue(feed.fromHome)
        XCTAssertEqual(feed.shows.map(\.id), [showID])
        XCTAssertEqual(feed.episodes.map(\.id), [episodeID])
        XCTAssertEqual(feed.episodes.first?.show?.publisher, "Readers")
        XCTAssertEqual(feed.episodes.first?.artwork, "https://i.scdn.co/image/cover")
        XCTAssertEqual(feed.episodes.first?.durationMs, 372_000)
        XCTAssertEqual(feed.episodes.first?.releaseDate, "2026-12-18")
        XCTAssertEqual(feed.sections.first?.title, "Popular with listeners of Book club")
        XCTAssertEqual(feed.sections.first?.episodeIDs, [episodeID])
    }

    func testSavedShowsPaginationSkipsUnavailableItemsAndRejectsARepeatedOffset() throws {
        let response: [String: Any] = [
            "items": [NSNull(), ["id": showID, "type": "show", "name": "Book club"]],
            "next": "https://api.spotify.com/v1/me/shows?offset=20&limit=10"
        ]
        let page = try SpotifyPodcastPayload.page(response, offset: 10) { SpotifyPodcastPayload.show($0) }

        XCTAssertEqual(page.items.map(\.id), [showID])
        XCTAssertEqual(page.nextOffset, 20)
        XCTAssertThrowsError(try SpotifyPodcastPayload.page(response, offset: 20) { SpotifyPodcastPayload.show($0) })
    }

    func testPodcastSearchMergesDesktopAndLocalWithoutDuplicates() {
        let show = ["uri": "spotify:show:\(showID)", "name": "Đêm Hà Nội", "__typename": "Podcast"]
        let episode = ["uri": "spotify:episode:\(episodeID)", "name": "Đường về", "__typename": "Episode"]
        let search: [String: Any] = [
            "podcasts": ["items": [["data": show]]],
            "episodes": ["items": [["item": ["data": episode]]]],
            "topResultsV2": ["itemsV2": [["item": ["data": show]]]]
        ]
        let remote = SpotifyPodcastMatches.parse(search)
        let results = remote.ranked(for: "dem ha noi", local: remote)
        XCTAssertEqual(results.shows.map(\.id), [showID])
        XCTAssertEqual(results.episodes.map(\.id), [episodeID])
        let mixed = remote.ranked(for: "dem ha noi", local: remote, includeRelated: false)
        XCTAssertTrue(mixed.episodes.isEmpty)
        let local = SpotifyPodcastMatches().ranked(for: "duong ve", local: remote)
        XCTAssertTrue(local.shows.isEmpty)
        XCTAssertEqual(local.episodes.map(\.id), [episodeID])
    }

    func testPodcastSearchRanksExactThenPrefixThenPublisher() {
        let shows = ["Chuyện", "Tuna Radio", "Tuna"].map {
            SpotifyPodcastShow(id: $0, title: $0, publisher: "Tuna", artwork: nil)
        }
        let results = SpotifyPodcastMatches().ranked(for: "TUNA", local: .init(shows: shows))
        XCTAssertEqual(results.shows.map(\.title), ["Tuna", "Tuna Radio", "Chuyện"])
    }

    func testDesktopSearchUsesTheRawRowsToAdvancePastAnUnavailableShow() throws {
        let response: [String: Any] = [
            "items": [NSNull(), ["item": ["_uri": "spotify:show:\(showID)", "data": ["name": "A show"]]]],
            "totalCount": 4
        ]
        let page = try SpotifyPodcastPayload.desktopPage(response, offset: 0, limit: 2) { SpotifyPodcastPayload.show($0) }

        XCTAssertEqual(page.items.map(\.id), [showID])
        XCTAssertEqual(page.nextOffset, 2)
    }

    func testPodcastSearchReadsTheWebPlayerShowAndAdvertisedOffset() throws {
        let show: [String: Any] = [
            "__typename": "Podcast", "uri": "spotify:show:\(showID)", "name": "Học Giả",
            "publisher": ["name": "Học Giả"],
            "coverArt": ["sources": [["url": "https://i.scdn.co/image/cover"]]]
        ]
        let podcasts: [String: Any] = [
            "items": [["__typename": "PodcastResponseWrapper", "data": show]],
            "totalCount": 27,
            "pagingInfo": ["nextOffset": 20]
        ]
        let response = ["data": ["searchV2": ["podcasts": podcasts]]]

        let page = try SpotifyPodcastPayload.searchShows(response, offset: 10, limit: 10)

        XCTAssertEqual(page.items.map(\.id), [showID])
        XCTAssertEqual(page.items.first?.title, "Học Giả")
        XCTAssertEqual(page.items.first?.publisher, "Học Giả")
        XCTAssertEqual(page.items.first?.artwork, "https://i.scdn.co/image/cover")
        XCTAssertEqual(page.nextOffset, 20)
    }

    func testPodcastSearchDistinguishesNoMatchesFromAMissingResultsPage() throws {
        let podcasts: [String: Any] = ["items": [Any](), "totalCount": 0]
        let response = ["data": ["searchV2": ["podcasts": podcasts]]]

        let page = try SpotifyPodcastPayload.searchShows(response, offset: 0, limit: 10)

        XCTAssertTrue(page.items.isEmpty)
        XCTAssertNil(page.nextOffset)
        XCTAssertThrowsError(try SpotifyPodcastPayload.searchShows(["data": ["searchV2": [:]]], offset: 0, limit: 10))
    }

    func testFollowedShowsReadsWebPlayerWrappersAndAdvancesPastOtherItems() throws {
        let show: [String: Any] = [
            "_uri": "spotify:show:\(showID)", "data": ["__typename": "Podcast", "name": "Book club"]
        ]
        let audiobook = ["data": ["__typename": "Audiobook", "name": "An audiobook"]]
        let library: [String: Any] = ["totalCount": 3, "items": [["item": show], ["item": audiobook]]]
        let response = ["data": ["me": ["libraryV3": library]]]

        let page = try SpotifyPodcastPayload.followedShows(response, offset: 0)

        XCTAssertEqual(page.items.map(\.id), [showID])
        XCTAssertEqual(page.nextOffset, 2)
    }

    func testWebPlayerEpisodesReadItemV2AndUseTheRequestedShow() throws {
        let show = SpotifyPodcastShow(id: showID, title: "Book club", publisher: "Readers", artwork: nil)
        let item: [String: Any] = [
            "_uri": "spotify:episode:\(episodeID)", "data": ["__typename": "Episode", "name": "First episode"]
        ]
        let episodes: [String: Any] = ["items": [["itemV2": item]], "totalCount": 2]
        let response = ["data": ["podcastUnionV2": ["episodesV2": episodes]]]

        let page = try SpotifyPodcastPayload.showEpisodes(response, show: show, offset: 0, limit: 1)

        XCTAssertEqual(page.items.map(\.id), [episodeID])
        XCTAssertEqual(page.items.first?.show, show)
        XCTAssertEqual(page.nextOffset, 1)
    }
}
