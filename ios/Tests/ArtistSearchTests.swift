import XCTest
@testable import YtmRsLossless

final class ArtistSearchTests: XCTestCase {
    func testSpotifyParsesWrappedArtistsAndKeepsPagingAfterAnInvalidRow() throws {
        let engine = SpotifyEngine(session: .shared)
        let first: [String: Any] = ["item": [
            "uri": "spotify:artist:first",
            "data": ["artist": ["profile": ["name": "First"]]]
        ]]
        let second: [String: Any] = ["data": [
            "uri": "spotify:artist:second",
            "profile": ["name": "Second"]
        ]]
        let search: [String: Any] = ["searchV2": [
            "topResultsV2": ["itemsV2": [first]],
            "artists": ["items": [first, [:], second], "totalCount": 8]
        ]]

        let page = try XCTUnwrap(engine.parseDesktopArtistPage(["data": search], offset: 0, limit: 20))

        XCTAssertEqual(page.artists.map(\.id), ["first", "second"])
        XCTAssertEqual(page.continuation, "3")
    }

    func testSpotifyUsesAdvertisedOffsetAndStopsAtTheEnd() throws {
        let engine = SpotifyEngine(session: .shared)
        let row: [String: Any] = ["data": ["uri": "spotify:artist:artist", "profile": ["name": "Artist"]]]
        let search: [String: Any] = ["searchV2": [
            "artists": ["items": [row], "pagingInfo": ["nextOffset": 16], "totalCount": 17]
        ]]
        let last: [String: Any] = ["searchV2": [
            "artists": ["items": [row], "totalCount": 17]
        ]]

        let firstPage = try XCTUnwrap(engine.parseDesktopArtistPage(["data": search], offset: 10, limit: 20))
        let lastPage = try XCTUnwrap(engine.parseDesktopArtistPage(["data": last], offset: 16, limit: 20))

        XCTAssertEqual(firstPage.continuation, "16")
        XCTAssertNil(lastPage.continuation)
    }

    func testYouTubeArtistSearchKeepsTopResultAndAllUniqueArtists() {
        let engine = YtmEngine(session: .shared)
        let top: [String: Any] = ["musicCardShelfRenderer": [
            "title": ["runs": [["text": "Top Artist", "navigationEndpoint": endpoint("UC0")]]]
        ]]
        let rows = (0..<16).map { index -> [String: Any] in
            ["musicResponsiveListItemRenderer": [
                "flexColumns": [["musicResponsiveListItemFlexColumnRenderer": [
                    "text": ["runs": [["text": "Artist \(index)"]]]
                ]]],
                "navigationEndpoint": endpoint("UC\(index)"),
                "overlay": ["content": ["watchEndpoint": ["videoId": "unused"]]]
            ]]
        }
        let shelf: [String: Any] = ["musicShelfRenderer": [
            "title": ["runs": [["text": "Nghệ sĩ"]]],
            "contents": rows,
            "continuations": [["nextContinuationData": ["continuation": "second-page"]]]
        ]]

        let page = engine.parseArtistSearchPage(["contents": [top, shelf]])

        XCTAssertEqual(page.continuation, "second-page")
        XCTAssertEqual(page.artists.count, 16)
        XCTAssertEqual(page.artists.first?.title, "Top Artist")
        XCTAssertEqual(page.artists.last?.id, "UC15")
    }

    func testYouTubeContinuationDecodesAnArtistAndSkipsExplicitNonArtistChannels() {
        let engine = YtmEngine(session: .shared)
        let page = engine.parseArtistSearchPage(["continuationContents": ["musicShelfContinuation": ["contents": [
            ["musicTwoRowItemRenderer": [
                "title": ["simpleText": "Musician"],
                "onTap": endpoint("UC_musician")
            ]],
            ["musicTwoRowItemRenderer": [
                "title": ["simpleText": "Profile"],
                "navigationEndpoint": endpoint("UC_profile", type: "MUSIC_PAGE_TYPE_USER_CHANNEL")
            ]],
            ["continuationItemRenderer": [
                "continuationEndpoint": ["continuationCommand": ["token": "following-page"]]
            ]]
        ]]]])

        XCTAssertEqual(page.artists.map(\.id), ["UC_musician"])
        XCTAssertEqual(page.continuation, "following-page")
    }

    private func endpoint(_ id: String, type: String = "MUSIC_PAGE_TYPE_ARTIST") -> [String: Any] {
        ["browseEndpoint": [
            "browseId": id,
            "browseEndpointContextSupportedConfigs": ["browseEndpointContextMusicConfig": ["pageType": type]]
        ]]
    }
}
