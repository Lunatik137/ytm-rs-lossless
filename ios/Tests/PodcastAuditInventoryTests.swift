#if DEBUG
import Foundation
import XCTest
@testable import YtmRsLossless

final class PodcastAuditInventoryTests: XCTestCase {
    func testNextOffsetUsesProviderRowsNotUsableResults() throws {
        let first = try PodcastAuditCoverage.page([
            "items": [["id": "episode"], ["id": "not-an-episode"], ["id": "episode"]],
            "totalCount": 5
        ], offset: 0, limit: 3) { row in
            (row["id"] as? String) == "episode" ? "episode" : nil
        }
        XCTAssertEqual(first.items, ["episode", "episode"])
        XCTAssertEqual(first.next, 3)
        XCTAssertNil(first.issue)

        let last = try PodcastAuditCoverage.page([
            "items": [["id": "other"], ["id": "last"]], "total": 5, "next": NSNull()
        ], offset: 3, limit: 3) { $0["id"] as? String }
        XCTAssertEqual(last.items, ["other", "last"])
        XCTAssertNil(last.next)
        XCTAssertNil(last.issue)
    }

    func testDamagedRowsKeepOtherItemsWithoutClaimingComplete() throws {
        let page = try PodcastAuditCoverage.page([
            "items": [["id": "first"], NSNull(), ["id": "third"]], "total": 4
        ], offset: 0, limit: 3) { $0["id"] as? String }
        XCTAssertEqual(page.items, ["first", "third"])
        XCTAssertEqual(page.next, 3)
        XCTAssertNotNil(page.issue)
    }

    func testEmptyPageBeforeAdvertisedEndAndBackwardsCursorAreIncomplete() throws {
        let empty = try PodcastAuditCoverage.page(["items": [], "total": 40], offset: 20, limit: 20) { _ in 1 }
        XCTAssertNotNil(empty.issue)
        XCTAssertNil(empty.next)
        let backwards = try PodcastAuditCoverage.page([
            "items": [["id": "first"]], "next": "https://api.spotify.com/v1/shows/abc?offset=20"
        ], offset: 20, limit: 20) { _ in 1 }
        XCTAssertNotNil(backwards.issue)
        XCTAssertNil(backwards.next)
    }

    func testMalformedNextAndUnconfirmedShortPageAreIncomplete() throws {
        let malformed = try PodcastAuditCoverage.page([
            "items": [["id": "first"]], "next": "source-specific-page"
        ], offset: 0, limit: 20) { _ in 1 }
        XCTAssertNotNil(malformed.issue)
        let short = try PodcastAuditCoverage.page(["items": [["id": "first"]]], offset: 0, limit: 20) { _ in 1 }
        XCTAssertNotNil(short.issue)
    }

    func testRelativeSearchNextUsesOffsetWithoutExportingQuery() throws {
        let page = try PodcastAuditCoverage.page([
            "items": [["id": "first"]], "total": 2, "next": "/v1/search?type=episode&q=private&offset=1"
        ], offset: 0, limit: 10) { $0["id"] as? String }
        XCTAssertEqual(page.next, 1)
        XCTAssertEqual(page.items, ["first"])
        XCTAssertNil(page.issue)
    }

    func testHomeSectionWithMoreItemsReportsItsOwnTitleAndPartialCoverage() throws {
        let id = "Abcdefghijklmnopqrstuv"
        let episode: [String: Any] = ["uri": "spotify:episode:\(id)", "__typename": "Episode", "name": "Episode"]
        let response: [String: Any] = ["data": ["home": ["sectionContainer": ["sections": ["items": [
            ["data": ["title": ["transformedLabel": "Your picks"]],
             "sectionItems": ["items": [["content": ["data": episode]]], "totalCount": 19]]
        ]]]]]]
        let shelves = try PodcastAuditHome.shelves(response, label: "Session")
        let shelf = try XCTUnwrap(shelves.first { $0.title == "Session: Your picks" })
        XCTAssertEqual(shelf.episodes.map(\.id), [id])
        XCTAssertNotNil(shelf.issue)
        XCTAssertNotNil(shelves.first { $0.title == "Session" }?.issue)
    }
}
#endif
