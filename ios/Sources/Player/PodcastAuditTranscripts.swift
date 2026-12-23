#if DEBUG
enum PodcastAuditTranscriptEvidence {
    static func make(cues: [PodcastPreviewCue], hasText: Bool, source: String?,
                     durationMs: Int?, issue: String?, truncated: Bool = false) -> AuditEvidence {
        func annotate(_ evidence: AuditEvidence) -> AuditEvidence {
            issue.map { .withIssue(evidence, $0) } ?? evidence
        }
        if let source {
            let hasUnknownStart = cues.contains { $0.startIsEstimated == true }
            let spans: [AuditSpan] = cues.compactMap { cue in
                guard cue.startIsEstimated != true, let start = milliseconds(cue.start),
                      durationMs.map({ start < $0 }) ?? true else { return nil }
                let end = hasUnknownStart || cue.endIsEstimated == true ? nil : milliseconds(cue.end)
                return AuditSpan(startMs: start, endMs: end.flatMap {
                    let bounded = min($0, durationMs ?? $0)
                    return bounded > start ? bounded : nil
                })
            }
            if !spans.isEmpty {
                return annotate(.timed(source: source, spans: spans, durationMs: durationMs, truncated: truncated))
            }
            if hasText || !cues.isEmpty { return annotate(.untimed(source: source)) }
        }
        if let issue { return .unavailable(issue) }
        return cues.isEmpty && !hasText ? .absent : .unavailable("Không xác minh được nguồn lời")
    }

    private static func milliseconds(_ seconds: Double) -> Int? {
        let value = (seconds * 1_000).rounded()
        guard value.isFinite, value >= 0, value < Double(Int.max) else { return nil }
        return Int(value)
    }
}
#endif
