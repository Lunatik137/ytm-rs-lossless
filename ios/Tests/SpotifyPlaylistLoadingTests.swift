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

    func testIndependentSpotifyRequestBudgets() async {
        let busy: [SpotifyRequestCooldown.Intent: Int] = [.browse: 1, .search: 1]
        XCTAssertFalse(SpotifyRequestCooldown.hasCapacity(for: .browse, active: busy))
        XCTAssertTrue(SpotifyRequestCooldown.hasCapacity(for: .background, active: busy))
        XCTAssertFalse(SpotifyRequestCooldown.hasCapacity(for: .suggestion, active: [.background: 1]))
        XCTAssertTrue(SpotifyRequestCooldown.hasCapacity(for: .playback, active: [.suggestion: 1, .browse: 1]))
    }

    func testEpisodeRecoveryHonorsQuotaAndLongestHostDelay() async {
        let gate = SpotifyRequestCooldown()
        let now = Date(timeIntervalSince1970: 2000)
        _ = await gate.limited(host: "a", retryAfter: "15", now: now)
        _ = await gate.limited(host: "b", retryAfter: "25", now: now)
        let deadline = await gate.retryDate(for: ["a", "b"], now: now)
        XCTAssertEqual(deadline, now.addingTimeInterval(25))
        _ = await gate.limited(host: "a", retryAfter: "30", now: now, quota: true)
        let blocked = await gate.retryDate(for: ["a", "b"], now: now)
        XCTAssertNil(blocked)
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
            XCTAssertFalse(error.localizedDescription.contains("giây"))
        }
        try await cooldown.check(host: "another-host.example", now: now)
        try await cooldown.check(host: host, now: now.addingTimeInterval(75))
    }

    func testSpotifyCooldownKeepsLongestDeadlineAndReadsHTTPDates() async throws {
        let gate = SpotifyRequestCooldown()
        let host = "api.spotify.com"
        let now = Date(timeIntervalSince1970: 0)
        _ = await gate.limited(host: host, retryAfter: "Thu, 01 Jan 1970 00:01:00 GMT", now: now)
        let shorter = await gate.limited(host: host, retryAfter: "3", now: now.addingTimeInterval(2))
        XCTAssertEqual(SpotifyRequestCooldown.deadline(for: shorter), now.addingTimeInterval(60))
        try await gate.check(host: host, now: now.addingTimeInterval(60))
        let invalid = await gate.limited(host: "other.invalid", retryAfter: "invalid", now: now)
        XCTAssertEqual(SpotifyRequestCooldown.deadline(for: invalid), now.addingTimeInterval(30))
    }

    func testSpotifySearchSharesPendingRequestsOnlyWithinSession() async throws {
        actor Counter {
            var count = 0
            func next() -> Int { count += 1; return count }
        }
        let counter = Counter()
        let cache = SpotifySearchCache<Int>()
        let load: @Sendable () async throws -> Int = {
            try await Task.sleep(for: .milliseconds(30))
            return await counter.next()
        }
        async let suggestion = cache.result(query: "voce", generation: 1, load: load)
        async let submitted = cache.result(query: "voce", generation: 1, load: load)
        let results = try await [suggestion, submitted]
        XCTAssertEqual(results, [1, 1])
        let changed = try await cache.result(query: "voce", generation: 2, load: load)
        XCTAssertEqual(changed, 2)
    }

    func testSpotifyBackoffAndQuota() async throws {
        let gate = SpotifyRequestCooldown()
        let now = Date()
        let first = await gate.limited(host: "test", retryAfter: nil, now: now)
        XCTAssertTrue(SpotifyRequestCooldown.canRetry(first))
        let later = now.addingTimeInterval(31)
        try await gate.check(host: "test", now: later)
        let second = await gate.limited(host: "test", retryAfter: nil, now: later)
        XCTAssertEqual(SpotifyRequestCooldown.deadline(for: second), later.addingTimeInterval(60))
        let quota = await gate.limited(host: "other", retryAfter: "20", now: now, quota: true)
        XCTAssertFalse(SpotifyRequestCooldown.canRetry(quota))
        do {
            try await gate.check(host: "other", now: now)
            XCTFail("Quota must block pending requests")
        } catch { XCTAssertFalse(SpotifyRequestCooldown.canRetry(error)) }
    }

    func testCatalogDiskRecoveryExpiryAndInvalidation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = SpotifyCatalogCache(directory: dir)
        await cache.write(["track"], group: .search, key: "account1", revision: 0)
        await cache.releaseMemory()
        let restored = await cache.read([String].self, group: .search, key: "account1", age: 600)
        XCTAssertEqual(restored, ["track"])
        let other = await cache.read([String].self, group: .search, key: "account2", age: 600)
        XCTAssertNil(other)
        let expired = await cache.read([String].self, group: .search, key: "account1", age: 600, now: Date().addingTimeInterval(601))
        XCTAssertNil(expired)
        await cache.clear(.search)
        await cache.write(["late"], group: .search, key: "account1", revision: 0)
        let stale = await cache.read([String].self, group: .search, key: "account1", age: 600)
        XCTAssertNil(stale)
    }

    func testCatalogLRUAndBackgroundMemoryLimit() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = SpotifyCatalogCache(directory: dir, memoryLimit: 6, diskLimit: 9)
        for key in ["a", "b"] { await cache.write(key, group: .home, key: key, revision: 0) }
        _ = await cache.read(String.self, group: .home, key: "a", age: 60)
        await cache.write("c", group: .home, key: "c", revision: 0)
        try FileManager.default.removeItem(at: dir)
        let recent = await cache.read(String.self, group: .home, key: "a", age: 60)
        let evicted = await cache.read(String.self, group: .home, key: "b", age: 60)
        XCTAssertEqual(recent, "a")
        XCTAssertNil(evicted)
        await cache.setBackground(true)
        for key in ["a", "b", "c", "d"] { await cache.write(key, group: .home, key: key, revision: 0) }
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("home").path)
        XCTAssertEqual(files.count, 3)
        try FileManager.default.removeItem(at: dir)
        let background = await cache.read(String.self, group: .home, key: "d", age: 60)
        XCTAssertNil(background)
    }

    func testSpotifySearchFailureDoesNotPoisonRetry() async throws {
        let cache = SpotifySearchCache<Int>()
        do {
            _ = try await cache.result(query: "t", generation: 0) { throw URLError(.timedOut) }
            XCTFail("Expected a transient failure")
        } catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
        let value = try await cache.result(query: "t", generation: 0) { 7 }
        XCTAssertEqual(value, 7)
    }

    func testSpotifyCancellationDoesNotCancelAnotherListener() async throws {
        let requests = SpotifySearchCache<Int>()
        let load: @Sendable () async throws -> Int = {
            try await Task.sleep(for: .milliseconds(80))
            return 42
        }
        let preview = Task { try await requests.result(query: "music", generation: 1, load: load) }
        let search = Task { try await requests.result(query: "music", generation: 1, load: load) }
        try await Task.sleep(for: .milliseconds(20))
        preview.cancel()
        let result = try await search.value
        XCTAssertEqual(result, 42)
        do {
            _ = try await preview.value
            XCTFail("Cancelled listener must not receive a result")
        } catch is CancellationError {}
    }

    func testCatalogRejectsOversizedReplacement() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = SpotifyCatalogCache(directory: dir, memoryLimit: 5, diskLimit: 10)
        await cache.write("abc", group: .podcasts, key: "show", revision: 0)
        await cache.write("exceeds the limit", group: .podcasts, key: "show", revision: 0)
        await cache.releaseMemory()
        let result = await cache.read(String.self, group: .podcasts, key: "show", age: 60)
        XCTAssertEqual(result, "abc")
    }

    func testSpotify429BlocksOtherPathsOnlyOnSameHost() async throws {
        final class Stub: URLProtocol, @unchecked Sendable {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                let url = request.url!
                let response = HTTPURLResponse(url: url, statusCode: url.path == "/search" ? 429 : 200,
                                               httpVersion: nil, headerFields: ["Retry-After": "25"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Stub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let gate = SpotifyRequestCooldown()
        let start = Date()
        var deadlines: [Date] = []
        for path in ["search", "playlist"] {
            let url = URL(string: "https://example.invalid/" + path)!
            do {
                _ = try await gate.data(for: URLRequest(url: url), using: session)
                XCTFail("Expected a rate limit")
            } catch {
                deadlines.append(try XCTUnwrap(SpotifyRequestCooldown.deadline(for: error)))
            }
        }
        let deadline = try XCTUnwrap(deadlines.first)
        XCTAssertEqual(deadlines, [deadline, deadline])
        XCTAssertGreaterThanOrEqual(deadline.timeIntervalSince(start), 25)
        let other = URLRequest(url: URL(string: "https://other.invalid/playlist")!)
        let (_, response) = try await gate.data(for: other, using: session)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let metrics = await gate.metrics
        XCTAssertEqual(metrics["example.invalid/search"]?.limited, 1)
        XCTAssertNil(metrics["example.invalid/other"])
    }
}
