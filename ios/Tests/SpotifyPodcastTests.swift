import XCTest
@testable import YtmRsLossless

final class SpotifyPodcastTests: XCTestCase {
    private let showID = "1234567890123456789012"
    private let episodeID = "abcdefghijklmnopqrstuv"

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
            "items": [["sectionItems": ["items": items]]]
        ]]]]]

        let feed = try SpotifyPodcastPayload.home(root)

        XCTAssertTrue(feed.fromHome)
        XCTAssertEqual(feed.shows.map(\.id), [showID])
        XCTAssertEqual(feed.episodes.map(\.id), [episodeID])
        XCTAssertEqual(feed.episodes.first?.show?.publisher, "Readers")
        XCTAssertEqual(feed.episodes.first?.artwork, "https://i.scdn.co/image/cover")
        XCTAssertEqual(feed.episodes.first?.durationMs, 372_000)
        XCTAssertEqual(feed.episodes.first?.releaseDate, "2026-12-18")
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
