import SwiftUI
import Combine

struct PlaybackTime: Equatable, Sendable {
    var positionMs: Int64 = 0
    var durationMs: Int64 = 0
}

enum PlaybackDuration {
    /// Guards against Apple AVPlayer inflating `AVPlayerItem.duration` (~2x) on fragmented MP4
    /// streams (such as YouTube Music adaptive `audio/mp4` itag 140/141/139).
    static func resolve(reportedMs: Int64, expectedMs: Int64, positionMs: Int64 = 0) -> Int64 {
        guard reportedMs > 0 else { return max(expectedMs, 0) }
        guard expectedMs > 0 else { return reportedMs }
        if positionMs > expectedMs + 2_000 {
            return max(reportedMs, positionMs)
        }
        let delta = reportedMs - expectedMs
        let ratio = Double(reportedMs) / Double(expectedMs)
        if delta >= 3_000 && ratio >= 1.45 {
            return expectedMs
        }
        return reportedMs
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

/// Keeps the last rendered time while a page is offscreen.
@MainActor
struct PlaybackTimeView<Content: View>: View {
    let clock: PlaybackClock
    let active: Bool
    let content: (PlaybackTime) -> Content
    @State private var time: PlaybackTime

    init(clock: PlaybackClock, active: Bool, @ViewBuilder content: @escaping (PlaybackTime) -> Content) {
        self.clock = clock
        self.active = active
        self.content = content
        _time = State(initialValue: clock.time)
    }

    var body: some View {
        let snapshot = time
        return content(active && snapshot != clock.time ? clock.time : snapshot)
            .task(id: active) {
                guard active else { return }
                for await _ in clock.$time.values {
                    guard !Task.isCancelled else { return }
                    let latest = clock.time
                    if time != latest { time = latest }
                }
            }
    }
}
