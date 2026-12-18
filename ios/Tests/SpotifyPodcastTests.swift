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
}
