import SwiftUI
import UIKit

struct MiniPlayerTitle: View {
    let title: String
    let drag: CGSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cycleStart = Date()

    var body: some View {
        let titleWidth = (title as NSString).size(withAttributes: [.font: UIFont.boldSystemFont(ofSize: 14)]).width
        GeometryReader { bounds in
            let overflow = max(titleWidth - bounds.size.width, 0)
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion || overflow < 1 || drag != .zero)) { timeline in
                let offset = titleOffset(at: timeline.date, overflow: overflow)
                Text(title)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .offset(x: -offset)
                    .frame(width: bounds.size.width, height: bounds.size.height, alignment: .leading)
                    .clipped()
            }
        }
        .frame(height: 19)
        .onChange(of: drag == .zero) { stopped in
            if stopped { cycleStart = Date() }
        }
    }

    private func titleOffset(at date: Date, overflow: CGFloat) -> CGFloat {
        if drag != .zero {
            return min(max(-drag.width * 2, 0), overflow)
        }
        guard !reduceMotion, overflow >= 1 else { return 0 }
        let pause = 1.8
        let travel = max(Double(overflow) / 34, 0.5)
        let elapsed = max(date.timeIntervalSince(cycleStart), 0)
        let phase = elapsed.truncatingRemainder(dividingBy: 2 * (pause + travel))
        let forward = min(max((phase - pause) / travel, 0), 1)
        let backward = min(max((phase - 2 * pause - travel) / travel, 0), 1)
        return overflow * CGFloat(forward - backward)
    }
}

struct MiniPlayerSurface: ViewModifier {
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
