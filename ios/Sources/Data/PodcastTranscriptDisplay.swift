import Foundation

/// UI projection of already-provided episode or preview cues, reflowed along natural sentence
/// and clause boundaries so lines never cut mid-phrase (e.g. "mình. Mong" / "rằng...").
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

    static func reflowCues(_ cues: [PodcastPreviewCue]) -> [PodcastPreviewCue] {
        let sorted = cues.enumerated().compactMap { index, cue -> (Int, PodcastPreviewCue)? in
            let text = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, cue.start.isFinite, cue.end.isFinite, cue.start >= 0, cue.end > cue.start,
                  cue.end * 1000 < Double(Int64.max / 2) else { return nil }
            return (index, cue)
        }.sorted { lhs, rhs in
            lhs.1.start == rhs.1.start ? lhs.0 < rhs.0 : lhs.1.start < rhs.1.start
        }.map(\.1)

        return reflow(sorted).map { line in
            PodcastPreviewCue(
                start: Double(line.startMs) / 1000.0,
                end: Double(line.endMs) / 1000.0,
                text: line.text,
                timedWords: line.words
            )
        }
    }

    static func decodeHtmlEntities(_ raw: String) -> String {
        guard raw.contains("&") else { return raw }
        return raw
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&#X27;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#34;", with: "\"")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func extractTokens(from cues: [PodcastPreviewCue]) -> [YtmEngine.CaptionToken] {
        var tokens: [YtmEngine.CaptionToken] = []
        for cue in cues {
            let startMs = Int64((cue.start * 1000).rounded())
            let endMs = max(startMs + 1, Int64((cue.end * 1000).rounded()))
            let validWords = cue.timedWords.allSatisfy { word in
                !word.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                    word.startMs >= startMs && word.startMs < endMs && word.durMs > 0 &&
                    word.durMs <= endMs - word.startMs
            }
            if validWords && !cue.timedWords.isEmpty {
                for word in cue.timedWords {
                    let cleanWord = decodeHtmlEntities(word.text)
                    let parts = cleanWord.split(whereSeparator: \.isWhitespace).map(String.init)
                    guard !parts.isEmpty else { continue }
                    if parts.count == 1 {
                        tokens.append(YtmEngine.CaptionToken(
                            text: parts[0],
                            startMs: word.startMs,
                            endMs: max(word.startMs + 1, word.startMs + word.durMs)
                        ))
                    } else {
                        let span = max(Int64(1), word.durMs)
                        for (i, part) in parts.enumerated() {
                            let ws = word.startMs + (span * Int64(i)) / Int64(parts.count)
                            let we = max(ws + 1, word.startMs + (span * Int64(i + 1)) / Int64(parts.count))
                            tokens.append(YtmEngine.CaptionToken(text: part, startMs: ws, endMs: we))
                        }
                    }
                }
            } else {
                let parts = decodeHtmlEntities(cue.text).split(whereSeparator: \.isWhitespace).map(String.init)
                guard !parts.isEmpty else { continue }
                let totalWeight = parts.reduce(0) { $0 + max(1, $1.count) }
                let span = max(Int64(1), endMs - startMs)
                var cursor = startMs
                for (idx, part) in parts.enumerated() {
                    let isLast = idx == parts.count - 1
                    let share = max(Int64(1), (span * Int64(max(1, part.count))) / Int64(totalWeight))
                    let next = isLast ? endMs : min(endMs - 1, cursor + share)
                    tokens.append(YtmEngine.CaptionToken(text: part, startMs: cursor, endMs: max(cursor + 1, next)))
                    cursor = min(endMs - 1, next)
                }
            }
        }
        return tokens
    }

    static func reflow(_ cues: [PodcastPreviewCue]) -> [LyricLine] {
        let tokens = extractTokens(from: cues)
        guard !tokens.isEmpty else { return [] }
        guard tokens.count >= 2 else {
            let tok = tokens[0]
            let endMs = max(tok.startMs + 1, tok.endMs)
            return [LyricLine(
                startMs: tok.startMs,
                endMs: endMs,
                text: tok.text,
                words: [LyricWord(startMs: tok.startMs, durMs: max(1, endMs - tok.startMs), text: tok.text)]
            )]
        }

        func isSentenceEnd(_ word: String) -> Bool {
            guard let last = word.last, ".!?…".contains(last) else { return false }
            let lower = word.lowercased()
            let abbrevs: Set<String> = ["mr.", "mrs.", "ms.", "dr.", "st.", "jr.", "sr.", "vs.", "no."]
            return !abbrevs.contains(lower)
        }

        // Pass 1: Group into natural sentences (break on . ! ? … or real >= 1.5s vocal pause).
        var sentences: [[YtmEngine.CaptionToken]] = []
        var current: [YtmEngine.CaptionToken] = []
        for tok in tokens {
            if let prev = current.last, tok.startMs - prev.endMs >= 1_500 {
                sentences.append(current)
                current.removeAll(keepingCapacity: true)
            }
            current.append(tok)
            if isSentenceEnd(tok.text) {
                sentences.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            sentences.append(current)
        }

        // Merge tiny 1–2 word tails back into the previous unfinished sentence.
        var merged: [[YtmEngine.CaptionToken]] = []
        for sent in sentences {
            if var prev = merged.last,
               sent.count <= 2,
               let prevLast = prev.last,
               let sentFirst = sent.first,
               !isSentenceEnd(prevLast.text),
               sentFirst.startMs - prevLast.endMs < 2_500 {
                prev.append(contentsOf: sent)
                merged[merged.count - 1] = prev
            } else {
                merged.append(sent)
            }
        }

        // Pass 2: Balance long sentences into clean ~9–13 word readable podcast lines.
        let clauseStarters: Set<String> = [
            "nhưng", "mà", "nên", "vì", "khi", "nếu", "để", "rồi", "hay", "hoặc", "còn", "thì", "và",
            "cảm", "mong", "rất", "hôm",
            "but", "and", "when", "while", "because", "so", "if", "though", "however"
        ]
        let danglingEnders: Set<String> = [
            "của", "và", "với", "cho", "từ", "đến", "ở", "tại", "trong", "trên", "dưới", "về",
            "là", "đã", "đang", "sẽ", "không", "chưa", "cũng", "rất", "hơn", "cả", "những", "các",
            "một", "mọi", "mong", "cảm", "để", "nên", "vì",
            "the", "a", "an", "to", "of", "in", "on", "for", "with", "at", "by"
        ]

        func charLength(_ slice: ArraySlice<YtmEngine.CaptionToken>) -> Int {
            slice.reduce(0) { $0 + $1.text.count } + max(0, slice.count - 1)
        }

        func balanceSentence(_ sent: [YtmEngine.CaptionToken]) -> [[YtmEngine.CaptionToken]] {
            let totalChars = charLength(sent[...])
            if sent.count <= 13 && totalChars <= 68 {
                return [sent]
            }
            let byChars = Int(ceil(Double(totalChars) / 52.0))
            let byWords = Int(ceil(Double(sent.count) / 12.0))
            var chunksLeft = max(2, max(byChars, byWords))
            var remaining = sent[...]
            var result: [[YtmEngine.CaptionToken]] = []

            while chunksLeft > 1 && remaining.count >= 8 {
                let remChars = charLength(remaining)
                let idealChars = Double(remChars) / Double(chunksLeft)
                let minWords = min(4, remaining.count / 2)
                let maxWords = max(minWords, remaining.count - max(4, (chunksLeft - 1) * 4))

                var bestCut = minWords
                var bestScore = -Double.greatestFiniteMagnitude
                var prefixChars = 0

                for offset in 0..<maxWords {
                    let tok = remaining[remaining.index(remaining.startIndex, offsetBy: offset)]
                    prefixChars += tok.text.count + (offset > 0 ? 1 : 0)
                    let cut = offset + 1
                    guard cut >= minWords else { continue }

                    var score = -abs(Double(prefixChars) - idealChars)
                    if let lastCh = tok.text.last, ",;:".contains(lastCh) {
                        score += 20
                    }
                    let nextTok = remaining[remaining.index(remaining.startIndex, offsetBy: cut)]
                    let gap = nextTok.startMs - tok.endMs
                    if gap >= 350 {
                        score += min(18, Double(gap) / 40.0)
                    }
                    let nextLower = nextTok.text.lowercased().trimmingCharacters(in: .punctuationCharacters)
                    if clauseStarters.contains(nextLower) {
                        score += 8
                    }
                    let curLower = tok.text.lowercased().trimmingCharacters(in: .punctuationCharacters)
                    if danglingEnders.contains(curLower) {
                        score -= 16
                    }
                    if score > bestScore {
                        bestScore = score
                        bestCut = cut
                    }
                }

                let splitIdx = remaining.index(remaining.startIndex, offsetBy: bestCut)
                result.append(Array(remaining[..<splitIdx]))
                remaining = remaining[splitIdx...]
                chunksLeft -= 1
            }
            if !remaining.isEmpty {
                result.append(Array(remaining))
            }
            return result
        }

        // Pass 3: Capitalize line start & emit non-overlapping word timestamps.
        var output: [LyricLine] = []
        for sent in merged {
            for chunk in balanceSentence(sent) {
                guard let first = chunk.first, let last = chunk.last else { continue }
                let startMs = first.startMs
                let endMs = max(startMs + 1, last.endMs)
                var texts: [String] = []
                texts.reserveCapacity(chunk.count)
                var words: [LyricWord] = []
                words.reserveCapacity(chunk.count)
                for (idx, tok) in chunk.enumerated() {
                    var display = tok.text
                    if idx == 0, let firstIdx = display.firstIndex(where: { $0.isLetter }) {
                        display.replaceSubrange(firstIdx...firstIdx, with: String(display[firstIdx]).uppercased())
                    }
                    texts.append(display)
                    let wStart = min(max(startMs, tok.startMs), endMs - 1)
                    let nextStart = idx + 1 < chunk.count ? max(wStart + 1, chunk[idx + 1].startMs) : endMs
                    let wEnd = min(endMs, nextStart)
                    words.append(LyricWord(startMs: wStart, durMs: max(1, wEnd - wStart), text: display))
                }
                output.append(LyricLine(startMs: startMs, endMs: endMs, text: texts.joined(separator: " "), words: words))
            }
        }
        return output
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
