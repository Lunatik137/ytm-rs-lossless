import XCTest
import Foundation
@testable import YtmRsLossless

final class PodcastTranscriptDisplayTests: XCTestCase {
    private func cue(_ start: Double, _ end: Double, _ text: String = "sample") -> PodcastPreviewCue {
        PodcastPreviewCue(start: start, end: end, text: text)
    }

    func testTimedAndPlainSourcesDoNotHideEachOther() {
        let display = PodcastTranscriptDisplay([cue(2, 5)])
        XCTAssertEqual(display.mode(hasParagraphs: true, hasCaption: true), .timed)
        XCTAssertEqual(display.mode(hasParagraphs: true, hasCaption: true, preferPlain: true), .paragraphs)
        XCTAssertEqual(display.mode(hasParagraphs: false, hasCaption: true, preferPlain: true), .timed)
        let empty = PodcastTranscriptDisplay()
        XCTAssertEqual(empty.mode(hasParagraphs: true, hasCaption: false), .paragraphs)
        XCTAssertEqual(empty.mode(hasParagraphs: false, hasCaption: true), .liveCaption)
        XCTAssertEqual(empty.mode(hasParagraphs: false, hasCaption: false), .unavailable)
        XCTAssertNil(empty.activeIndex(at: 2500))
    }

    func testPlayPauseBufferSeekBackAndResumeDriveBothReadAlongSurfaces() {
        let display = PodcastTranscriptDisplay([cue(1, 2, "one"), cue(3, 4, "two")])
        func showing(_ position: Int, _ elapsed: Double, paused: Bool = false, buffering: Bool = false) -> String? {
            let event = PodcastPlaybackProgress(positionMs: position, durationMs: 0, paused: paused, buffering: buffering)
            let clock = event.estimatedPosition(after: elapsed)
            let ms = PodcastTranscriptDisplay.milliseconds(position: clock, sectionOffset: 0)
            return display.activeIndex(at: ms).map { display.lines[$0].text }
        }
        XCTAssertEqual(showing(1100, 0), "one")
        XCTAssertNil(showing(1900, 0.25))
        XCTAssertEqual(showing(1900, 1, paused: true), "one")
        XCTAssertEqual(showing(3200, 0.9, buffering: true), "two")
        XCTAssertEqual(showing(1500, 0, paused: true), "one")
        XCTAssertNil(showing(1500, 0.6))
        XCTAssertEqual(showing(3100, 0), "two")
    }

    func testClockClampsToKnownDurationAndHandlesUnknownDurationAndInvalidElapsed() {
        let known = PodcastPlaybackProgress(positionMs: 4500, durationMs: 5000, paused: false, buffering: false)
        XCTAssertEqual(known.estimatedPosition(after: 1), 5)
        let unknown = PodcastPlaybackProgress(positionMs: 4500, durationMs: 0, paused: false, buffering: false)
        XCTAssertEqual(unknown.estimatedPosition(after: 0.25), 4.75)
        XCTAssertEqual(unknown.estimatedPosition(after: .nan), 4.5)
        XCTAssertEqual(unknown.estimatedPosition(after: -2), 4.5)
    }

    func testOffsetOverlapSeekAndGapsChooseOnlyAnActiveCue() {
        let display = PodcastTranscriptDisplay([cue(3, 4, "inner"), cue(7, 8, "last"), cue(2, 6, "outer")])
        func line(_ ms: Int64) -> String? { display.activeIndex(at: ms).map { display.lines[$0].text } }
        XCTAssertNil(line(1999))
        XCTAssertEqual(line(2000), "outer")
        XCTAssertEqual(line(3000), "inner")
        XCTAssertEqual(line(4000), "outer")
        XCTAssertNil(line(6000))
        XCTAssertEqual(line(PodcastTranscriptDisplay.milliseconds(position: 6, sectionOffset: 0.75) + 250), "last")
        XCTAssertEqual(line(3000), "inner")
        XCTAssertNil(line(8000))
    }

    func testOnlySuppliedValidWordTimestampsDriveWordHighlighting() {
        var exact = cue(1, 3, "first next")
        exact.timedWords = [LyricWord(startMs: 1050, durMs: 600, text: "first"),
                            LyricWord(startMs: 2100, durMs: 400, text: "next")]
        var broken = cue(8, 9)
        broken.timedWords = [LyricWord(startMs: 50, durMs: .max, text: "broken")]
        let display = PodcastTranscriptDisplay([cue(4, 6, "line only"), exact, broken])
        XCTAssertEqual(display.lines.map(\.words), [exact.timedWords, [], []])
    }

    func testBadTimeAndInvalidCuesNeverHighlightOrCrash() {
        let display = PodcastTranscriptDisplay([cue(.nan, 3), cue(4, 4), cue(0, .infinity),
                                               cue(-1, 4), cue(3, 5, "  "), cue(0, 1)])
        XCTAssertEqual(display.lines.count, 1)
        for position in [Double.nan, .infinity, .greatestFiniteMagnitude] {
            XCTAssertNil(display.activeIndex(at: PodcastTranscriptDisplay.milliseconds(position: position, sectionOffset: 0)))
        }
    }
}
