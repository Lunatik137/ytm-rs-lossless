import Foundation
import XCTest
@testable import YtmRsLossless

final class SpotifyPodcastFollowTests: XCTestCase {
    func testFollowMultipleShowsFallsBackToSavedShowsAPIWithBareIDs() async throws {
        let follow = SpotifyPodcastFollowRequest(ids: ["showA", "showB"], following: true)
        var paths: [String] = []

        try await follow.send { path, query, method in
            paths.append(path)
            XCTAssertEqual(method, "PUT")
            if path == "/v1/me/library" {
                XCTAssertEqual(query, [.init(name: "uris", value: "spotify:show:showA,spotify:show:showB")])
                throw NSError(domain: "SpotifyEngine", code: 404)
            }
            XCTAssertEqual(query, [.init(name: "ids", value: "showA,showB")])
        } webPlayer: {
            XCTFail("The saved shows API already accepted the write")
        }

        XCTAssertEqual(paths, ["/v1/me/library", "/v1/me/shows"])
    }

    func testUnfollowKeepsDeleteMethodAndReachesWebPlayerWhenBothRoutesRejectIt() async throws {
        let follow = SpotifyPodcastFollowRequest(ids: ["showA"], following: false)
        var paths: [String] = []

        try await follow.send { path, _, method in
            paths.append(path)
            XCTAssertEqual(method, "DELETE")
            throw NSError(domain: "SpotifyEngine", code: 403)
        } webPlayer: {
            paths.append("web-player")
        }

        XCTAssertEqual(paths, ["/v1/me/library", "/v1/me/shows", "web-player"])
    }

    func testAuthenticationAndRateLimitErrorsStopFurtherWrites() async {
        let follow = SpotifyPodcastFollowRequest(ids: ["showA"], following: true)
        for code in [401, 429] {
            var paths: [String] = []
            do {
                try await follow.send { path, _, _ in
                    paths.append(path)
                    throw NSError(domain: "SpotifyEngine", code: code)
                } webPlayer: {
                    XCTFail("Further writes should stop after HTTP \(code)")
                }
                XCTFail("Expected HTTP \(code)")
            } catch let response as NSError {
                XCTAssertEqual(response.code, code)
            }
            XCTAssertEqual(paths, ["/v1/me/library"])
        }
    }
}
