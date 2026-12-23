#if DEBUG
import XCTest
@testable import YtmRsLossless

final class PodcastAuditTranscriptTests: XCTestCase {
    func testSpotifyInferredEndIsNotReportedAsActualEnd() {
        let json = Data(#"{"segments":[{"startMs":250,"text":"Hello"}]}"#.utf8)
        let normal = SpotifyEngine.parsePodcastTranscript(data: json, durationMs: 180_000)
        XCTAssertEqual(normal.first?.end, 180)
        XCTAssertNil(normal.first?.endIsEstimated)
        let audit = SpotifyEngine.parsePodcastTranscript(data: json, durationMs: 180_000, markEstimatedTiming: true)
        XCTAssertEqual(audit.first?.endIsEstimated, true)
        let result = PodcastAuditTranscriptEvidence.make(cues: audit, hasText: false, source: "Spotify",
                                                        durationMs: 180_000, issue: nil)
        guard case let .timed(_, spans, _, truncated) = result else { return XCTFail("Expected measured start") }
        XCTAssertEqual(spans.first?.startMs, 250)
        XCTAssertNil(spans.first?.endMs)
        XCTAssertFalse(truncated)
    }

    func testKnownSourceGapDoesNotImplyMissingAudio() {
        let json = Data(#"{"segments":[{"startMs":250,"endMs":600,"text":"Hello"},{"startMs":5000,"endMs":7000,"text":"World"}]}"#.utf8)
        let cues = SpotifyEngine.parsePodcastTranscript(data: json, durationMs: 10_000, markEstimatedTiming: true)
        let result = PodcastAuditTranscriptEvidence.make(cues: cues, hasText: false, source: "Spotify",
                                                        durationMs: 10_000, issue: nil)
        let observation = AuditObservation(result, modeDuration: 10_000)
        XCTAssertEqual(observation.kind, .present)
        XCTAssertTrue(observation.gaps.contains(600..<5_000))
    }

    func testCheckFailureIsNotReportedAsAbsence() {
        let failure = PodcastAuditTranscriptEvidence.make(cues: [], hasText: false, source: nil,
                                                         durationMs: 100_000, issue: "Lỗi tải")
        guard case .unavailable("Lỗi tải") = failure else { return XCTFail("Expected a controlled failure") }
        let absent = PodcastAuditTranscriptEvidence.make(cues: [], hasText: false, source: nil,
                                                        durationMs: 100_000, issue: nil)
        guard case .absent = absent else { return XCTFail("Clean negative must remain distinct from failure") }
    }

    func testFallbackRetainsErrorWithoutDroppingEvidence() {
        let cue = PodcastPreviewCue(start: 2, end: 5, text: "Private transcript")
        let result = PodcastAuditTranscriptEvidence.make(cues: [cue], hasText: false, source: "Nhà xuất bản",
                                                        durationMs: 7_000, issue: "Spotify: lỗi tải")
        let observation = AuditObservation(result, modeDuration: 7_000)
        XCTAssertEqual(observation.kind, .present)
        XCTAssertEqual(observation.source, "Nhà xuất bản")
        XCTAssertTrue(observation.detail.contains("Spotify: lỗi tải"))
        XCTAssertFalse(observation.resolved)
    }

    func testSampledSpeechIsPartialEvidenceNotSilenceInference() {
        let sample = PodcastPreviewCue(start: 20, end: 23, text: "Private transcript")
        let result = PodcastAuditTranscriptEvidence.make(cues: [sample], hasText: false, source: "Mẫu",
                                                        durationMs: 180_000, issue: nil, truncated: true)
        guard case let .timed(source, spans, duration, truncated) = result else { return XCTFail("Expected sampled audio timings") }
        XCTAssertEqual(source, "Mẫu")
        XCTAssertEqual(spans.first?.startMs, 20_000)
        XCTAssertEqual(spans.first?.endMs, 23_000)
        XCTAssertEqual(duration, 180_000)
        XCTAssertTrue(truncated)
    }
}
#endif
