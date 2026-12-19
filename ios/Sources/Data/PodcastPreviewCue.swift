import Foundation

struct PodcastPreviewCue: Equatable {
    let start: TimeInterval
    let end: TimeInterval
    let text: String

    static func phrases(from words: [Self]) -> [Self] {
        var phrases: [Self] = []
        var line: [Self] = []
        for word in words where word.end > word.start && !word.text.isEmpty {
            if let first = line.first, let last = line.last,
               line.count >= 8 || word.start - last.end >= 0.7 || word.end - first.start >= 3.5 {
                phrases.append(Self(start: first.start, end: last.end, text: line.map(\.text).joined(separator: " ")))
                line.removeAll(keepingCapacity: true)
            }
            line.append(word)
        }
        if let first = line.first, let last = line.last {
            phrases.append(Self(start: first.start, end: last.end, text: line.map(\.text).joined(separator: " ")))
        }
        return phrases
    }

    static func text(at time: TimeInterval, in cues: [Self]) -> String {
        cues.last { $0.start <= time && time < $0.end }?.text ?? ""
    }
}
