import Foundation
import XCTest
@testable import YtmRsLossless

final class SpotifyPlaylistLoadingTests: XCTestCase {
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
