import XCTest
@testable import YtmRsLossless

final class SpotifyPodcastTests: XCTestCase {
    private let showID = "1234567890123456789012"
    private let episodeID = "abcdefghijklmnopqrstuv"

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
