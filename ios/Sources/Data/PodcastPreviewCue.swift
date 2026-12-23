import Foundation

struct PodcastPreviewCue: Equatable, Codable {
    let start: TimeInterval
    let end: TimeInterval
    let text: String
    var timedWords: [LyricWord] = []
    var startIsEstimated: Bool? = nil
    var endIsEstimated: Bool? = nil

    var lyricLine: LyricLine? {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, start.isFinite, end.isFinite, start >= 0, end > start,
              end * 1_000 < Double(Int64.max) else { return nil }
        let startMs = Int64((start * 1_000).rounded())
        let endMs = max(startMs + 1, Int64((end * 1_000).rounded()))
        let timing = timedWords.isEmpty ? LyricWord.estimated(text: words, startMs: startMs, endMs: endMs) : timedWords
        return LyricLine(startMs: startMs, endMs: endMs, text: words, words: timing)
    }

    static func phrases(from words: [Self]) -> [Self] {
        var phrases: [Self] = []
        var line: [Self] = []
        for word in words where word.end > word.start && !word.text.isEmpty {
            if let first = line.first, let last = line.last,
               line.count >= 8 || word.start - last.end >= 0.7 || word.end - first.start >= 3.5 {
                phrases.append(Self(start: first.start, end: last.end, text: line.map(\.text).joined(separator: " "),
                                    timedWords: line.compactMap(\.lyricLine).flatMap(\.words)))
                line.removeAll(keepingCapacity: true)
            }
            line.append(word)
        }
        if let first = line.first, let last = line.last {
            phrases.append(Self(start: first.start, end: last.end, text: line.map(\.text).joined(separator: " "),
                                    timedWords: line.compactMap(\.lyricLine).flatMap(\.words)))
        }
        return phrases
    }

    func spokenCount(at time: Double, wordCount: Int) -> Int {
        guard wordCount > 0, time.isFinite, time >= start, end > start else { return 0 }
        if timedWords.count == wordCount {
            return timedWords.prefix { Double($0.startMs) <= time * 1000 }.count
        }
        let progress = min(1, (time - start) / (end - start))
        return min(wordCount, 1 + Int(progress * Double(wordCount)))
    }

    static func preview(at time: TimeInterval, in cues: [Self]) -> Self? {
        if let first = cues.first, time >= 0, time < first.start, first.start <= 0.5 {
            return first
        }
        return active(at: time, in: cues)
    }

    static func active(at time: TimeInterval, in cues: [Self]) -> Self? {
        cues.last { $0.start <= time && time < $0.end }
    }

    static func text(at time: TimeInterval, in cues: [Self]) -> String {
        active(at: time, in: cues)?.text ?? ""
    }
}
