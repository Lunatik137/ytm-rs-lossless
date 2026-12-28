import SwiftUI
import UIKit

struct PodcastBackGesture {
    private var startedRightward: Bool?
    private(set) var offset: CGFloat = 0

    mutating func update(_ translation: CGSize) {
        if startedRightward == nil { startedRightward = Self.isRightward(translation) }
        if startedRightward == true { offset = max(0, translation.width) }
    }

    private static func isRightward(_ drag: CGSize) -> Bool {
        drag.width > abs(drag.height) * 1.35
    }

    func shouldClose(_ drag: CGSize, projected: CGFloat) -> Bool {
        startedRightward != false && Self.isRightward(drag) && (drag.width >= 80 || (drag.width >= 24 && projected >= 150))
    }
}

enum NowPlayingPageSwipe {
    static func minimizesPlayer(from index: Int, width: CGFloat, translation: CGFloat, projected: CGFloat) -> Bool {
        // Treat the mini player as the page before the first tab.
        index == 0 && targetIndex(from: 1, count: 2, width: width, translation: translation, projected: projected) == 0
    }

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

    static func podcastDirection(locked: Self?, translation: CGSize, atTop: Bool) -> Self? {
        locked ?? Self(translation: translation, allowsPaging: true, allowsDismissal: atTop)
    }

    static func shouldDismiss(distance: CGFloat, projected: CGFloat) -> Bool {
        distance > 100 || (distance > 25 && projected > 145)
    }

    static func shouldMinimizeUp(translation: CGSize, projected: CGSize) -> Bool {
        -translation.height > abs(translation.width) * 1.5 &&
            shouldDismiss(distance: -translation.height, projected: -projected.height)
    }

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

struct DisableScrollBounce: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            var current = uiView.superview
            while let node = current {
                if let scroll = node as? UIScrollView {
                    if scroll.bounces { scroll.bounces = false }
                    if scroll.alwaysBounceVertical { scroll.alwaysBounceVertical = false }
                    break
                }
                current = node.superview
            }
        }
    }
}

struct PlayerMinimizeSwipe: ViewModifier {
    let enabled: Bool
    let minimize: () -> Void

    func body(content: Content) -> some View {
        content.simultaneousGesture(
            DragGesture(minimumDistance: 16, coordinateSpace: .global)
                .onEnded { value in
                    guard enabled, PlayerSurfaceSwipe.shouldMinimizeUp(
                        translation: value.translation, projected: value.predictedEndTranslation
                    ) else { return }
                    minimize()
                },
            including: enabled ? .all : .subviews
        )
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

struct PlayerPagePan: ViewModifier {
    let excludesPoint: (CGPoint) -> Bool
    let changed: (CGFloat) -> Void
    let ended: (CGFloat, CGFloat) -> Void
    let cancelled: () -> Void
    @GestureState private var legacySwipeActive = false
    @State private var legacySwipeAxis: PlayerDragAxis?

    func body(content: Content) -> some View {
        let pages = content.contentShape(Rectangle())
        if #available(iOS 18.0, *) {
            // The UIKit coordinator decides which gestures may run simultaneously.
            pages.gesture(HorizontalPlayerPan(excludesPoint: excludesPoint, changed: changed,
                                              ended: ended, cancelled: cancelled))
        } else {
            pages.simultaneousGesture(legacyPageSwipe())
                .onChange(of: legacySwipeActive) { active in
                    if !active {
                        Task { @MainActor in
                            if !legacySwipeActive && legacySwipeAxis != nil {
                                legacySwipeAxis = nil
                                cancelled()
                            }
                        }
                    }
                }
        }
    }

    private func legacyPageSwipe() -> some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .updating($legacySwipeActive) { _, active, _ in active = true }
            .onChanged { swipe in
                let drag = swipe.translation
                if legacySwipeAxis == nil {
                    if excludesPoint(swipe.startLocation) { return }
                    if abs(drag.width) > abs(drag.height) * 1.2 {
                        legacySwipeAxis = .horizontal
                    } else if abs(drag.height) > abs(drag.width) * 1.2 {
                        legacySwipeAxis = .vertical
                    }
                }
                if legacySwipeAxis == .horizontal { changed(drag.width) }
            }
            .onEnded { swipe in
                defer { legacySwipeAxis = nil }
                guard legacySwipeAxis == .horizontal else { return }
                ended(swipe.translation.width, swipe.predictedEndTranslation.width)
            }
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
            !isVerticalScrollPan(otherGestureRecognizer) && !(otherGestureRecognizer is UILongPressGestureRecognizer)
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
