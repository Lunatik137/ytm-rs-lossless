import SwiftUI
import Combine

struct PlaybackTime: Equatable, Sendable {
    var positionMs: Int64 = 0
    var durationMs: Int64 = 0
}

enum PlaybackDuration {
    static func youtube(approxMs: Int64?, lengthSeconds: Int64?, fallbackMs: Int64) -> Int64 {
        let approx = max(approxMs ?? 0, 0)
        guard let seconds = lengthSeconds, seconds > 0, seconds <= Int64.max / 1000 else {
            return resolve(reportedMs: approx, expectedMs: fallbackMs)
        }
        let length = seconds * 1000
        // Preserve subsecond timing only when both fields describe the same recording.
        return approx > 0 && abs(approx - length) <= 2_000 ? approx : length
    }

    static func resumePosition(_ savedMs: Int64, durationMs: Int64) -> Int64 {
        guard durationMs <= 0 || savedMs < durationMs else { return 0 }
        return max(savedMs, 0)
    }

    /// Guards against Apple AVPlayer inflating `AVPlayerItem.duration` (~2x) on fragmented MP4
    /// streams (such as YouTube Music adaptive `audio/mp4` itag 140/141/139).
    static func resolve(reportedMs: Int64, expectedMs: Int64) -> Int64 {
        guard reportedMs > 0 else { return max(expectedMs, 0) }
        return isInflated(reportedMs, relativeTo: expectedMs) ? expectedMs : reportedMs
    }

    static func isInflated(_ reportedMs: Int64, relativeTo expectedMs: Int64) -> Bool {
        guard expectedMs > 0, reportedMs > expectedMs else { return false }
        return reportedMs - expectedMs >= 3_000 && Double(reportedMs) / Double(expectedMs) >= 1.45
    }
}

@MainActor
final class PlaybackClock: ObservableObject {
    @Published private(set) var time = PlaybackTime()

    func update(positionMs: Int64? = nil, durationMs: Int64? = nil) {
        let next = PlaybackTime(positionMs: positionMs ?? time.positionMs, durationMs: durationMs ?? time.durationMs)
        if next != time { time = next }
    }
}

/// Keeps the last rendered time while a page is offscreen or the app is backgrounded.
@MainActor
struct PlaybackTimeView<Content: View>: View {
    let clock: PlaybackClock
    let active: Bool
    let minStepMs: Int64
    let content: (PlaybackTime) -> Content
    @Environment(\.scenePhase) private var scenePhase
    @State private var time: PlaybackTime

    init(clock: PlaybackClock, active: Bool, minStepMs: Int64 = 0, @ViewBuilder content: @escaping (PlaybackTime) -> Content) {
        self.clock = clock
        self.active = active
        self.minStepMs = minStepMs
        self.content = content
        _time = State(initialValue: clock.time)
    }

    var body: some View {
        let running = active && scenePhase == .active
        return content(time)
            .task(id: running) {
                guard running else { return }
                let initial = clock.time
                if time != initial { time = initial }
                for await _ in clock.$time.values {
                    guard !Task.isCancelled else { return }
                    let latest = clock.time
                    guard time != latest else { continue }
                    if minStepMs <= 0
                        || latest.durationMs != time.durationMs
                        || latest.positionMs < time.positionMs
                        || abs(latest.positionMs - time.positionMs) >= minStepMs {
                        time = latest
                    }
                }
            }
    }
}
