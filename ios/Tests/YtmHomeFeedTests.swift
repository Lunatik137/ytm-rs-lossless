import XCTest
@testable import YtmRsLossless

final class YtmHomeFeedTests: XCTestCase {
    func testMergeLocalizesLabelsAndPreservesMediaNames() {
        let song = TrackItem(id: "1", title: "Snowman", artist: "Sia")
        let list = CardItem(title: "Today's Hits", subtitle: "Huy Vo • 8.3M views", kind: "playlist", id: "mix")
        let rows = YtmHomeFeed.merge([
            ShelfItem(title: "Song mixes", tracks: [song]),
            ShelfItem(title: "Tuyển tập bài hát", tracks: [song]),
            ShelfItem(title: "Trending community playlists", cards: [list, list])
        ])
        XCTAssertEqual(rows.map(\.title), ["Tuyển tập bài hát", "Danh sách phát thịnh hành của cộng đồng"])
        XCTAssertEqual(rows.first?.tracks, [song])
        XCTAssertEqual(rows.last?.cards.map(\.title), ["Today's Hits"])
        XCTAssertEqual(rows.last?.cards.first?.subtitle, "Huy Vo • 8.3M lượt xem")
        XCTAssertEqual(YtmHomeFeed.label("Trên đường đi làm"), "Trên đường đi làm")
    }

    func testRefreshReplacesContentsWithoutReorderingReturningSections() {
        let old = [ShelfItem(title: "A"), ShelfItem(title: "B"), ShelfItem(title: "Old")]
        let latest = TrackItem(id: "new")
        let rows = YtmHomeFeed.merge([ShelfItem(title: "B"), ShelfItem(title: "C"),
                                      ShelfItem(title: "A", tracks: [latest])], previous: old)
        XCTAssertEqual(rows.map(\.title), ["A", "B", "C"])
        XCTAssertEqual(rows.first?.tracks, [latest])
        let partial = YtmHomeFeed.merge([ShelfItem(title: "B", tracks: [latest])], previous: old, partial: true)
        XCTAssertEqual(partial.map(\.title), old.map(\.title))
        XCTAssertEqual(partial[1].tracks, [latest])
    }

    func testPaginationUsesPageCursorInsteadOfCarouselCursor() {
        let section: [String: Any] = [
            "contents": [["continuations": [["nextContinuationData": ["continuation": "inner"]]]]],
            "continuations": [["nextContinuationData": ["continuation": "page"]]]
        ]
        let tab: [String: Any] = ["selected": true, "content": ["sectionListRenderer": section]]
        let browse = ["tabs": [["tabRenderer": tab]]]
        XCTAssertEqual(YtmHomeFeed.continuation(["contents": ["singleColumnBrowseResultsRenderer": browse]]), "page")
        XCTAssertEqual(YtmHomeFeed.continuation(["continuationContents": ["sectionListContinuation": section]]), "page")
        XCTAssertNil(YtmHomeFeed.continuation([:]))
    }
}
