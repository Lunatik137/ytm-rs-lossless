import Foundation

struct TranscriptAlignment: Codable {
    struct Point: Codable {
        let position: Double
        let offset: Double
        var previous: Double?
        var ramp: Double?
    }

    private(set) var points: [Point] = []
    var manualMs = 0

    mutating func record(position: Double, offset: Double) {
        guard position.isFinite, position >= 0, offset.isFinite else { return }
        points.removeAll { abs($0.position - position) < 4 }
        points.append(Point(position: position, offset: offset))
        points.sort { $0.position < $1.position }
        if points.count > 512 { points.removeFirst() }
    }

    // Corrections are scheduled at the current playhead, after recognition completes.
    mutating func transition(at position: Double, to offset: Double) {
        let previous = self.offset(at: position)
        guard abs(previous - offset) >= 0.3 else { return }
        points.removeAll { $0.position == position }
        points.append(Point(position: position, offset: offset, previous: previous,
                            ramp: max(2, abs(offset - previous) * 2)))
        points.sort { $0.position < $1.position }
        if points.count > 512 { points.removeFirst() }
    }

    // A separate ad clock may leave the episode cursor unchanged. Only compensate
    // an advancing clock after two speech samples confirm the same missing interval.
    mutating func compensate(_ gap: Range<Double>, confirmedShift: Double) -> Bool {
        let length = gap.upperBound - gap.lowerBound
        let before = offset(at: gap.lowerBound)
        guard length > 3, abs(before - length - confirmedShift) < 1,
              !points.contains(where: { gap.contains($0.position) }) else { return false }
        points.append(Point(position: gap.lowerBound, offset: before - length, previous: before, ramp: length))
        points.sort { $0.position < $1.position }
        return true
    }

    func offset(at position: Double) -> Double {
        guard let point = points.last(where: { $0.position <= position }) else { return 0 }
        guard let from = point.previous, let ramp = point.ramp, ramp > 0 else { return point.offset }
        return from + (point.offset - from) * min(1, (position - point.position) / ramp)
    }

    func seekTime(for time: Double, from position: Double) -> Double {
        let target = time - Double(manualMs) / 1000
        var candidates: [Double] = []
        var best = max(0, target - offset(at: position))
        var error = abs(best + offset(at: best) - target)
        for i in -1..<points.count {
            let point = i < 0 ? Point(position: 0, offset: 0) : points[i]
            let limit = i + 1 < points.count ? points[i + 1].position : Double.infinity
            if let from = point.previous, let ramp = point.ramp, point.offset - from > -ramp {
                let elapsed = (target - point.position - from) / (1 + (point.offset - from) / ramp)
                if elapsed >= 0, elapsed < ramp, point.position + elapsed < limit {
                    candidates.append(point.position + elapsed)
                }
            }
            let t = target - point.offset
            if t >= point.position + (point.ramp ?? 0), t < limit { candidates.append(t) }
            let boundary = abs(point.position + (point.previous ?? point.offset) - target)
            if boundary < error { best = point.position; error = boundary }
        }
        return candidates.min { abs($0 - position) < abs($1 - position) } ?? best
    }

    private static func words(_ cues: [PodcastPreviewCue]) -> [(String, Double)] {
        var result: [(String, Double)] = []
        func append(_ text: String, start: Double, duration: Double) {
            let parts = text.lowercased().split { !$0.isLetter && !$0.isNumber }
            for (i, part) in parts.enumerated() {
                result.append((String(part), start + duration * Double(i) / Double(parts.count)))
            }
        }
        for cue in cues {
            if cue.timedWords.isEmpty {
                append(cue.text, start: cue.start, duration: cue.end - cue.start)
            } else {
                for word in cue.timedWords {
                    append(word.text, start: Double(word.startMs) / 1000, duration: Double(word.durMs) / 1000)
                }
            }
        }
        return result
    }

    // Seed with matching word pairs, then allow a missing, inserted or substituted word.
    static func match(_ cues: [PodcastPreviewCue], sample: [PodcastPreviewCue], start: Double) -> Double? {
        let heard = Array(words(sample).prefix(48))
        guard heard.count >= 6, Set(heard.map { $0.0 }).count >= 4 else { return nil }
        let full = words(cues)
        guard full.count >= 6 else { return nil }
        var pairs: [String: [Int]] = [:]
        for j in 1..<heard.count {
            pairs[heard[j-1].0 + " " + heard[j].0, default: []].append(j)
        }
        var votes: [Int: Int] = [:]
        for i in 1..<full.count {
            guard let indices = pairs[full[i-1].0 + " " + full[i].0] else { continue }
            for j in indices { votes[i-j, default: 0] += 1 }
        }
        var scores: [(Int, Double, Int)] = []
        let seeds = votes.filter { $0.value >= max(2, heard.count / 5) }
        guard seeds.count <= 256 else { return nil }
        for base in seeds.keys {
            for split in 0...heard.count {
                for delta in [-1, 0, 1] where delta != 0 || split == 0 {
                    var shifts: [Double] = []
                    for j in heard.indices {
                        let i = base + j + (j >= split ? delta : 0)
                        if delta == -1 && j == split { continue }
                        if full.indices.contains(i), full[i].0 == heard[j].0 {
                            shifts.append(full[i].1 - heard[j].1 - start)
                        }
                    }
                    guard shifts.count >= 6, shifts.count * 5 >= heard.count * 4 else { continue }
                    shifts.sort()
                    let median = shifts[shifts.count / 2]
                    guard median.isFinite, shifts.filter({ abs($0 - median) <= 1.5 }).count * 4 >= shifts.count * 3 else { continue }
                    scores.append((shifts.count, median, base))
                }
            }
        }
        guard let best = scores.max(by: { $0.0 < $1.0 }),
              !scores.contains(where: { $0.0 >= best.0 - 1 && (abs($0.1 - best.1) > 2 || abs($0.2 - best.2) > 2) }) else { return nil }
        return abs(best.1) < 0.3 ? 0 : best.1
    }

    // Never apply a full episode's time zero to an edited highlight.
    static func clip(_ heard: [PodcastPreviewCue], episode: [PodcastPreviewCue]) -> [PodcastPreviewCue] {
        guard !episode.isEmpty, let end = heard.last?.end, end > 0,
              let origin = match(episode, sample: heard, start: 0), origin >= 0 else { return heard }
        let local = episode.compactMap { cue -> PodcastPreviewCue? in
            guard cue.start >= origin, cue.end <= origin + end else { return nil }
            return PodcastPreviewCue(start: cue.start - origin, end: cue.end - origin, text: cue.text)
        }
        return TranscriptQuality.choose(heard, over: local, duration: end)
    }

    static let storageKey = "podcast.transcript.offsets.v1"
    private static var saved: [String: TranscriptAlignment] {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else { return [:] }
        return (try? JSONDecoder().decode([String: TranscriptAlignment].self, from: data)) ?? [:]
    }

    static func restore(_ key: String) -> TranscriptAlignment { saved[key] ?? TranscriptAlignment() }

    func save(_ key: String) {
        var cache = Self.saved
        if cache[key] == nil, cache.count >= 40, let old = cache.keys.first { cache.removeValue(forKey: old) }
        cache[key] = self
        if let data = try? JSONEncoder().encode(cache) { UserDefaults.standard.set(data, forKey: Self.storageKey) }
    }
}

struct TranscriptSyncPolicy {
    private var pending: (position: Double, shift: Double)?
    private(set) var interval = 15.0

    mutating func confirm(_ shift: Double?, at position: Double, current: Double) -> Bool {
        guard let shift, shift.isFinite else {
            pending = nil
            interval = 30
            return false
        }
        let change = abs(shift - current)
        if change > 3 {
            guard let last = pending, position - last.position >= 8, position - last.position < 60,
                  abs(last.shift - shift) < 1 else {
                pending = (position, shift)
                interval = 10
                return false
            }
        }
        pending = nil
        interval = change < 0.3 ? 240 : 30
        return change >= 0.3
    }
}

enum TranscriptQuality {
    static func coverage(_ cues: [PodcastPreviewCue], duration: Double) -> Double {
        guard duration > 0 else { return 0 }
        var end = 0.0
        var covered = 0.0
        for cue in cues {
            let limit = min(duration, cue.end, cue.start + max(5, Double(cue.text.split(whereSeparator: { $0.isWhitespace }).count) * 1.3))
            covered += max(0, limit - max(end, cue.start))
            end = max(end, limit)
        }
        return covered / duration
    }

    static func choose(_ original: [PodcastPreviewCue], over alternative: [PodcastPreviewCue],
                       duration: Double) -> [PodcastPreviewCue] {
        guard !original.isEmpty else { return alternative }
        guard !alternative.isEmpty, duration > 0 else { return original }
        return coverage(alternative, duration: duration) > coverage(original, duration: duration) + 0.15
            ? alternative : original
    }
}
