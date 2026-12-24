import Foundation

/// UI projection of already-provided episode or preview cues. No fetching or inferred timing.
struct PodcastTranscriptDisplay {
    let lines: [LyricLine]
    private let prefixEnd: [Int64]

    init(_ cues: [PodcastPreviewCue] = []) {
        lines = cues.enumerated().compactMap { index, cue -> (Int, LyricLine)? in
            let text = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, cue.start.isFinite, cue.end.isFinite, cue.start >= 0, cue.end > cue.start,
                  cue.end * 1000 < Double(Int64.max / 2) else { return nil }
            let start = Int64((cue.start * 1000).rounded())
            let end = max(start + 1, Int64((cue.end * 1000).rounded()))
            // Do not synthesize per-word timestamps for line-only or malformed cues.
            let words = cue.timedWords.allSatisfy { word in
                !word.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                    word.startMs >= start && word.startMs < end && word.durMs > 0 &&
                    word.durMs <= end - word.startMs
            } ? cue.timedWords : []
            return (index, LyricLine(startMs: start, endMs: end, text: text, words: words))
        }.sorted { lhs, rhs in
            lhs.1.startMs == rhs.1.startMs ? lhs.0 < rhs.0 : lhs.1.startMs < rhs.1.startMs
        }.map { $0.1 }
        var end: Int64 = 0
        prefixEnd = lines.map { end = max(end, $0.endMs); return end }
    }

    static func milliseconds(position: Double, sectionOffset: Double) -> Int64 {
        let ms = (position + sectionOffset) * 1000
        // Leave room for the per-episode adjustment, even with malformed input.
        guard ms.isFinite, abs(ms) <= Double(Int64.max / 2) else { return -Int64.max / 2 }
        return Int64(ms.rounded(.down))
    }

    func activeIndex(at ms: Int64) -> Int? {
        var low = 0, high = lines.count
        while low < high {
            let mid = low + (high - low) / 2
            if lines[mid].startMs <= ms { low = mid + 1 } else { high = mid }
        }
        // Latest active cue wins for overlaps. A gap never holds the previous line.
        var i = low
        while i > 0 {
            i -= 1
            if prefixEnd[i] <= ms { break }
            if ms < lines[i].endMs { return i }
        }
        return nil
    }

    enum Mode { case timed, paragraphs, liveCaption, unavailable }
    func mode(hasParagraphs: Bool, hasCaption: Bool, preferPlain: Bool = false) -> Mode {
        if !lines.isEmpty && !(preferPlain && hasParagraphs) { return .timed }
        if hasParagraphs { return .paragraphs }
        return hasCaption ? .liveCaption : .unavailable
    }
}
