import SwiftUI
import UIKit

/// Keep the entire card in the List's layout tree. A second hosting
/// controller could repaint a longer reply without invalidating the size
/// the List had measured. Only the gesture needs a UIKit bridge.
struct SwipeReplyRow<Content: View>: View {
    let onReply: () -> Void
    let onFrame: (CGRect) -> Void
    @ViewBuilder let content: () -> Content
    @State private var translation: CGFloat = 0
    @State private var armed = false
    private let threshold: CGFloat = 64

    var body: some View {
        let progress = min(1, max(0, (translation - 12) / (threshold - 12)))
        content()
            .offset(x: translation)
            .background(alignment: .leading) {
                Image(systemName: "arrowshape.turn.up.left.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(armed ? Color.primary : Color.secondary)
                    .frame(width: 28)
                    .scaleEffect(0.6 + 0.4 * progress)
                    .opacity(progress)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(ReplyPan(action: move))
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { onFrame($0) }
            .accessibilityAction(named: "Reply") { onReply() }
    }

    private func move(_ pan: UIPanGestureRecognizer) {
        let dx = max(0, pan.translation(in: pan.view).x)
        switch pan.state {
        case .began, .changed:
            let extra = max(0, dx - threshold)
            translation = min(dx, threshold) + 120 * (1 - 1 / (extra * 0.55 / 120 + 1))
            if dx >= threshold && !armed { haptic() }
            armed = dx >= threshold
        case .ended, .cancelled, .failed:
            let commit = pan.state == .ended && armed && dx >= threshold
            armed = false
            let speed = translation > 1 ? min(3, max(-3, -pan.velocity(in: pan.view).x / translation)) : 0
            withAnimation(.interpolatingSpring(duration: commit ? 0.55 : 0.4, bounce: 0, initialVelocity: speed)) {
                translation = 0
            }
            if commit { haptic(); onReply() }
        default: break
        }
    }
}

struct ReplyPan: UIGestureRecognizerRepresentable {
    let action: (UIPanGestureRecognizer) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        action(recognizer)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func shouldReceiveTouch(on view: UIView?, in root: UIView) -> Bool {
            !HorizontalScrollGate.claimsTouch(startingAt: view, stoppingAt: root)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let root = gestureRecognizer.view else { return false }
            return shouldReceiveTouch(on: touch.view, in: root)
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            return velocity.x > abs(velocity.y)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer && other.view is UIScrollView
        }
    }
}

/// Decides whether a touch belongs to a nested horizontal scroll view.
/// Pure UIKit inspection, no gesture state, so it is the same at every
/// content offset, the two ends included.
enum HorizontalScrollGate {
    /// True when `view`, or any ancestor below `root`, scrolls sideways.
    static func claimsTouch(startingAt view: UIView?, stoppingAt root: UIView) -> Bool {
        var current = view
        while let node = current, node !== root {
            if let scroll = node as? UIScrollView, scrollsSideways(scroll) { return true }
            current = node.superview
        }
        return false
    }

    /// Whether the scroll view has more content than room to the side.
    static func scrollsSideways(_ scroll: UIScrollView) -> Bool {
        guard scroll.isScrollEnabled else { return false }
        let inset = scroll.adjustedContentInset
        return scroll.contentSize.width + inset.left + inset.right > scroll.bounds.width + 0.5
    }
}
