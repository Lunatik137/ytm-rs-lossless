import XCTest
@testable import YtmRsLossless

final class SpotifyPodcastTests: XCTestCase {
    func testPreviewFirstPhraseAppearsImmediatelyWithoutBridgingSilence() {
        let cues = [PodcastPreviewCue(start: 0.25, end: 1.3, text: "Hello"),
                    PodcastPreviewCue(start: 3, end: 4, text: "Again")]
        XCTAssertEqual(PodcastPreviewCue.preview(at: 0, in: cues)?.text, "Hello")
        XCTAssertNil(PodcastPreviewCue.preview(at: 2.9, in: cues))
        XCTAssertNil(PodcastPreviewCue.preview(at: 0, in: [cues[1]]))
        XCTAssertEqual(PodcastPreviewCue.preview(at: 3, in: cues)?.text, "Again")
        XCTAssertNil(PodcastPreviewCue.preview(at: 4, in: cues))
    }

    func testPodScriptsRejectsWrongEpisodeAndPreservesPartialText() {
        let show = SpotifyPodcastShow(id: "show", title: "Example", publisher: "", artwork: nil)
        let episode = SpotifyPodcastEpisode(id: "episode", title: "Talk #2", description: "", artwork: nil,
                                            durationMs: 60000, releaseDate: "2026-12-18", explicit: false, show: show)
        let html = """
        <script>window.__EPISODE__ = {"podcast":{"title":"Example"},
        "episode":{"title":"Talk #2","release_date":"2026-12-18T03:00:00Z"},
        "segments":[{"currTime":0,"endTime":2,"text":"Hello"},{"currTime":3,"endTime":60,"text":"Test"}]};</script>
        """
        let full = PublicPodcastTranscript.parsePodScripts(html, episode: episode)
        XCTAssertEqual(full.cues.map(\.start), [0, 3])
        let partial = PublicPodcastTranscript.parsePodScripts(html.replacingOccurrences(of: "60", with: "14"), episode: episode)
        XCTAssertTrue(partial.cues.isEmpty)
        XCTAssertEqual(partial.paragraphs, ["Hello", "Test"])
        for field in ["2026-12-18", "Example", "Talk #2"] {
            let wrong = PublicPodcastTranscript.parsePodScripts(html.replacingOccurrences(of: field, with: "Other"), episode: episode)
            XCTAssertTrue(wrong.cues.isEmpty)
            XCTAssertTrue(wrong.paragraphs.isEmpty)
        }
    }

    func testTranscriptRecoveryOnlyBridgesVerifiedGaps() {
        let first = PodcastPreviewCue(start: 2, end: 5, text: "first phrase identifies the topic")
        let last = PodcastPreviewCue(start: 18, end: 21, text: "second phrase confirms the ending")
        let base = [first, last]
        let clip = [
            PodcastPreviewCue(start: 0, end: 3, text: first.text),
            PodcastPreviewCue(start: 4, end: 7, text: "missing phrase"),
            PodcastPreviewCue(start: 16, end: 19, text: last.text)
        ]
        let merged = TranscriptQuality.supplement(base, with: clip)
        XCTAssertEqual(merged, [first, .init(start: 6, end: 9, text: "missing phrase"), last])
        XCTAssertEqual(TranscriptQuality.choose(base, over: merged, duration: 3600), merged)
        XCTAssertEqual(TranscriptQuality.choose(merged, over: base, duration: 3600), merged)
        XCTAssertEqual(TranscriptQuality.supplement(merged, with: clip), merged)
        XCTAssertEqual(TranscriptQuality.supplement(base, with: clip + [clip[0]]), base)
        let drift = PodcastPreviewCue(start: 22, end: 25, text: last.text)
        XCTAssertEqual(TranscriptQuality.supplement([first, drift], with: clip), [first, drift])
        XCTAssertEqual(TranscriptQuality.supplement(base, with: Array(clip.dropFirst())), base)
    }

    func testSpeechFillsSilenceWithoutOverwritingExistingCaptions() {
        let full = (0..<20).map { index in
            PodcastPreviewCue(start: Double(index * 5), end: Double(index * 5 + 5), text: "one long spoken sentence")
        }
        XCTAssertFalse(TranscriptQuality.needsRecovery(full, duration: 100))
        XCTAssertTrue(TranscriptQuality.needsRecovery(Array(full.prefix(9) + full.suffix(9)), duration: 100))
        let base = [PodcastPreviewCue(start: 0, end: 4, text: "opening"),
                    PodcastPreviewCue(start: 20, end: 24, text: "ending")]
        XCTAssertTrue(TranscriptQuality.hasGap(base, at: 5))
        XCTAssertFalse(TranscriptQuality.hasGap(base, at: 3))
        XCTAssertFalse(TranscriptQuality.hasGap(base, at: 19))
        let heard = [PodcastPreviewCue(start: 0, end: 2, text: "overlap"),
                     PodcastPreviewCue(start: 3, end: 5, text: "new"),
                     PodcastPreviewCue(start: 16, end: 19, text: "overlap")]
        let result = TranscriptQuality.filling(base, with: heard, shift: 3)
        XCTAssertEqual(result, [base[0], .init(start: 6, end: 8, text: "new"), base[1]])
        XCTAssertEqual(TranscriptQuality.filling(result, with: heard, shift: 3), result)
    }

    func testTranscriptRetryStopsAfterTwoAttemptsAndSkipsPermanentFailures() async {
        for (code, expected) in [(503, 2), (401, 1), (404, 1), (429, 1)] {
            var calls = 0
            do {
                try await TranscriptFailure.retry { () throws -> Void in
                    calls += 1
                    throw NSError(domain: "SpotifyEngine", code: code)
                }
                XCTFail("Expected error")
            } catch { XCTAssertEqual(calls, expected) }
        }
        XCTAssertNil(TranscriptFailure(NSError(domain: "SpotifyEngine", code: 404)))
        XCTAssertEqual(TranscriptFailure(URLError(.notConnectedToInternet)), .offline)
        XCTAssertEqual(TranscriptFailure(URLError(.timedOut)), .temporary)
        XCTAssertEqual(TranscriptFailure(NSError(domain: "SpotifyEngine", code: 403)), .restricted)
    }

    func testTranscriptDiskRefreshesExpiryAndClearsClips() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = PodcastTranscriptDisk(directory: directory)
        let cue = PodcastPreviewCue(start: 1, end: 4, text: "hello")
        let day: TimeInterval = 86400
        let now = Date()
        await disk.save(.init(cues: [cue], paragraphs: []), key: "full", now: now)
        await disk.save(.init(cues: [], paragraphs: ["plain"]), key: "other", now: now)
        let reopened = PodcastTranscriptDisk(directory: directory)
        let first = await reopened.read("full", now: now + 20 * day)
        XCTAssertEqual(first?.cues, [cue])
        await reopened.prune(now: now + 31 * day)
        let expired = await reopened.read("other", now: now + 31 * day)
        let retained = await reopened.read("full", now: now + 31 * day)
        XCTAssertNil(expired)
        XCTAssertEqual(retained?.cues, [cue])
        await reopened.clear()
        let cleared = await reopened.read("full")
        XCTAssertNil(cleared)
    }

    func testTranscriptDiskEvictsOldestAndRejectsCorruptData() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let entry = PodcastTranscriptDisk.Entry(cues: [], paragraphs: ["sample"])
        let now = Date()
        await PodcastTranscriptDisk(directory: directory).save(entry, key: "first", now: now)
        let first = directory.appendingPathComponent("first.cues")
        let size = try Data(contentsOf: first).count
        let disk = PodcastTranscriptDisk(directory: directory, limit: size)
        await disk.save(entry, key: "second", now: now.addingTimeInterval(10))
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        let second = directory.appendingPathComponent("second.cues")
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        try Data([1, 2]).write(to: second)
        let bad = await disk.read("second")
        XCTAssertNil(bad)
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
    }

    func testYouTubeCaptionRequiresSameEpisodeAndChannel() {
        let show = SpotifyPodcastShow(id: "show", title: "Talk", publisher: "Host", artwork: nil)
        let episode = SpotifyPodcastEpisode(id: "episode", title: "News #5", description: "", artwork: nil,
                                            durationMs: 60000, releaseDate: "2026-12-19", explicit: false, show: show)
        func url(_ author: String = "Host", _ name: String = "Talk - News #5",
                 _ seconds: String = "60", _ link: String = "https://www.youtube.com/api/timedtext?v=abc") -> URL? {
            let player: [String: Any] = [
                "playabilityStatus": ["status": "OK"],
                "videoDetails": ["videoId": "abc", "author": author, "title": name, "lengthSeconds": seconds],
                "captions": ["playerCaptionsTracklistRenderer": ["captionTracks": [["baseUrl": link]]]]
            ]
            return PodcastCaptionMatch.url(player, id: "abc", episode: episode)
        }
        XCTAssertEqual(url()?.query, "v=abc&fmt=vtt")
        XCTAssertNil(url("Other"))
        XCTAssertNil(url("Host", "News #50"))
        XCTAssertNil(url("Host", "News #5", "68"))
        XCTAssertNil(url("Host", "News #5", "60", "https://www.youtube.com/api/timedtext?v=def"))
        XCTAssertNil(url("Host", "News #5", "60", "https://example.org/api/timedtext?v=abc"))
    }

    private func nativeStream(encrypted: Bool = false, base: String = "https://video-fa.scdn.co/segments/") -> [String: Any] {
        let profiles: [[String: Any]] = [
            ["id": 13, "audio_codec": "mp4a.40.2", "file_type": "mp4", "max_bitrate": 96000],
            ["id": 2, "video_codec": "avc1.4d401f", "file_type": "mp4", "max_bitrate": 1000000,
             "video_height": 480, "video_width": 854],
            ["id": 1, "video_codec": "avc1.4d4020", "file_type": "mp4", "max_bitrate": 2000000,
             "video_height": 720, "video_width": 1280]
        ]
        let period: [String: Any] = ["start_time_millis": 0, "end_time_millis": 10500, "segment_length": 4,
                                     "encryption_infos": encrypted ? ["protected"] : [], "profiles": profiles]
        return ["contents": [period], "base_urls": [base],
                "initialization_template": "v1/{{profile_id}}/inits/{{file_type}}?test=1",
                "segment_template": "v1/{{profile_id}}/{{segment_timestamp}}.{{file_type}}?test=1"]
    }

    func testNativeVideoKeepsAudioAndSelectedResolutionIncludingPartialLastSegment() throws {
        let stream = try XCTUnwrap(PodcastHLS(nativeStream(), height: 720, expectedMs: 10500))
        let master = try XCTUnwrap(stream.playlist("master.m3u8"))
        XCTAssertTrue(master.contains("1280x720"))
        XCTAssertFalse(master.contains("854x480"))
        XCTAssertTrue(master.contains("audio.m3u8"))
        let audio = try XCTUnwrap(stream.playlist("audio.m3u8"))
        XCTAssertTrue(audio.contains("13/inits/mp4?test=1"))
        XCTAssertTrue(audio.contains("13/8.mp4?test=1"))
        let video = try XCTUnwrap(stream.playlist("video-1.m3u8"))
        XCTAssertTrue(video.contains("#EXTINF:2.5,"))
        XCTAssertTrue(video.contains("1/8.mp4?test=1"))
        XCTAssertTrue(video.hasSuffix("#EXT-X-ENDLIST\n"))
        XCTAssertNil(stream.playlist("video-2.m3u8"))
        XCTAssertEqual(PodcastHLS(nativeStream(), height: 0, expectedMs: 0)?.video.count, 2)
    }

    func testNativeVideoKeepsEmbedForIneligibleOrMismatchedStreams() {
        XCTAssertNil(PodcastHLS(nativeStream(encrypted: true), height: 0, expectedMs: 10500))
        XCTAssertNil(PodcastHLS(nativeStream(), height: 1080, expectedMs: 10500))
        XCTAssertNil(PodcastHLS(nativeStream(), height: 0, expectedMs: 90000))
        XCTAssertNil(PodcastHLS(nativeStream(base: "https://video-test.example/segments/"), height: 0, expectedMs: 0))
        XCTAssertNil(PodcastHLS([:], height: 0, expectedMs: 0))
    }

    func testUltraHDLabelsOnlyAppearForAvailableHeights() {
        let hd = PodcastVideoManifest(heights: [720, 1080, 1080])
        XCTAssertEqual(hd.heights.map(PodcastVideoManifest.qualityLabel), ["1080p", "720p"])
        let ultra = PodcastVideoManifest(heights: [1440, 1080, 2160, 1440])
        XCTAssertEqual(ultra.heights.map(PodcastVideoManifest.qualityLabel), ["2160p · 4K", "1440p · 2K", "1080p"])
        XCTAssertEqual(PodcastVideoManifest.qualityLabel(0), "Tự động")
    }

    func testVideoOptionsDeduplicateProfilesAndRejectForeignCaptions() {
        let options = PodcastVideoManifest(heights: [4, 720, 1080, 720, 0, 480], subtitles: [
            "vi": "https://subtitles.spotifycdn.com/subtitles/demo/vi.webvtt",
            "en-us": "https://subtitles.spotifycdn.com/subtitles/demo/en.vtt?key=1",
            "fr": "https://subtitles.spotifycdn.com.example.org/subtitles/demo/fr.vtt",
            "ja": "http://subtitles.spotifycdn.com/subtitles/demo/ja.vtt",
            "ko": "https://subtitles.spotifycdn.com/subtitles/demo/ko.mp4",
            "bad/code": "https://subtitles.spotifycdn.com/subtitles/demo/en.vtt"
        ])
        XCTAssertEqual(options.heights, [1080, 720, 480])
        XCTAssertEqual(options.subtitles.keys.sorted(), ["en-us", "vi"])
        XCTAssertTrue(PodcastVideoManifest().heights.isEmpty)
        XCTAssertTrue(PodcastVideoManifest().subtitles.isEmpty)
    }

    func testClipUsesOnlyItsOwnWordsWhenEpisodeStartsElsewhere() {
        let intro = PodcastPreviewCue(start: 0, end: 8, text: "An introduction that is absent from the highlight")
        let highlight = PodcastPreviewCue(start: 0, end: 8, text: "Hôm nay chúng ta cùng đi học nhé")
        XCTAssertEqual(TranscriptAlignment.clip([highlight], episode: [intro]), [highlight])
        XCTAssertTrue(TranscriptAlignment.clip([], episode: [intro]).isEmpty)
        let middle = PodcastPreviewCue(start: 600, end: 608, text: highlight.text)
        XCTAssertEqual(TranscriptAlignment.match([intro, middle], sample: [highlight], start: 0), 600)
        XCTAssertEqual(TranscriptAlignment.clip([highlight], episode: [intro, middle]), [highlight])
    }

    func testMissingSpeechOrSeekCannotConfirmAnEarlierShift() {
        var policy = TranscriptSyncPolicy()
        XCTAssertFalse(policy.confirm(-10, at: 30, current: 0))
        XCTAssertFalse(policy.confirm(nil, at: 40, current: 0))
        XCTAssertFalse(policy.confirm(-10, at: 50, current: 0))
        XCTAssertFalse(policy.confirm(-10, at: 1200, current: 0))
        XCTAssertFalse(policy.confirm(-10, at: 20, current: 0))
        XCTAssertFalse(policy.confirm(0.2, at: 30, current: 0))
        XCTAssertEqual(policy.interval, 240)
    }

    func testRecognitionToleratesSmallErrorsInEnglishAndVietnamese() {
        let original = PodcastPreviewCue(start: 14, end: 22, text: "I think this is a really good idea")
        let heard = PodcastPreviewCue(start: 0, end: 8, text: "I think this was a really good idea")
        XCTAssertEqual(TranscriptAlignment.match([original], sample: [heard], start: 12), 2)
        let vi = PodcastPreviewCue(start: 30, end: 38, text: "Hôm nay chúng ta cùng đi học nhé")
        let clip = PodcastPreviewCue(start: 0, end: 8, text: "hôm nay chúng mình cùng đi học nhé")
        XCTAssertEqual(TranscriptAlignment.match([vi], sample: [clip], start: 32), -2)
        XCTAssertNil(TranscriptAlignment.match([vi], sample: [heard], start: 30))
        let daiOriginal = PodcastPreviewCue(start: 20, end: 29,
                                            text: "Our reporter Madison Cavalcari was glued to the board at her local store")
        let daiHeard = PodcastPreviewCue(start: 0, end: 9,
                                         text: "Our reporter Madison Cavalcanti was like glued to the board at her local store")
        XCTAssertEqual(TranscriptAlignment.match([daiOriginal], sample: [daiHeard], start: 65) ?? 0, -45, accuracy: 0.6)
    }

    func testConfirmedAdGapFreezesOnlyTheAffectedInterval() {
        var clock = TranscriptAlignment()
        XCTAssertFalse(clock.compensate(600..<600, confirmedShift: 0))
        XCTAssertFalse(clock.compensate(600..<630, confirmedShift: 0))
        XCTAssertTrue(clock.compensate(600..<630, confirmedShift: -30))
        XCTAssertEqual(clock.offset(at: 599), 0)
        XCTAssertEqual(615 + clock.offset(at: 615), 600)
        XCTAssertEqual(645 + clock.offset(at: 645), 615)
        XCTAssertEqual(clock.seekTime(for: 615, from: 10), 645)
        XCTAssertFalse(clock.compensate(600..<630, confirmedShift: -30))
        XCTAssertTrue(clock.compensate(1200..<1220, confirmedShift: -50))
        XCTAssertEqual(clock.offset(at: 1230), -50)
        XCTAssertEqual(clock.offset(at: 650), -30)
    }

    func testAdWithSeparateClockDoesNotSubtractElapsedTime() {
        var policy = TranscriptSyncPolicy()
        XCTAssertFalse(policy.confirm(0, at: 600, current: 0))
        XCTAssertFalse(policy.confirm(0, at: 601, current: 0))
        XCTAssertEqual(policy.interval, 240)
    }

    func testInsertedAdRequiresTwoSamplesAndRejectsFalsePositive() {
        var policy = TranscriptSyncPolicy()
        XCTAssertFalse(policy.confirm(-30, at: 630, current: 0))
        XCTAssertFalse(policy.confirm(0, at: 640, current: 0))
        XCTAssertFalse(policy.confirm(-30, at: 650, current: 0))
        XCTAssertTrue(policy.confirm(-30, at: 660, current: 0))
        var clock = TranscriptAlignment()
        clock.transition(at: 670, to: -30)
        XCTAssertEqual(clock.offset(at: 500), 0)
        XCTAssertEqual(clock.offset(at: 730), -30)
        XCTAssertEqual(clock.seekTime(for: 710, from: 0), 740)
        XCTAssertFalse(policy.confirm(-30, at: 750, current: -30))
    }

    func testSmoothCorrectionIsMonotonicAndSeeksInvertIt() {
        var clock = TranscriptAlignment()
        clock.transition(at: 30, to: 2)
        clock.transition(at: 90, to: -1)
        var previous = -1.0
        for i in 0...1100 {
            let t = Double(i) / 10
            let corrected = t + clock.offset(at: t)
            XCTAssertGreaterThan(corrected, previous)
            XCTAssertEqual(clock.seekTime(for: corrected, from: 0), t, accuracy: 0.001)
            previous = corrected
        }
    }

    func testCoverageRejectsShortTextStretchedAcrossLongEpisode() {
        let partial = [PodcastPreviewCue(start: 0, end: 100, text: "Opening")]
        let full = (0..<20).map { PodcastPreviewCue(start: Double($0 * 5), end: Double($0 * 5 + 5), text: "Full sentence") }
        XCTAssertEqual(TranscriptQuality.choose(partial, over: full, duration: 100), full)
        XCTAssertEqual(TranscriptQuality.choose(full, over: partial, duration: 100), full)
    }

    func testTranscriptMatchesOnlyDistinctSpeechAcrossLines() {
        let a = PodcastPreviewCue(start: 14, end: 17, text: "One two three")
        let b = PodcastPreviewCue(start: 17, end: 21, text: "four five six seven")
        let sample = PodcastPreviewCue(start: 0, end: 7, text: "ONE, two three four five six seven!")
        XCTAssertEqual(TranscriptAlignment.match([a,b], sample: [sample], start: 10), 4)
        XCTAssertEqual(TranscriptAlignment.match([a,b], sample: [sample], start: 25), -11)
        XCTAssertNil(TranscriptAlignment.match([a,b,a,b], sample: [sample], start: 10))
        XCTAssertNil(TranscriptAlignment.match([a,b], sample: [a], start: 10))
    }

    func testAlignmentPreservesEarlierSectionsWhenSeekingAcrossAnAd() throws {
        var alignment = TranscriptAlignment()
        alignment.record(position: 0, offset: 2)
        alignment.record(position: 120, offset: -28)
        alignment.manualMs = 500
        let restored = try JSONDecoder().decode(TranscriptAlignment.self, from: JSONEncoder().encode(alignment))
        XCTAssertEqual(restored.offset(at: 50), 2)
        XCTAssertEqual(restored.offset(at: 150), -28)
        XCTAssertEqual(restored.seekTime(for: 52.5, from: 160), 50)
        XCTAssertEqual(restored.seekTime(for: 132.5, from: 20), 160)
    }

    func testPublicCaptionsRequireValidEpisodeAndShowIDs() {
        let show = SpotifyPodcastShow(id: "1iBRwf9zg4O8gmn87yIGnF", title: "Show", publisher: "", artwork: nil)
        let episode = SpotifyPodcastEpisode(id: "0SHGxU0GoBLWBA7nQs1OzQ", title: "Episode", description: "",
                                            artwork: nil, durationMs: 0, releaseDate: "", explicit: false, show: show)
        XCTAssertEqual(PublisherTranscript.spotifyFileURL(for: episode)?.absoluteString,
                       "https://transcript-files.spotifycdn.com/1iBRwf9zg4O8gmn87yIGnF/0SHGxU0GoBLWBA7nQs1OzQ/transcript.srt")
    }

    func testPublicTranscriptKeepsOnlyVerifiedTextWhenTimingDoesNotMatch() {
        let meta = #"<script type="application/ld+json">{"@type":"PodcastEpisode","name":"Test ","partOfSeries":{"name":"Talk"},"datePublished":"2026-12-17"}</script>"#
        let html = meta + [0, 300, 600, 900, 1150].map { #"<p data-sec="\#($0)"><a>time</a>Sentence</p>"# }.joined()
        var paragraphs: [String] = []
        let cues = PublicPodcastTranscript.parse(html, show: "Talk", title: "Test", date: "2026-12-17",
                                                 durationMs: 1_000_000) { paragraphs = $0 }
        XCTAssertTrue(cues.isEmpty)
        XCTAssertEqual(paragraphs, Array(repeating: "Sentence", count: 5))
        for title in ["Other", "Test"] {
            let duration = title == "Other" ? 1_000_000 : 6_000_000
            XCTAssertTrue(PublicPodcastTranscript.parse(html, show: "Talk", title: title, date: "2026-12-17",
                                                        durationMs: duration) { _ in XCTFail("Unverified text") }.isEmpty)
        }
    }

    func testPublisherFallbackVerifiesEpisodeDateDurationAndSecureMedia() {
        let episode = SpotifyPodcastEpisode(id: "id", title: "Sample", description: "", artwork: nil,
                                            durationMs: 4412784, releaseDate: "2026-12-19", explicit: false, show: nil)
        let parser = PublisherTranscript(episode)
        let xml = """
        <rss xmlns:podcast="https://podcastindex.org/namespace/1.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
        <channel><item>
        <title>Sample</title><pubDate>Sat, 19 Dec 2026 17:00:00 GMT</pubDate>
        <enclosure url="https://example.org/episode.mp3" type="audio/mpeg"/>
        <itunes:duration>4412</itunes:duration>
        <podcast:transcript url="https://example.org/transcript" type="text/plain"/>
        </item></channel></rss>
        """
        let prefix = xml.components(separatedBy: "</item>")[0]
        _ = parser.transcriptURLs(Data((prefix + "</item><item><title>").utf8))
        XCTAssertNotNil(parser.matchedAudio)
        _ = parser.transcriptURLs(Data(prefix.utf8))
        XCTAssertNil(parser.matchedAudio)
        XCTAssertNil(parser.matchedText)
        for length in ["4412", "01:13:32", "73:32"] {
            XCTAssertTrue(parser.transcriptURLs(Data(xml.replacingOccurrences(of: "4412", with: length).utf8)).isEmpty)
            XCTAssertEqual(parser.matchedAudio?.lastPathComponent, "episode.mp3")
            XCTAssertEqual(parser.matchedText?.lastPathComponent, "transcript")
        }
        for (key, value) in [("4412", "4400"), ("4412", "72:92"), ("audio/mpeg", "video/mp4"),
                             ("https://example.org", "http://example.org"), ("Sample", "Other"), ("19 Dec", "12 Dec")] {
            _ = parser.transcriptURLs(Data(xml.replacingOccurrences(of: key, with: value).utf8))
            XCTAssertNil(parser.matchedAudio)
        }
        XCTAssertNil(parser.matchedText)
    }

    func testPublisherMatchesDateAndTitleAndOnlyAcceptsSecureTimedLinks() {
        let episode = SpotifyPodcastEpisode(id: "id", title: "One & Two", description: "", artwork: nil,
                                            durationMs: 18000, releaseDate: "2026-12-18", explicit: false, show: nil)
        XCTAssertNil(PublisherTranscript.spotifyFileURL(for: episode))
        let parser = PublisherTranscript(episode)
        let xml = """
        <rss xmlns:podcast="https://podcastindex.org/namespace/1.0"><channel><item>
        <title><![CDATA[One & Two]]></title><pubDate>Fri, 18 Dec 2026 02:00:00 +0000</pubDate>
        <podcast:transcript url="http://example.org/show.vtt" type="text/vtt"/>
        <podcast:transcript url="https://example.org/show.txt" type="text/plain"/>
        <podcast:transcript url="https://example.org/captions" type="application/json"/>
        </item></channel></rss>
        """
        XCTAssertEqual(parser.transcriptURLs(Data(xml.utf8)).map(\.absoluteString), ["https://example.org/captions"])
        XCTAssertTrue(parser.transcriptURLs(Data(xml.replacingOccurrences(of: "18 Dec", with: "11 Dec").utf8)).isEmpty)
        XCTAssertTrue(parser.transcriptURLs(Data(xml.replacingOccurrences(of: "One", with: "Three").utf8)).isEmpty)
    }

    func testPublicTranscriptUsesCompleteWordsInLongEpisodeSlug() {
        let title = "NFL Week 15 Picks And Preview, Brandon Walker Talking CFB Playoffs + Fyre Fest Of The Week"
        let url = PublicPodcastTranscript.url(show: "Pardon My Take", title: title)
        XCTAssertEqual(url?.host, "podcasts.whipscribe.com")
        XCTAssertEqual(url?.path, "/pardon-my-take/nfl-week-15-picks-and-preview-brandon-walker-talking-cfb-playoffs-fyre-fest-of")
    }

    func testPublicTranscriptKeepsMatchingEpisodeWithLongerDistributionCut() {
        let html = """
        <script type="application/ld+json">{"@type":"PodcastEpisode","name":"Test","partOfSeries":{"name":"Talk"},"datePublished":"2026-12-17"}</script>
        <p data-sec="0"><a>0:00</a>Introduction</p>
        <p data-sec="9248"><a>154:08</a>End</p>
        <p data-sec="9353"><a>155:53</a>Extra</p>
        """
        let lines = PublicPodcastTranscript.parse(html, show: "Talk", title: "Test", date: "2026-12-17", durationMs: 9_263_000)
        let alternate = #"<script type="application/ld+json">{}</script>"# + html
            .replacingOccurrences(of: "<script type", with: "<script id='episode' type")
            .replacingOccurrences(of: "2026-12-17", with: "2026-12-17T07:00:00Z")
            .replacingOccurrences(of: "9248", with: "9248.0")
        XCTAssertEqual(PublicPodcastTranscript.parse(alternate, show: "Talk", title: "Test",
                                                      date: "2026-12-17", durationMs: 9_263_000), lines)
        XCTAssertEqual(lines.map(\.text), ["Introduction", "End"])
        XCTAssertEqual(lines.last?.end, 9263)
        XCTAssertTrue(PublicPodcastTranscript.parse(html, show: "Talk", title: "Test", date: "2026-12-17", durationMs: 600_000).isEmpty)
    }

    func testPublicTranscriptRejectsOtherEpisodesAndPartialText() {
        let html = """
        <script type="application/ld+json">{"@type":"PodcastEpisode","name":"Test","partOfSeries":{"name":"Talk"},"datePublished":"2026-12-18"}</script>
        <p class="trp" data-sec="0"><a href="#t=0">0:00</a>Hello &amp; welcome</p>
        <p class="trp" data-sec="12"><a href="#t=12">0:12</a>Next</p>
        """
        func parse(show: String = "Talk", title: String = "Test", date: String = "2026-12-18",
                   duration: Int = 18_000) -> [PodcastPreviewCue] {
            PublicPodcastTranscript.parse(html, show: show, title: title, date: date, durationMs: duration)
        }
        XCTAssertEqual(parse().map(\.text), ["Hello & welcome", "Next"])
        XCTAssertEqual(parse().map(\.end), [12, 18])
        XCTAssertTrue(parse(title: "Other").isEmpty)
        XCTAssertTrue(parse(show: "Other").isEmpty)
        XCTAssertTrue(parse(date: "2026-12-12").isEmpty)
        XCTAssertTrue(parse(duration: 1_800_000).isEmpty)
        let long = html.replacingOccurrences(of: "Hello &amp; welcome", with: String(repeating: "word ", count: 20))
        let split = PublicPodcastTranscript.parse(long, show: "Talk", title: "Test", date: "2026-12-18", durationMs: 18_000)
        XCTAssertEqual(split.map(\.start), [0, 6, 12])
        XCTAssertEqual(split.map(\.end), [6, 12, 18])
    }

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

    func testPodcastQueueSelectingLaterEpisodePreservesSkippedRowsAndHistory() {
        let episodes = ["playing", "first", "selected"].map {
            SpotifyPodcastEpisode(id: $0, title: $0, description: "", artwork: nil, durationMs: 100_000,
                                  releaseDate: "", explicit: false, show: nil, videoAvailable: false)
        }
        var queue = PodcastPlaybackQueue(current: episodes[0], playlist: episodes)
        XCTAssertEqual(queue.take(id: "selected")?.id, "selected")
        XCTAssertEqual(queue.upcoming.map(\.id), ["first"])
        XCTAssertNil(queue.take(id: "selected"))
        XCTAssertEqual(queue.goBack()?.id, "playing")
        XCTAssertEqual(queue.upcoming.map(\.id), ["selected", "first"])
        XCTAssertEqual(queue.take(id: "first")?.id, "first")
        XCTAssertEqual(queue.take(id: "selected")?.id, "selected")
        XCTAssertEqual(queue.goBack()?.id, "first")
        XCTAssertEqual(queue.goBack()?.id, "playing")
        XCTAssertTrue(queue.startsInAudioMode)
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

    func testPreviewUsesWordTimestampsAcrossPausesAndReplay() throws {
        let cues = PodcastPreviewCue.phrases(from: [
            .init(start: 0.2, end: 1.4, text: "Hello"),
            .init(start: 1.5, end: 1.6, text: "again")
        ])
        let cue = try XCTUnwrap(PodcastPreviewCue.active(at: 1.3, in: cues))
        XCTAssertEqual(cue.spokenCount(at: 1.3, wordCount: 2), 1)
        XCTAssertEqual(cue.spokenCount(at: 1.5, wordCount: 2), 2)
        XCTAssertNil(PodcastPreviewCue.active(at: 1.6, in: cues))
        XCTAssertNil(PodcastPreviewCue.active(at: 0, in: cues))
        XCTAssertEqual(cue.spokenCount(at: 0.3, wordCount: 2), 1)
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

    func testPodcastCaptionLanguagePrefersExactThenRegionalMatch() {
        let url = "https://subtitles.spotifycdn.com/subtitles/test.vtt"
        let manifest = PodcastVideoManifest(subtitles: ["en": url, "vi": url, "vi-VN": url])
        XCTAssertEqual(manifest.preferredSubtitle(languages: ["vi_VN"]), "vi-VN")
        XCTAssertEqual(manifest.preferredSubtitle(languages: ["vi-US"]), "vi")
        XCTAssertEqual(manifest.preferredSubtitle(languages: ["de"]), "en")
        XCTAssertNil(PodcastVideoManifest().preferredSubtitle())
    }

    #if os(iOS)
    @MainActor
    func testSilentFeedPreviewNeverCreatesAnAudioOrEmbedPlayer() async {
        let store = SpotifyPodcastStore(engine: SpotifyEngine(session: .shared))
        let episode = SpotifyPodcastEpisode(id: "sample", title: "Episode", description: "", artwork: nil,
                                            durationMs: 45000, releaseDate: "", explicit: false, show: nil,
                                            videoAvailable: true)
        store.startSilentPreview(episode)
        XCTAssertNil(store.previewPlayer)
        XCTAssertNil(store.embeddedPreview)
        XCTAssertTrue(store.previewMuted)
        let lines = [PodcastPreviewCue(start: 0, end: 3, text: "Opening")]
        store.cacheTranscript(lines, for: "another")
        XCTAssertTrue(store.previewSpeechCues.isEmpty)
        store.cacheTranscript(lines, for: episode.id)
        XCTAssertEqual(store.previewSpeechCues, lines)
        store.stopPreview()
        XCTAssertTrue(store.previewSpeechCues.isEmpty)
        XCTAssertNil(store.previewID)
        store.startSilentPreview(episode)
        XCTAssertEqual(store.previewSpeechCues, lines)
        store.stopPreview()
        let next = SpotifyPodcastEpisode(id: "next", title: "Next", description: "", artwork: nil,
                                         durationMs: 60000, releaseDate: "", explicit: false, show: nil)
        store.startSilentPreview(next)
        store.cacheTranscript(lines, for: episode.id)
        XCTAssertTrue(store.previewSpeechCues.isEmpty)
        store.stopPreview()
    }
    #endif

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

    func testPodcastSearchKeepsCategoryResultsSeparateFromTopHits() {
        let show = ["uri": "spotify:show:\(showID)", "name": "Đêm Hà Nội", "__typename": "Podcast"]
        let episode = ["uri": "spotify:episode:\(episodeID)", "name": "Đường về", "__typename": "Episode"]
        let search: [String: Any] = [
            "podcasts": ["items": [["data": show]]],
            "episodes": ["items": [["item": ["data": episode]]]],
            "topResultsV2": ["itemsV2": [["item": ["data": show]]]]
        ]
        let remote = SpotifyPodcastMatches.parse(search)
        XCTAssertEqual(remote.shows.map(\.id), [showID])
        XCTAssertEqual(remote.episodes.map(\.id), [episodeID])
    }

    func testMusicFilterKeepsSpotifyOrderAndLeavesAllResultsIntact() {
        let show = SpotifyPodcastShow(id: "a", title: "Show", publisher: "", artwork: nil)
        let song = CardItem(title: "Você", kind: "song", id: "1")
        let artist = CardItem(title: "Artist", kind: "artist", id: "2")
        let results = SearchResponse(spotifyTop: [.music(song), .show(show), .music(artist)],
                                     query: "voce", artists: [artist], podcasts: SpotifyPodcastMatches(shows: [show]))
        let music = results.musicOnly
        XCTAssertEqual(music.spotifyTop, [.music(song), .music(artist)])
        XCTAssertEqual(music.artists, [artist])
        XCTAssertNil(music.podcasts)
        XCTAssertEqual(results.podcasts?.shows, [show])
        XCTAssertEqual(results.spotifyTop?.count, 3)
    }

    func testWebAPIBestMatchDoesNotChangeTrackOrder() {
        let best = ["type": "track", "id": "2", "name": "DANÇAR COM VOCÊ"]
        let payload: [String: Any] = [
            "best_match": ["items": [best]],
            "tracks": ["items": [["id": "1"], best]]
        ]
        XCTAssertEqual(SpotifySearchItems.items(payload["best_match"]).first?["id"] as? String, "2")
        XCTAssertEqual(SpotifySearchItems.items(payload["tracks"]).compactMap { $0["id"] as? String }, ["1", "2"])
    }

    func testDesktopSearchPreservesMixedTopResults() {
        let group: [String: Any] = ["itemsV2": [
            ["itemV2": ["uri": "spotify:track:abc"]],
            ["item": ["uri": "spotify:show:xyz"]],
            ["entity": ["uri": "spotify:episode:def"]]
        ]]
        XCTAssertEqual(SpotifySearchItems.items(group).compactMap { $0["uri"] as? String },
                       ["spotify:track:abc", "spotify:show:xyz", "spotify:episode:def"])
    }

    func testWebAPIPodcastCategoryPreservesOrderEvenWhenSecondShowIsBestMatch() {
        let first = ["id": showID, "name": "Tuna Radio", "type": "show"]
        let second = ["id": episodeID, "name": "Tuna", "type": "show"]
        let result = SpotifyPodcastMatches.parse(["shows": ["items": [first, second]], "best_match": ["items": [second]]])
        XCTAssertEqual(result.shows.map(\.title), ["Tuna Radio", "Tuna"])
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
