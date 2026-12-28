import SwiftUI
import UIKit

struct MiniPlayerTitle: View {
    let title: String
    let manualDrag: CGFloat?
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var playhead = Date()
    @State private var suspendedAt: Date?
    @State private var resumePhase: Double = 0
    @State private var scrubOrigin: CGFloat?
    private let pause: Double = 1.65

    var body: some View {
        let titleWidth = (title as NSString).size(withAttributes: [.font: UIFont.boldSystemFont(ofSize: 14)]).width
        GeometryReader { bounds in
            let overflow = max(titleWidth - bounds.size.width, 0)
            if reduceMotion || overflow < 1 {
                titleText.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: manualDrag != nil || !animatesTitle)) { timeline in
                    let automatic = titleOffset(at: suspendedAt ?? timeline.date, overflow: overflow)
                    let offset = manualDrag.map { scrubbedOffset(from: scrubOrigin ?? automatic, drag: $0, overflow: overflow) }
                        ?? automatic
                    titleText
                        .fixedSize(horizontal: true, vertical: false)
                        .offset(x: -offset)
                        .frame(width: bounds.size.width, height: bounds.size.height, alignment: .leading)
                        .clipped()
                }
                .onChange(of: manualDrag) { [previous = manualDrag] current in
                    if current != nil && scrubOrigin == nil {
                        scrubOrigin = titleOffset(at: Date(), overflow: overflow)
                    } else if current == nil, let origin = scrubOrigin, let previous {
                        let offset = scrubbedOffset(from: origin, drag: previous, overflow: overflow)
                        resumePhase = pause + travelTime(overflow) * Double(offset / overflow)
                        playhead = Date().addingTimeInterval(pause)
                        scrubOrigin = nil
                    }
                }
            }
        }
        .frame(height: 19)
        .onChange(of: animatesTitle) { animating in
            if animating, let suspendedAt {
                playhead = playhead.addingTimeInterval(Date().timeIntervalSince(suspendedAt))
                self.suspendedAt = nil
            } else if !animating {
                suspendedAt = Date()
            }
        }
    }

    private var animatesTitle: Bool { active && scenePhase == .active }

    private var titleText: some View {
        Text(title)
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(.white)
            .lineLimit(1)
    }

    private func travelTime(_ overflow: CGFloat) -> Double {
        max(Double(overflow) / 38, 0.6)
    }

    private func scrubbedOffset(from origin: CGFloat, drag: CGFloat, overflow: CGFloat) -> CGFloat {
        min(max(origin - drag, 0), overflow)
    }

    private func titleOffset(at date: Date, overflow: CGFloat) -> CGFloat {
        let travel = travelTime(overflow)
        let elapsed = resumePhase + max(date.timeIntervalSince(playhead), 0)
        let phase = elapsed.truncatingRemainder(dividingBy: 2 * (pause + travel))
        let forward = min(max((phase - pause) / travel, 0), 1)
        let backward = min(max((phase - 2 * pause - travel) / travel, 0), 1)
        return overflow * CGFloat(forward - backward)
    }
}

struct MiniPlayerProgress: View {
    let fraction: Double
    let accent: Color

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.white.opacity(0.14))
                Rectangle().fill(accent).frame(width: geo.size.width * CGFloat(min(max(fraction, 0), 1)))
            }
        }
        .frame(height: 2.5)
        .allowsHitTesting(false)
    }
}

struct MiniPlayerSurface: ViewModifier {
    static let height: CGFloat = 64.5
    let glassEnabled: Bool
    let palette: ArtworkPalette

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14)
        let gradient = LinearGradient(
            colors: [palette.primary, palette.secondary],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        if #available(iOS 26, *), glassEnabled {
            content
                .background { shape.fill(gradient).opacity(0.6) }
                .glassEffect(.regular.tint(palette.primary.opacity(0.36)), in: shape)
        } else {
            content.background(gradient, in: shape)
        }
    }
}
