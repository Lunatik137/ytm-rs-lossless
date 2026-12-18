import XCTest
@testable import YtmRsLossless

final class PlaybackRecoveryTests: XCTestCase {
    func testAutomaticRecoveryRefreshesTheCurrentSourceThenExcludesIt() {
        var recovery = PlaybackRecovery()

        let refresh = recovery.next(after: .YOUTUBE, pinnedSource: .AUTO, youtubeOnly: false)
        XCTAssertEqual(refresh?.preferredSource, .YOUTUBE)
        XCTAssertEqual(refresh?.excludedSources, [])

        let fallback = recovery.next(after: .YOUTUBE, pinnedSource: .AUTO, youtubeOnly: false)
        XCTAssertEqual(fallback?.preferredSource, .AUTO)
        XCTAssertEqual(fallback?.excludedSources, [.YOUTUBE])
        XCTAssertNil(recovery.next(after: .JIOSAAVN, pinnedSource: .AUTO, youtubeOnly: false))
    }

    func testExactVideoAndPinnedSourcesStayOnTheirProvider() {
        var exact = PlaybackRecovery()
        XCTAssertEqual(exact.next(after: .YOUTUBE, pinnedSource: .AUTO, youtubeOnly: true)?.preferredSource, .YOUTUBE)
        XCTAssertNil(exact.next(after: .YOUTUBE, pinnedSource: .AUTO, youtubeOnly: true))

        var pinned = PlaybackRecovery()
        XCTAssertEqual(pinned.next(after: .QOBUZ_HIRES, pinnedSource: .QOBUZ_HIRES, youtubeOnly: false)?.preferredSource, .QOBUZ_HIRES)
        XCTAssertNil(pinned.next(after: .QOBUZ_HIRES, pinnedSource: .QOBUZ_HIRES, youtubeOnly: false))
    }

    func testAutomaticRecoverySkipsTheFailedExtension() {
        var recovery = PlaybackRecovery()
        let fallback = recovery.next(after: .MYSPOTI, pinnedSource: .AUTO, youtubeOnly: false)

        XCTAssertEqual(fallback?.preferredSource, .AUTO)
        XCTAssertEqual(fallback?.excludedSources, [.MYSPOTI])
        XCTAssertNil(recovery.next(after: .YOUTUBE, pinnedSource: .AUTO, youtubeOnly: false))
    }
}
