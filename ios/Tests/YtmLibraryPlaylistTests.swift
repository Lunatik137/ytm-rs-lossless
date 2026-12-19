import Foundation
import XCTest
@testable import YtmRsLossless

final class YtmLibraryPlaylistTests: XCTestCase {
    func testOwnedPlaylistRequiresEditableHeaderForTheRequestedPlaylist() throws {
        let response = playlistPage(["musicEditablePlaylistDetailHeaderRenderer": ["playlistId": "PL_owned"]])

        XCTAssertTrue(try YtmLibraryPlaylist.isOwned(response, id: "PL_owned"))
        XCTAssertThrowsError(try YtmLibraryPlaylist.isOwned(response, id: "PL_other"))
    }

    func testSavedPlaylistUsesUnsaveAndAnUnknownPageDoesNotAuthorizeRemoval() throws {
        let response = playlistPage(["musicResponsiveHeaderRenderer": ["title": "Saved playlist"]])

        XCTAssertFalse(try YtmLibraryPlaylist.isOwned(response, id: "PL_saved"))
        XCTAssertThrowsError(try YtmLibraryPlaylist.isOwned(playlistPage([:]), id: "PL_saved"))
    }

    func testPlaylistWriteAcceptsBrowseIDAndRejectsLikedMusicAndInvalidIDs() throws {
        XCTAssertEqual(try YtmLibraryPlaylist.id("VLPL_owned"), "PL_owned")
        XCTAssertEqual(try YtmLibraryPlaylist.id("PL_saved"), "PL_saved")
        XCTAssertThrowsError(try YtmLibraryPlaylist.id("VLLM"))
        XCTAssertThrowsError(try YtmLibraryPlaylist.id("PL/owned"))
    }

    func testRemoveTrackUsesPlaylistEntryIDsAndOnlyTargetsTheSelectedVideo() {
        func row(_ video: String, _ entry: String) -> [String: Any] {
            let action = ["action": "ACTION_REMOVE_VIDEO", "setVideoId": entry]
            let endpoint = ["playlistEditEndpoint": ["actions": [action]]]
            let item = ["menuServiceItemRenderer": ["serviceEndpoint": endpoint]]
            return ["musicResponsiveListItemRenderer": [
                "playlistItemData": ["videoId": video],
                "menu": ["menuRenderer": ["items": [item]]]
            ]]
        }
        let page = ["contents": [row("target", "a"), row("other", "b"), row("target", "c"), row("target", "a")]]

        let actions = YtmLibraryPlaylist.removalActions(in: page, videoID: "target")

        XCTAssertEqual(actions.map { $0["setVideoId"] }, ["a", "c"])
        XCTAssertTrue(actions.allSatisfy { $0["removedVideoId"] == "target" && $0["action"] == "ACTION_REMOVE_VIDEO" })
        XCTAssertTrue(YtmLibraryPlaylist.removalActions(in: page, videoID: "missing").isEmpty)
    }

    private func playlistPage(_ header: [String: Any]) -> [String: Any] {
        let content = ["sectionListRenderer": ["contents": [header]]]
        let tabs = [["tabRenderer": ["content": content]]]
        return ["contents": ["twoColumnBrowseResultsRenderer": ["tabs": tabs]]]
    }
}
