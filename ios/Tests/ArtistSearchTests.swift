import XCTest
@testable import YtmRsLossless

final class ArtistSearchTests: XCTestCase {
    func testYouTubeSearchIncludesRowsWithOnlyTitleWatchLinks() throws {
        let engine = YtmEngine(session: .shared)
        let rows: [[String: Any]] = ["first", "second", "third", "first"].map { id in
            let run: [String: Any] = ["text": "Tìm em", "navigationEndpoint": ["watchEndpoint": ["videoId": id]]]
            let column: [String: Any] = ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [run]]]]
            return ["musicResponsiveListItemRenderer": ["flexColumns": [column], "playlistItemData": ["videoId": ""]]]
        }
        let songs = engine.parseSearchSongs(["musicShelfRenderer": ["contents": rows]])
        XCTAssertEqual(songs.map(\.id), ["first", "second", "third"])
        let first = try XCTUnwrap(songs.first)
        var result = SearchResponse(query: " tìm em ", tracks: songs)
        XCTAssertEqual(result.youtubeTop, .song(first))
        let artist = CardItem(title: "Tìm Em", kind: "artist", id: "UCfirst")
        result.artists = [artist]
        XCTAssertEqual(result.youtubeTop, .music(artist))
        result.query = "tìm"
        XCTAssertEqual(result.youtubeTop, .song(first))
        XCTAssertNil(SearchResponse().youtubeTop)
    }

    func testYouTubeFilteredCardsKeepOrderAndSeparateKinds() {
        let engine = YtmEngine(session: .shared)
        let rows: [[String: Any]] = ["UCfirst", "MPREalbum", "VLlist", "UCsecond", "UCfirst"].map { id in
            let column: [String: Any] = ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [["text": id]]]]]
            let row: [String: Any] = ["flexColumns": [column], "navigationEndpoint": ["browseEndpoint": ["browseId": id]]]
            return ["musicResponsiveListItemRenderer": row]
        }
        let page: [String: Any] = ["musicShelfRenderer": ["contents": rows]]
        XCTAssertEqual(engine.parseSearchCards(page, kind: "artist").map(\.id), ["UCfirst", "UCsecond"])
        XCTAssertEqual(engine.parseSearchCards(page, kind: "album").map(\.id), ["MPREalbum"])
        XCTAssertEqual(engine.parseSearchCards(page, kind: "playlist").map(\.id), ["VLlist"])
    }

    func testLocalSpotifyMatchesWithoutAccentsAndDeduplicates() {
        let song = TrackItem(id: "sp:1", title: "Tìm Em", artist: "Bảo Anh", spotify: true)
        let artist = CardItem(title: "Bảo Anh", kind: "artist", id: "artist")
        let result = SearchResponse.localSpotify(query: " bao anh ", tracks: [[song], [song]],
                                                 cards: [artist, artist], shows: [], episodes: [])
        XCTAssertEqual(result.tracks, [song])
        XCTAssertEqual(result.artists, [artist])
        XCTAssertTrue(result.albums.isEmpty)
        XCTAssertTrue(result.playlists.isEmpty)
    }

    func testLocalSpotifyFindsEpisodeByShowAndPreservesPlaybackData() {
        let show = SpotifyPodcastShow(id: "a", title: "The Daily", publisher: "News", artwork: nil)
        let episode = SpotifyPodcastEpisode(id: "b", title: "Today", description: "", artwork: nil,
                                            durationMs: 9000, releaseDate: "", explicit: false, show: show,
                                            videoAvailable: true)
        let result = SearchResponse.localSpotify(query: "daily", tracks: [], cards: [],
                                                 shows: [show], episodes: [episode, episode])
        XCTAssertEqual(result.podcasts?.episodes, [episode])
        XCTAssertEqual(result.podcasts?.shows, [show])
        let empty = SearchResponse.localSpotify(query: "unrelated", tracks: [], cards: [],
                                                shows: [show], episodes: [episode])
        XCTAssertEqual(empty.podcasts?.isEmpty, true)
    }

    func testArtistRankingKeepsTheExactArtistAndTheLongerPrefixMatch() {
        let unrelated = CardItem(title: "Other", kind: "artist", id: "other")
        let exact = CardItem(title: "Yoa", kind: "artist", id: "yoa")
        let completion = CardItem(title: "YOASOBI", kind: "artist", id: "yoasobi")

        let ranked = ArtistSearchPage.ranked([unrelated, exact, completion, completion], for: "yoa")

        XCTAssertEqual(ranked.map(\.id), ["yoa", "yoasobi", "other"])
        XCTAssertTrue(ArtistSearchPage.name("Mỹ Tâm", startsWith: "my t"))
    }

    func testArtistRankingDoesNotTruncateMultiplePages() {
        let artists = (0..<72).map { CardItem(title: "Artist \($0)", kind: "artist", id: String($0)) }

        XCTAssertEqual(ArtistSearchPage.ranked(artists + artists, for: "").map(\.id), artists.map(\.id))
    }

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

    func testSpotifyFollowedArtistsUsesTheNextCursorAndStopsAtNullNext() throws {
        let engine = SpotifyEngine(session: .shared)
        let items = [["id": "first", "name": "First"], ["id": "second", "name": "Second"]]
        let first = try engine.parseFollowedArtistsPage(["artists": [
            "items": items,
            "next": "https://api.spotify.com/v1/me/following?type=artist&after=more",
            "cursors": ["after": "second"]
        ]])
        let last = try engine.parseFollowedArtistsPage(["artists": [
            "items": items,
            "next": NSNull(),
            "cursors": ["after": "second"]
        ]])

        XCTAssertEqual(first.artists.map(\.id), ["first", "second"])
        XCTAssertEqual(first.continuation, "more")
        XCTAssertNil(last.continuation)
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

    func testYouTubeSubscriptionsKeepsChannelsAndReadsWrappedBrowseContinuations() throws {
        let engine = YtmEngine(session: .shared)
        let channel: [String: Any] = ["musicResponsiveListItemRenderer": [
            "flexColumns": [["musicResponsiveListItemFlexColumnRenderer": [
                "text": ["runs": [["text": "Subscribed channel"]]]
            ]]],
            "navigationEndpoint": endpoint("UC_channel", type: "MUSIC_PAGE_TYPE_USER_CHANNEL")
        ]]
        let continuation: [String: Any] = ["continuationItemRenderer": [
            "continuationEndpoint": ["commandExecutorCommand": ["commands": [
                ["continuationCommand": ["request": "CONTINUATION_REQUEST_TYPE_BROWSE", "token": "more"]]
            ]]]
        ]]
        let first = try engine.parseSubscribedArtistsPage(["contents": ["musicShelfRenderer": [
            "contents": [channel, continuation]
        ]]])
        let last = try engine.parseSubscribedArtistsPage(["onResponseReceivedActions": [
            ["appendContinuationItemsAction": ["continuationItems": [channel]]]
        ]], isContinuation: true)
        let legacy = try engine.parseSubscribedArtistsPage(["continuationContents": ["musicShelfContinuation": [
            "contents": [channel],
            "continuations": [["nextContinuationData": ["continuation": "legacy-next"]]]
        ]]], isContinuation: true)

        XCTAssertEqual(first.artists.map(\.id), ["UC_channel"])
        XCTAssertEqual(first.continuation, "more")
        XCTAssertEqual(last.artists.map(\.id), ["UC_channel"])
        XCTAssertNil(last.continuation)
        XCTAssertEqual(legacy.artists.map(\.id), ["UC_channel"])
        XCTAssertEqual(legacy.continuation, "legacy-next")
        XCTAssertThrowsError(try engine.parseSubscribedArtistsPage(["contents": [:]], isContinuation: true))
    }

    private func endpoint(_ id: String, type: String = "MUSIC_PAGE_TYPE_ARTIST") -> [String: Any] {
        ["browseEndpoint": [
            "browseId": id,
            "browseEndpointContextSupportedConfigs": ["browseEndpointContextMusicConfig": ["pageType": type]]
        ]]
    }
}
