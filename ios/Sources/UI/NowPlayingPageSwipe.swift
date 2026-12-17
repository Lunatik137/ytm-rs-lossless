import SwiftUI
import UIKit

enum NowPlayingPageSwipe {
    static func offset(_ translation: CGFloat, width: CGFloat, atBoundary: Bool) -> CGFloat {
        guard width > 0 else { return 0 }
        if atBoundary {
            return translation * 0.28 / (1 + abs(translation) / width)
        }
        return min(max(translation, -width), width)
    }

    static func targetIndex(from current: Int, count: Int, width: CGFloat,
                            translation: CGFloat, projected: CGFloat) -> Int {
        guard width > 0 else { return current }
        let distance = abs(translation)
        let flicked = distance >= 16 && translation * projected > 0 && abs(projected) >= width * 0.38
        guard distance >= width * 0.23 || flicked else { return current }
        let next = current + (translation < 0 ? 1 : -1)
        return (0..<count).contains(next) ? next : current
    }
}

enum PlayerSurfaceSwipe: Equatable {
    case page
    case dismiss
    case scroll

    init?(translation: CGSize, allowsPaging: Bool, allowsDismissal: Bool) {
        let horizontal = abs(translation.width)
        let vertical = abs(translation.height)
        if horizontal > vertical * 1.2 {
            self = allowsPaging ? .page : .scroll
        } else if vertical > horizontal * 1.35 {
            self = translation.height > 0 && allowsDismissal ? .dismiss : .scroll
        } else {
            return nil
        }
    }
}

final class PlayerPageMotion: ObservableObject {
    @Published private(set) var dragOffset: CGFloat = 0
    var scrubberFrame = CGRect.null
    var artworkFrame = CGRect.null

    func track(_ offset: CGFloat) {
        guard abs(offset - dragOffset) >= 0.35 else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { dragOffset = offset }
    }

    func reset() {
        if dragOffset != 0 { dragOffset = 0 }
    }
}

struct PlayerPageTranslation: ViewModifier {
    @ObservedObject var motion: PlayerPageMotion
    let selectedOffset: CGFloat

    func body(content: Content) -> some View {
        content.offset(x: selectedOffset + motion.dragOffset)
    }
}

@available(iOS 18.0, *)
struct HorizontalPlayerPan: UIGestureRecognizerRepresentable {
    let excludesPoint: (CGPoint) -> Bool
    let changed: (CGFloat) -> Void
    let ended: (CGFloat, CGFloat) -> Void
    let cancelled: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator()
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        context.coordinator.excludesPoint = excludesPoint
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        context.coordinator.excludesPoint = excludesPoint
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let translation = recognizer.translation(in: nil).x
        switch recognizer.state {
        case .began, .changed:
            changed(translation)
        case .ended:
            let projected = translation + recognizer.velocity(in: nil).x * 0.18
            ended(translation, projected)
        case .cancelled, .failed:
            cancelled()
        default:
            break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var excludesPoint: (CGPoint) -> Bool = { _ in false }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if excludesPoint(touch.location(in: nil)) { return false }
            var view = touch.view
            while let current = view {
                if current is UISlider { return false }
                view = current.superview
            }
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: nil)
            return abs(velocity.x) > abs(velocity.y) * 1.2
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            otherGestureRecognizer is UIPanGestureRecognizer && !isVerticalScrollPan(otherGestureRecognizer)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            isVerticalScrollPan(otherGestureRecognizer)
        }

        private func isVerticalScrollPan(_ gesture: UIGestureRecognizer) -> Bool {
            guard let scroll = gesture.view as? UIScrollView, scroll.panGestureRecognizer === gesture else { return false }
            return !scroll.alwaysBounceHorizontal && scroll.contentSize.width <= scroll.bounds.width + 1
        }
    }
}
