#if DEBUG
import Foundation

struct AuditList: Hashable {
    let id: String
    let title: String
}
struct AuditEpisode {
    let id: String
    let title: String
    let durationMs: Int?
}
struct AuditPage {
    let episodes: [AuditEpisode]
    let lists: [AuditList]
    let next: String?
    /// Controlled, credential-free explanation, never a raw transport message.
    let issue: String?
}
struct AuditSpan {
    let startMs: Int
    let endMs: Int?
}
enum AuditEvidence {
    case timed(source: String, spans: [AuditSpan], durationMs: Int?, truncated: Bool)
    case untimed(source: String)
    case absent, notApplicable
    case unavailable(String)
    indirect case withIssue(AuditEvidence, String)
}

struct AuditListState {
    let list: AuditList
    var pages = 0
    var exhausted = false
    var problem: String?
}

struct AuditObservation {
    enum Kind { case pending, present, suspect, absent, unavailable, notApplicable }
    var kind: Kind = .pending
    var source = ""
    var firstMs: Int?
    var lastMs: Int?
    var durationMs: Int?
    var gaps: [Range<Int>] = []
    var detail = ""
    var hadSourceError = false

    var label: String {
        switch kind {
        case .pending: return "Chưa kiểm"
        case .present: return "Có lời"
        case .suspect: return "Nghi thiếu đoạn"
        case .absent: return "Không có lời ở nguồn đã kiểm"
        case .unavailable: return "Không xác minh được"
        case .notApplicable: return "Không có bản nghe thử"
        }
    }
    var resolved: Bool { !hadSourceError && kind != .unavailable && kind != .pending }

    init() {}
    init(_ evidence: AuditEvidence, modeDuration: Int?) {
        durationMs = modeDuration.flatMap { $0 > 0 ? $0 : nil }
        switch evidence {
        case let .withIssue(result, issue):
            self = Self(result, modeDuration: modeDuration)
            hadSourceError = true
            detail = [detail, issue].filter { !$0.isEmpty }.joined(separator: "; ")
        case .absent: kind = .absent
        case .notApplicable: kind = .notApplicable
        case .unavailable(let message):
            kind = .unavailable; detail = message
        case .untimed(let provider):
            kind = .present; source = provider; detail = "Nguồn có văn bản, không có mốc thời gian"
        case let .timed(provider, spans, claimedDuration, truncated):
            source = provider
            if let d = claimedDuration, d > 0 { durationMs = d }
            guard !spans.isEmpty, spans.allSatisfy({ s in
                s.startMs >= 0 && (s.endMs.map { $0 >= s.startMs } ?? true)
            }) else { kind = .unavailable; detail = "Mốc lời rỗng hoặc không hợp lệ"; return }
            let ordered = spans.sorted { $0.startMs < $1.startMs }
            firstMs = ordered.first?.startMs
            lastMs = ordered.map { $0.endMs ?? $0.startMs }.max()
            kind = truncated ? .suspect : .present
            // No end timestamp is not evidence of a gap. Preserve measured bounds
            // but don't infer silence or coverage from start-only cues.
            guard ordered.allSatisfy({ $0.endMs != nil }) else {
                detail = "Có câu không có mốc kết thúc; chưa tính khoảng trống"
                return
            }
            var end = 0
            for span in ordered {
                if span.startMs > end { gaps.append(end..<span.startMs) }
                end = max(end, span.endMs ?? span.startMs)
            }
            if let d = durationMs, end < d { gaps.append(end..<d) }
            if truncated { detail = "Nguồn có dấu hiệu bản lời bị cắt; chưa đối chiếu audio" }
            else if !gaps.isEmpty { detail = "Khoảng không có mốc lời; chưa đối chiếu audio" }
        }
    }
}

struct AuditRow {
    var episode: AuditEpisode
    var lists: [Int]
    var full = AuditObservation()
    var preview = AuditObservation()

    var status: String {
        if full.kind == .pending || preview.kind == .pending { return "Chưa kiểm xong" }
        if full.kind == .suspect { return "Nghi thiếu đoạn ở bản đầy đủ" }
        if full.kind == .present { return "Có lời cho bản đầy đủ" }
        if full.kind == .absent {
            switch preview.kind {
            case .present, .suspect: return "Chỉ có lời nghe thử"
            case .absent, .notApplicable: return "Không có lời ở các nguồn đã kiểm"
            default: break
            }
        }
        if preview.kind == .present || preview.kind == .suspect {
            return "Có lời nghe thử; bản đầy đủ không xác minh được"
        }
        return "Không xác minh được"
    }
}

/// The screen serializes invocations and creates a fresh instance for each retry.
/// One page and one lane of one episode in flight; no background account or store.
@MainActor final class PodcastAuditRun {
    private(set) var lists: [AuditListState] = []
    private(set) var rows: [AuditRow] = []
    private(set) var phase = "Chưa bắt đầu"
    private(set) var pageCount = 0
    private(set) var checkedCount = 0
    private(set) var isComplete = false
    var discoveredCount: Int { rows.count }

    func run(roots: [AuditList],
             page: (AuditList, String?) async throws -> AuditPage,
             inspect: (AuditEpisode, Bool) async -> AuditEvidence,
             valid: () -> Bool = { true }, changed: () -> Void) async {
        lists = []; rows = []; pageCount = 0; checkedCount = 0; isComplete = false
        var listIDs = Set<String>()
        var rowIndex: [String: Int] = [:]
        func add(_ new: [AuditList]) {
            for item in new where listIDs.insert(item.id).inserted {
                lists.append(.init(list: item))
            }
        }
        func interrupted() -> Bool {
            if Task.isCancelled { phase = "Đã dừng; chưa hoàn tất" }
            else if !valid() { phase = "Phiên ứng dụng đã đổi; chưa hoàn tất" }
            else { return false }
            changed()
            return true
        }
        add(roots)
        phase = "Đang tải các danh sách"; changed()
        var i = 0
        while i < lists.count {
            var cursor: String?
            var seenCursors = Set<String>()
            let list = lists[i].list
            repeat {
                if interrupted() { return }
                phase = "Đang tải: " + list.title; changed()
                let p: AuditPage
                do { p = try await page(list, cursor) }
                catch {
                    if interrupted() { return }
                    lists[i].problem = "Lỗi tải trang " + String(lists[i].pages + 1)
                    changed(); break
                }
                if interrupted() { return }
                lists[i].pages += 1; pageCount += 1
                if let issue = p.issue, lists[i].problem == nil { lists[i].problem = issue }
                add(p.lists)
                for ep in p.episodes {
                    guard !ep.id.isEmpty else {
                        lists[i].problem = "Có tập không có ID"; continue
                    }
                    if let index = rowIndex[ep.id] {
                        if rows[index].lists.last != i { rows[index].lists.append(i) }
                        if (rows[index].episode.durationMs ?? 0) <= 0, (ep.durationMs ?? 0) > 0 {
                            rows[index].episode = ep
                        }
                    } else {
                        rowIndex[ep.id] = rows.count
                        rows.append(.init(episode: ep, lists: [i]))
                    }
                }
                cursor = p.next
                if let token = cursor {
                    if token.isEmpty || !seenCursors.insert(token).inserted {
                        lists[i].problem = "Phân trang bị lặp hoặc không có con trỏ hợp lệ"
                        cursor = nil
                    }
                } else { lists[i].exhausted = lists[i].problem == nil }
                changed()
            } while cursor != nil
            i += 1
        }
        for index in rows.indices {
            let ep = rows[index].episode
            for preview in [false, true] {
                if interrupted() { return }
                phase = "Đang kiểm " + (preview ? "bản nghe thử: " : "bản đầy đủ: ") + ep.title
                changed()
                let evidence = await inspect(ep, preview)
                if interrupted() { return }
                let observation = AuditObservation(evidence, modeDuration: preview ? nil : ep.durationMs)
                if preview { rows[index].preview = observation; checkedCount += 1 }
                else { rows[index].full = observation }
                changed()
            }
        }
        if interrupted() { return }
        let allLists = !lists.isEmpty && lists.allSatisfy { $0.exhausted && $0.problem == nil }
        isComplete = allLists && rows.allSatisfy { $0.full.resolved && $0.preview.resolved }
        if isComplete { phase = "Hoàn tất kiểm tra các nguồn lời" }
        else if !allLists { phase = "Chưa hoàn tất: có danh sách chưa kiểm hết" }
        else { phase = "Đã duyệt hết danh sách; còn nguồn lời chưa xác minh được" }
        changed()
    }

    /// Whitelisted schema: no cue text, input URL, continuation, response body,
    /// authentication state or Error.localizedDescription ever enters the CSV.
    func csv() -> String {
        let headers = ["record","list_numbers","episode_id","episode_link","title","episode_duration_ms",
                       "status","mode","source","mode_status","mode_duration_ms","first_ms","last_ms",
                       "intervals_without_cues_ms_not_audio_verified","error_or_note","pages_read","list_exhausted"]
        var output = [headers]
        func record(_ fields: [Int: String]) {
            var a = [String](repeating: "", count: headers.count)
            for (i, value) in fields { a[i] = value }; output.append(a)
        }
        func ms(_ n: Int?) -> String { n.map(String.init) ?? "" }
        record([0: "run", 6: phase, 15: String(pageCount)])
        for (i, s) in lists.enumerated() {
            record([0: "list", 1: String(i + 1), 4: s.list.title,
                    6: s.exhausted ? "Đã tải hết" : "Chưa tải hết",
                    14: s.problem ?? "", 15: String(s.pages), 16: s.exhausted ? "true" : "false"])
        }
        for r in rows {
            // Only Spotify's public base62 identifiers become links. Never export
            // signed playback, caption, preview or pagination URLs.
            let id = r.episode.id
            let publicID = !id.isEmpty && id.utf8.count <= 64 && id.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
            }
            for (mode, o) in [("full", r.full), ("preview", r.preview)] {
                record([0:"episode", 1:r.lists.map { String($0 + 1) }.joined(separator:";"),
                        2:publicID ? id : "", 3:publicID ? "https://open.spotify.com/episode/" + id : "",
                        4:r.episode.title, 5:ms(r.episode.durationMs), 6:r.status, 7:mode, 8:o.source,
                        9:o.label, 10:ms(o.durationMs), 11:ms(o.firstMs), 12:ms(o.lastMs),
                        13:o.gaps.map { "\($0.lowerBound)-\($0.upperBound)" }.joined(separator:";"),
                        14:o.detail])
            }
        }
        // Titles are external display metadata. Fail closed even if a malformed
        // provider puts a header, token assignment or signed media URL there.
        let sensitive = try? NSRegularExpression(pattern:
            #"(?i)(?:https?://[^\s]*[?#]|(?:^|[?&;\s])(?:authorization|cookie|set-cookie|access_token|refresh_token|token|sp_dc|signature|x-amz-signature)\s*[:=]|\bbearer\s+[A-Za-z0-9._~+/-]+)"#)
        func escape(_ input: String) -> String {
            let range = NSRange(input.startIndex..., in: input)
            let s = sensitive?.firstMatch(in: input, range: range) == nil ? input : "[đã ẩn]"
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            let formula = trimmed.first.map { "=+-@".contains($0) } ?? false
            let value = (formula || s.first == "\t" || s.first == "\r" || s.first == "\n" ? "'" : "") + s
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return output.map { $0.map(escape).joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
    }
}
#endif
