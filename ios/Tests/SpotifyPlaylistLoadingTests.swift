import Foundation
import XCTest
@testable import YtmRsLossless

final class SpotifyPlaylistLoadingTests: XCTestCase {
    func testDeletingPlaylistRowKeepsFollowingRowsIdentifiable() {
        let old = PlaylistRowIndex.rows(["one", "two", "two"], by: \.self)
        let new = PlaylistRowIndex.rows(["two", "two"], by: \.self)
        XCTAssertEqual(new.map(\.id), old.dropFirst().map(\.id))
        XCTAssertNotEqual(new[0].id, new[1].id)
        XCTAssertEqual(new.map(\.index), [0, 1])
    }

    func testPlaylistDeleteFollowsDragAndNeedsAnActualLongLeftSwipe() {
        XCTAssertEqual(PlaylistDeleteSwipe.distance(wasOpen: false, translation: -155, rowWidth: 360), 155)
        XCTAssertEqual(PlaylistDeleteSwipe.distance(wasOpen: true, translation: -400, rowWidth: 360), 360)
        XCTAssertEqual(PlaylistDeleteSwipe.distance(wasOpen: false, translation: 90, rowWidth: 360), 0)
        XCTAssertFalse(PlaylistDeleteSwipe.commits(wasOpen: false, translation: -155, rowWidth: 360))
        XCTAssertTrue(PlaylistDeleteSwipe.commits(wasOpen: false, translation: -240, rowWidth: 360))
        XCTAssertTrue(PlaylistDeleteSwipe.commits(wasOpen: true, translation: -155, rowWidth: 360))
        XCTAssertFalse(PlaylistDeleteSwipe.commits(wasOpen: true, translation: 30, rowWidth: 360))
    }

    func testPlaylistSwipeOnlyRevealsDeleteOnLeftSwipeAndClosesOnRightSwipe() {
        XCTAssertFalse(PlaylistDeleteSwipe.opens(wasOpen: false, translation: 80, projected: 120))
        XCTAssertFalse(PlaylistDeleteSwipe.opens(wasOpen: false, translation: -8, projected: -90))
        XCTAssertTrue(PlaylistDeleteSwipe.opens(wasOpen: false, translation: -45, projected: -45))
        XCTAssertTrue(PlaylistDeleteSwipe.opens(wasOpen: false, translation: -18, projected: -70))
        XCTAssertFalse(PlaylistDeleteSwipe.opens(wasOpen: true, translation: 50, projected: 60))
        XCTAssertTrue(PlaylistDeleteSwipe.opens(wasOpen: true, translation: 6, projected: 8))
    }

    func testPlaylistDraftPreservesMixedOrderAndDistinctOccurrences() {
        let track = TrackItem(id: "sp:abc", title: "Track")
        let episode = SpotifyPodcastEpisode(id: "xyz", title: "Episode", description: "", artwork: nil,
                                            durationMs: 1, releaseDate: "", explicit: false, show: nil)
        let order = ["spotify:track:abc", "spotify:episode:xyz", "spotify:track:abc"]
        let rows = PlaylistDraftItem.items(tracks: [track, track], episodes: [episode], order: order)
        XCTAssertEqual(rows.map(\.uri), order)
        XCTAssertEqual(Set(rows.map(\.id)).count, 3)
        XCTAssertThrowsError(try PlaylistEditPlan(original: order, desired: Array(order.dropLast())))
    }

    func testMixedQueueKeepsOccurrencesAndStopsAtPlaylistBoundaries() throws {
        let song = TrackItem(id: "sp:abc", title: "Song")
        let episode = SpotifyPodcastEpisode(id: "xyz", title: "Talk", description: "", artwork: nil,
                                            durationMs: 4000, releaseDate: "", explicit: false, show: nil)
        let order = ["spotify:track:abc", "spotify:episode:xyz", "spotify:track:abc"]
        let rows = PlaylistDraftItem.items(tracks: [song, song], episodes: [episode], order: order)
        var queue = try XCTUnwrap(MixedPlaylistQueue(rows, startingAt: rows[1].id))
        XCTAssertEqual(queue.current.episode, episode)
        XCTAssertTrue(queue.select(queue.index + 1))
        XCTAssertEqual(queue.current.id, rows.last?.id)
        XCTAssertFalse(queue.select(queue.index + 1))
        XCTAssertEqual(queue.index, 2)
        XCTAssertTrue(queue.select(queue.index - 1))
        queue.append(song)
        queue.setShuffle(true)
        XCTAssertEqual(queue.current.episode, episode)
        XCTAssertEqual(Set(queue.rows.map(\.id)).count, 4)
        queue.setShuffle(false)
        XCTAssertEqual(queue.rows.map(\.uri), order + ["spotify:track:abc"])
        XCTAssertFalse(queue.select(-1))
        XCTAssertNil(MixedPlaylistQueue(rows, startingAt: 999))
        XCTAssertNil(MixedPlaylistQueue([rows[0]]))
    }

    func testPlaylistEditPlanAppliesDeletesBeforeMoves() throws {
        let original = ["a", "b", "c", "d"]
        for desired in [[], ["b"], ["d", "b", "a"], ["c", "d", "b"], ["b", "c", "d", "a"], original] {
            let plan = try PlaylistEditPlan(original: original, desired: desired)
            var result = original.filter { !plan.removed.contains($0) }
            for move in plan.moves {
                let item = result.remove(at: move.from)
                result.insert(item, at: move.before > move.from ? move.before - 1 : move.before)
            }
            XCTAssertEqual(result, desired)
        }
        XCTAssertThrowsError(try PlaylistEditPlan(original: original, desired: ["other"]))
    }

    func testSpotifyEditingUsesAccountIDAndNeverDisplayNameOrLibraryMembership() {
        let profile = SpotifyPlaylistPayload.userID(["id": "listener", "display_name": "Mingg"])
        let other = SpotifyPlaylistPayload(["owner": ["id": "creator", "display_name": "Mingg"]])
        let missing = SpotifyPlaylistPayload(["ownerV2": ["data": ["name": "Mingg"]]])
        XCTAssertFalse(SpotifyPlaylistPayload.owns(other.ownerID, accountID: profile))
        XCTAssertFalse(SpotifyPlaylistPayload.owns(missing.ownerID, accountID: profile))
        XCTAssertFalse(SpotifyPlaylistPayload.owns(nil, accountID: nil))
        XCTAssertFalse(SpotifyPlaylistPayload.owns("", accountID: ""))
        XCTAssertNil(SpotifyPlaylistPayload.userID(["uri": "spotify:playlist:listener"]))
    }

    func testSpotifyOwnerSurvivesDetailAndCardConversionAndAccountSwitch() throws {
        let web = SpotifyPlaylistPayload(["ownerV2": ["data": ["uri": "spotify:user:creator"]]])
        let rest = SpotifyPlaylistPayload(["owner": ["id": "creator"]])
        XCTAssertEqual(web.ownerID, rest.ownerID)
        let playlist = CollectionDetail(kind: "playlist", platform: .SPOTIFY, spotifyOwnerID: web.ownerID)
        let data = try JSONEncoder().encode(playlist.playlistCard)
        let cached = try JSONDecoder().decode(CardItem.self, from: data)
        XCTAssertTrue(SpotifyPlaylistPayload.owns(cached.spotifyOwnerID, accountID: "creator"))
        XCTAssertFalse(SpotifyPlaylistPayload.owns(cached.spotifyOwnerID, accountID: "another"))
        XCTAssertFalse(SpotifyPlaylistPayload.owns(cached.spotifyOwnerID, accountID: nil))
    }

    func testPlaylistSuggestionsExcludeExistingDuplicatesAndOtherProviders() {
        let existing = TrackItem(id: "sp:one", title: "One")
        let next = TrackItem(id: "sp:two", title: "Two")
        let candidates = PlaylistSuggestions.candidates([
            TrackItem(id: "one", title: "One", spotify: true),
            TrackItem(id: "youtube", title: "Video"), next, next
        ], excluding: [existing], mode: .SPOTIFY)
        XCTAssertEqual(candidates, [next])
        XCTAssertEqual(PlaylistSuggestions.page(candidates, offset: 5), [next])
        XCTAssertTrue(PlaylistSuggestions.page([], offset: 5).isEmpty)
    }

    func testPlaylistSuggestionsWrapAfterRefresh() {
        let tracks = (0..<7).map { TrackItem(id: "sp:\($0)", title: "Song") }
        XCTAssertEqual(PlaylistSuggestions.page(tracks, offset: 5).map(\.id),
                       ["sp:5", "sp:6", "sp:0", "sp:1", "sp:2"])
    }

    func testPlaylistReadsEpisodesWithoutTreatingTracksAsEpisodes() {
        let id = "1234567890123456789012"
        let episode = ["uri": "spotify:episode:\(id)", "name": "Episode", "type": "episode"]
        let track = ["uri": "spotify:track:\(id)", "name": "Track"]
        let rest = SpotifyPlaylistPayload(["items": ["items": [["item": episode], ["item": track]]]])
        let web = SpotifyPlaylistPayload(["content": ["items": [["itemV2": ["data": episode]]]]])
        XCTAssertEqual(rest.episodes.map(\.id), [id])
        XCTAssertEqual(web.episodes.map(\.id), [id])
    }

    func testEmptyPlaylistIsRecognizedWithoutRestFallback() {
        let empty = SpotifyPlaylistPayload(["content": ["totalCount": 0, "items": [] as [Any]]])
        XCTAssertTrue(empty.isKnownEmpty)
        XCTAssertTrue(SpotifyPlaylistPayload(["content": ["totalCount": 0]]).isKnownEmpty)
        XCTAssertFalse(SpotifyPlaylistPayload(["content": ["totalCount": 2, "items": [] as [Any]]]).isKnownEmpty)
        XCTAssertFalse(SpotifyPlaylistPayload(["name": "No items field"]).isKnownEmpty)
    }

    func testRestPayloadReadsCurrentAndLegacyPlaylistItems() {
        let row = ["item": ["id": "spotify-id"]]
        let page: [String: Any] = ["items": [row], "total": 1]
        for container in ["items", "tracks"] {
            let payload = SpotifyPlaylistPayload([container: page])
            XCTAssertEqual(payload.rows?.count, 1)
            XCTAssertEqual(payload.total, 1)
            XCTAssertFalse(payload.isKnownEmpty)
        }
    }

    func testRetryAfterBlocksRepeatRequestsUntilDeadline() async throws {
        let cooldown = SpotifyRequestCooldown()
        let now = Date(timeIntervalSince1970: 1_000)
        let host = "api.spotify.com"
        let error = await cooldown.limited(host: host, retryAfter: "75", now: now)
        XCTAssertEqual(error.code, 429)

        do {
            try await cooldown.check(host: host, now: now.addingTimeInterval(74))
            XCTFail("A request was allowed before the Retry-After deadline")
        } catch let error as NSError {
            XCTAssertEqual(error.code, 429)
            XCTAssertTrue(error.localizedDescription.contains("1 giây"))
        }
        try await cooldown.check(host: "another-host.example", now: now)
        try await cooldown.check(host: host, now: now.addingTimeInterval(75))
    }
}
