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
            let decoded = PodcastTranscriptDisplay.decodeHtmlEntities(text)
            let parts = decoded.lowercased().split { !$0.isLetter && !$0.isNumber }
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

    // Seed with matching word pairs, then align with bounded insertions, deletions, or substitutions.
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
        let seeds = votes.filter { $0.value >= max(2, heard.count / 6) }
        guard !seeds.isEmpty, seeds.count <= 256 else { return nil }
        let band = 3
        let width = band * 2 + 1
        let minMatches = max(6, (heard.count * 7 + 9) / 10)
        var scores: [(Int, Double, Int)] = []
        for base in seeds.keys {
            let n = heard.count
            var dp = Array(repeating: Array(repeating: 0, count: width), count: n)
            var choice = Array(repeating: Array(repeating: Int8(0), count: width), count: n)
            for j in 0..<n {
                for k in 0..<width {
                    let i = base + j + (k - band)
                    let matched = full.indices.contains(i) && full[i].0 == heard[j].0
                    var bestVal = (j > 0 ? dp[j - 1][k] : 0) + (matched ? 1 : 0)
                    var bestOp: Int8 = matched ? 1 : 0
                    if j > 0, k + 1 < width, dp[j - 1][k + 1] > bestVal {
                        bestVal = dp[j - 1][k + 1]
                        bestOp = 2
                    }
                    if k > 0, dp[j][k - 1] > bestVal {
                        bestVal = dp[j][k - 1]
                        bestOp = 3
                    }
                    dp[j][k] = bestVal
                    choice[j][k] = bestOp
                }
            }
            let bestCount = dp[n - 1][width - 1]
            guard bestCount >= minMatches else { continue }
            var shifts: [Double] = []
            shifts.reserveCapacity(bestCount)
            var j = n - 1, k = width - 1
            while j >= 0 && k >= 0 {
                let op = choice[j][k]
                if op == 1 {
                    let i = base + j + (k - band)
                    shifts.append(full[i].1 - heard[j].1 - start)
                    j -= 1
                } else if op == 2 {
                    j -= 1
                    k += 1
                } else if op == 3 {
                    k -= 1
                } else {
                    j -= 1
                }
            }
            guard shifts.count >= minMatches else { continue }
            shifts.sort()
            let median = shifts[shifts.count / 2]
            guard median.isFinite,
                  shifts.filter({ abs($0 - median) <= 1.8 }).count * 4 >= shifts.count * 3 else { continue }
            scores.append((shifts.count, median, base))
        }
        guard let best = scores.max(by: { $0.0 < $1.0 }),
              !scores.contains(where: { $0.0 >= best.0 - 1 && (abs($0.1 - best.1) > 2 || abs($0.2 - best.2) > 4) }) else { return nil }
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
    static func needsRecovery(_ lines: [PodcastPreviewCue], duration: Double) -> Bool {
        guard let first = lines.first, let last = lines.last else { return true }
        if first.start >= 15 || duration - last.end >= 15 { return true }
        if zip(lines, lines.dropFirst()).contains(where: { $1.start - $0.end >= 8 }) { return true }
        return coverage(lines, duration: duration) < 0.8
    }

    static func hasGap(_ lines: [PodcastPreviewCue], at time: Double) -> Bool {
        guard time.isFinite, time >= 0 else { return false }
        var low = 0, high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if lines[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        let previous = low == 0 ? 0 : lines[low - 1].end
        let next = low == lines.count ? Double.infinity : lines[low].start
        return previous <= time && next - previous >= 8 && next - time >= 2
    }

    static func filling(_ lines: [PodcastPreviewCue], with sample: [PodcastPreviewCue],
                        shift: Double) -> [PodcastPreviewCue] {
        guard shift.isFinite, !sample.isEmpty else { return lines }
        var result: [PodcastPreviewCue] = []
        var index = 0
        for cue in sample {
            let start = cue.start + shift, end = cue.end + shift
            guard start >= 0, end.isFinite, end > start, !cue.text.isEmpty else { continue }
            while index < lines.count && lines[index].start <= start {
                result.append(lines[index])
                index += 1
            }
            guard (result.last?.end ?? 0) <= start, index == lines.count || end <= lines[index].start else { continue }
            result.append(PodcastPreviewCue(start: start, end: end, text: cue.text))
        }
        result.append(contentsOf: lines.dropFirst(index))
        return result
    }

    // Only bridge gaps bracketed by two unique phrases with consistent timing.
    static func supplement(_ base: [PodcastPreviewCue], with other: [PodcastPreviewCue]) -> [PodcastPreviewCue] {
        guard base.count >= 2, other.count >= 3, base != other else { return base }
        let gaps = base.indices.dropFirst().filter { base[$0].start - base[$0 - 1].end >= 3 }
        guard !gaps.isEmpty else { return base }
        func anchors(_ cues: [PodcastPreviewCue]) -> [String: Int] {
            var map = [String: Int]()
            for (i, cue) in cues.enumerated() {
                let words = cue.text.lowercased().split { !$0.isLetter && !$0.isNumber }
                guard words.count >= 4, Set(words).count >= 3 else { continue }
                let key = words.joined(separator: " ")
                map[key] = map[key] == nil ? i : -1
            }
            return map
        }
        let source = anchors(other)
        var matches = [Int: Int]()
        for (phrase, index) in anchors(base) where index >= 0 {
            if let j = source[phrase], j >= 0 { matches[index] = j }
        }
        var additions = [PodcastPreviewCue]()
        for i in gaps {
            guard let left = matches[i - 1], let right = matches[i], right > left + 1 else { continue }
            let shift = base[i - 1].end - other[left].end
            guard abs(base[i].start - other[right].start - shift) <= 0.45 else { continue }
            for cue in other[(left + 1)..<right] where cue.start + shift >= base[i - 1].end && cue.end + shift <= base[i].start {
                additions.append(.init(start: cue.start + shift, end: cue.end + shift, text: cue.text))
            }
        }
        return filling(base, with: additions, shift: 0)
    }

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
        guard !alternative.isEmpty else { return original }
        // A gap repair can add only seconds to an hours-long episode.
        if alternative.count > original.count {
            var index = 0
            for line in alternative where line == original[index] {
                index += 1
                if index == original.count { return alternative }
            }
        }
        guard duration > 0 else { return original }
        return coverage(alternative, duration: duration) > coverage(original, duration: duration) + 0.15
            ? alternative : original
    }
}
