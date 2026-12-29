import Foundation

struct MixKey: Sendable, Equatable {
    let root: Int
    let minor: Bool

    private var wheel: Int { ((root + (minor ? 3 : 0)) * 7 + 7) % 12 }

    func compatible(with other: MixKey) -> Bool {
        let distance = abs(wheel - other.wheel)
        return minor == other.minor ? min(distance, 12 - distance) <= 1 : distance == 0
    }
}

// Sample a short window each half second off the playback thread. Accumulate
// pitch classes across three octaves without retaining the entire decoded file.
struct MixTonality {
    private var chroma = [Double](repeating: 0, count: 12)
    private var buffer = [Double]()
    private var skip = 0

    mutating func add(_ sample: Float, rate: Double) {
        if skip > 0 {
            skip -= 1
            return
        }
        buffer.append(Double(sample))
        let count = Int(rate * 0.16)
        guard buffer.count >= count else { return }
        defer {
            buffer.removeAll(keepingCapacity: true)
            skip = Int(rate * 0.34)
        }
        for i in buffer.indices {
            buffer[i] *= 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(count))
        }
        for note in 48..<84 {
            let hz = 440.0 * pow(2.0, Double(note - 69) / 12.0)
            let coefficient = 2 * cos(2 * Double.pi * hz / rate)
            var a = 0.0
            var b = 0.0
            for x in buffer {
                let next = x + coefficient * a - b
                b = a
                a = next
            }
            chroma[note % 12] += sqrt(max(0, a * a + b * b - coefficient * a * b)) / Double(count)
        }
    }

    var key: MixKey? {
        let total = chroma.reduce(0, +)
        guard total > 0.001 else { return nil }
        var best = 0.0
        var second = 0.0
        var result: MixKey?
        for root in 0..<12 {
            for minor in [false, true] {
                let third = (root + (minor ? 3 : 4)) % 12
                let score = chroma[root] + chroma[third] + chroma[(root + 7) % 12]
                if score > best {
                    second = best
                    best = score
                    result = MixKey(root: root, minor: minor)
                } else {
                    second = max(second, score)
                }
            }
        }
        return best - second >= 0.12 * total ? result : nil
    }
}
