#if DEBUG
import XCTest
@testable import YtmRsLossless

final class PodcastAuditCoreTests: XCTestCase {
    private let root = AuditList(id: "root", title: "Nguồn")
    private let child = AuditList(id: "show", title: "Chương trình")
    private func ep(_ id: String, title: String? = nil) -> AuditEpisode {
        AuditEpisode(id: id, title: title ?? id, durationMs: 160_000)
    }
    private func page(_ eps: [AuditEpisode] = [], _ lists: [AuditList] = [], _ next: String? = nil,
                      issue: String? = nil) -> AuditPage {
        .init(episodes: eps, lists: lists, next: next, issue: issue)
    }
    @MainActor func testAllPagesIncludingEmptyPageNestedListsAndDedup() async {
        let run = PodcastAuditRun()
        var pages: [String] = [], inspections: [String] = []
        await run.run(roots: [root, root], page: { list, c in
            pages.append(list.id + (c ?? "0"))
            switch (list.id, c) {
            case ("root", nil): return self.page([self.ep("A")], [self.child], "next")
            case ("root", "next"): return self.page([], [], "last")
            case ("root", "last"): return self.page([self.ep("B")], [self.child])
            case ("show", nil): return self.page([self.ep("A"), self.ep("C")], [self.root])
            default: XCTFail("Unexpected page"); return self.page()
            }
        }, inspect: { ep, preview in
            inspections.append(ep.id + (preview ? "p" : "f"))
            return preview ? .notApplicable : .absent
        }, changed: {})
        XCTAssertTrue(run.isComplete); XCTAssertEqual(run.pageCount, 4)
        XCTAssertEqual(run.lists.map(\.pages), [3, 1]); XCTAssertEqual(run.rows[0].lists, [0, 1])
        XCTAssertEqual(pages, ["root0","rootnext","rootlast","show0"])
        XCTAssertEqual(inspections, ["Af","Ap","Bf","Bp","Cf","Cp"])
        XCTAssertEqual(run.checkedCount, 3)
    }
    @MainActor func testPreviewOnlyDoesNotImplyFullAndErrorsAreNotAbsence() async {
        let run = PodcastAuditRun()
        await run.run(roots: [root], page: { _,_ in self.page([self.ep("preview"),self.ep("error"),self.ep("none")]) },
                      inspect: { ep, preview in
            if preview, ep.id != "none" {
                return .timed(source: "Preview", spans: [.init(startMs: 2, endMs: 200)], durationMs: 30_000, truncated: false)
            }
            if ep.id == "error" { return .unavailable("Lỗi tải") }
            return .absent
        }, changed: {})
        XCTAssertEqual(run.rows[0].status, "Chỉ có lời nghe thử")
        XCTAssertNil(run.rows[0].full.firstMs)
        XCTAssertEqual(run.rows[0].preview.durationMs, 30_000)
        XCTAssertTrue(run.rows[1].status.contains("không xác minh"))
        XCTAssertTrue(run.rows[2].status.hasPrefix("Không có lời"))
        XCTAssertFalse(run.isComplete); XCTAssertTrue(run.lists[0].exhausted)
    }
    @MainActor func testPageFailureKeepsKnownEpisodesAndRetryStartsFresh() async {
        struct Problem: Error {}
        let run = PodcastAuditRun()
        await run.run(roots: [root,child], page: { list,c in
            if c != nil { throw Problem() }
            return self.page([self.ep(list.id)], [], list.id == "root" ? "opaque" : nil)
        }, inspect: { _,_ in .absent }, changed: {})
        XCTAssertFalse(run.isComplete)
        XCTAssertEqual(run.lists[0].problem, "Lỗi tải trang 2")
        XCTAssertEqual(run.lists.map(\.exhausted), [false,true]); XCTAssertEqual(run.rows.count,2)
        XCTAssertFalse(run.csv().contains("opaque"))
        await run.run(roots: [root], page: { _,_ in self.page([self.ep("new")]) },
                      inspect: { _,_ in .absent }, changed: {})
        XCTAssertTrue(run.isComplete); XCTAssertEqual(run.rows.map(\.episode.id), ["new"])
    }
    @MainActor func testCycleAndWarningRemainIncompleteButProgressContinues() async {
        let run = PodcastAuditRun()
        await run.run(roots: [root,child], page: { list,c in
            if list.id == "root" { return self.page([], [], "same") }
            if c == nil { return self.page([self.ep("A")], [], "next", issue: "Một tập không đọc được") }
            return self.page([self.ep("B")])
        }, inspect: { _,_ in .absent }, changed: {})
        XCTAssertFalse(run.isComplete); XCTAssertEqual(run.pageCount,4)
        XCTAssertTrue(run.lists[0].problem!.contains("lặp"))
        XCTAssertEqual(run.lists[1].problem,"Một tập không đọc được"); XCTAssertEqual(run.discoveredCount,2)
    }
    @MainActor func testCancellationDoesNotCommitPendingModeOrMarkSuccess() async {
        let run = PodcastAuditRun()
        let t = Task { @MainActor in
            await run.run(roots: [root], page: { _,_ in self.page([self.ep("A"),self.ep("B")]) },
                          inspect: { _,preview in
                if preview { withUnsafeCurrentTask { $0?.cancel() } }
                return .absent
            }, changed: {})
        }
        await t.value
        XCTAssertEqual(run.checkedCount, 0); XCTAssertFalse(run.isComplete)
        XCTAssertEqual(run.rows[0].full.kind, .absent); XCTAssertEqual(run.rows[0].preview.kind, .pending)
        XCTAssertEqual(run.rows[1].full.kind,.pending); XCTAssertTrue(run.phase.contains("Đã dừng"))
    }
    @MainActor func testSessionChangeDiscardsStalePageAndEmptyRootsAreNotSuccess() async {
        let run = PodcastAuditRun()
        var sameSession = true
        await run.run(roots:[root], page: { _,_ in sameSession = false; return self.page([self.ep("wrong")]) },
                      inspect: { _,_ in XCTFail(); return .absent }, valid: { sameSession }, changed: {})
        XCTAssertFalse(run.isComplete); XCTAssertTrue(run.rows.isEmpty); XCTAssertFalse(run.lists[0].exhausted)
        await run.run(roots:[], page: { _,_ in self.page() }, inspect: { _,_ in .absent }, changed: {})
        XCTAssertFalse(run.isComplete)
    }
    func testGapsAreNotProofOfMissingWordsAndUnknownEndsStayUnknown() {
        let o = AuditObservation(.timed(source: "RSS", spans: [.init(startMs:20,endMs:30),
            .init(startMs:5,endMs:10),.init(startMs:8,endMs:15)], durationMs:nil,truncated:false), modeDuration:40)
        XCTAssertEqual(o.gaps,[0..<5,15..<20,30..<40]); XCTAssertEqual(o.kind,.present)
        XCTAssertEqual(o.firstMs,5); XCTAssertEqual(o.lastMs,30); XCTAssertTrue(o.detail.contains("chưa đối chiếu"))
        let unknown = AuditObservation(.timed(source:"RSS",spans:[.init(startMs:2,endMs:nil)],
                                              durationMs:10_000,truncated:false),modeDuration:nil)
        XCTAssertTrue(unknown.gaps.isEmpty); XCTAssertTrue(unknown.detail.contains("không có mốc kết thúc"))
        let sampled = AuditObservation(.timed(source:"Mẫu",spans:[.init(startMs:2,endMs:4)],
                                              durationMs:10_000,truncated:true),modeDuration:nil)
        XCTAssertEqual(sampled.kind,.suspect)
    }
    @MainActor func testFallbackEvidenceKeepsFailedProviderInCSV() async {
        let run = PodcastAuditRun()
        await run.run(roots:[root], page: { _,_ in self.page([self.ep("A")]) }, inspect: { _,preview in
            preview ? .notApplicable : .withIssue(.untimed(source: "RSS"), "Spotify: lỗi tải")
        }, changed: {})
        XCTAssertFalse(run.isComplete); XCTAssertEqual(run.rows[0].full.kind,.present)
        XCTAssertTrue(run.csv().contains("Spotify: lỗi tải"))
    }
    @MainActor func testCSVMetadataOnlyCanonicalURLQuotesUntrustedTitleAndPartialLists() async {
        struct Failure: Error, LocalizedError {
            var errorDescription: String? { "token=secret_cookie; raw transcript" }
        }
        let run = PodcastAuditRun()
        await run.run(roots: [root], page: { _,c in
            if c != nil { throw Failure() }
            return self.page([self.ep("Abc123",title:" =cmd,\"x\""),self.ep("unsafe?token=secret_cookie")],
                             [], "secret_cursor")
        }, inspect: { _,_ in .untimed(source: "RSS") }, changed: {})
        let csv = run.csv()
        XCTAssertTrue(csv.contains("https://open.spotify.com/episode/Abc123"))
        XCTAssertTrue(csv.contains("\"' =cmd,\"\"x\"\"\"")); XCTAssertTrue(csv.contains("Chưa tải hết"))
        for forbidden in ["secret_cursor","secret_cookie","raw transcript"] { XCTAssertFalse(csv.contains(forbidden)) }
    }
}
#endif
