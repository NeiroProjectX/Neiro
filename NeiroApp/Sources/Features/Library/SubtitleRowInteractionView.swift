import SwiftUI
import UIKit

/// 行内 marker 限定命中范围；识别器挂在原 ScrollView，保留 SwiftUI 子导航和环境。
struct SubtitleRowInteractionView: UIViewRepresentable {
    let isEnabled: Bool
    let canSwipe: Bool
    let canSwipeRight: Bool
    let handlesTap: Bool
    let onTap: () -> Void
    let onSwipeChanged: (CGFloat) -> Void
    let onSwipeEnded: (CGFloat, Bool) -> Void
    var onTapLocation: ((CGPoint) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(configuration: self) }

    func makeUIView(context: Context) -> MarkerView {
        let view = MarkerView()
        view.isUserInteractionEnabled = false
        context.coordinator.marker = view
        view.onHierarchyChange = { [weak coordinator = context.coordinator] in coordinator?.attach() }
        return view
    }

    func updateUIView(_ uiView: MarkerView, context: Context) {
        context.coordinator.configuration = self
        context.coordinator.attach()
    }

    static func dismantleUIView(_ uiView: MarkerView, coordinator: Coordinator) {
        uiView.onHierarchyChange = nil
        coordinator.detach()
    }

    final class MarkerView: UIView {
        var onHierarchyChange: (() -> Void)?
        override func didMoveToWindow() { super.didMoveToWindow(); onHierarchyChange?() }
        override func didMoveToSuperview() { super.didMoveToSuperview(); onHierarchyChange?() }
        override func layoutSubviews() { super.layoutSubviews(); onHierarchyChange?() }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var configuration: SubtitleRowInteractionView
        weak var marker: MarkerView?
        private weak var scrollView: UIScrollView?
        private lazy var pan: UIPanGestureRecognizer = {
            let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan))
            recognizer.maximumNumberOfTouches = 1
            recognizer.cancelsTouchesInView = true
            recognizer.delegate = self
            return recognizer
        }()
        private lazy var tap: BoundedTapRecognizer = {
            let recognizer = BoundedTapRecognizer(target: self, action: #selector(handleTap))
            recognizer.cancelsTouchesInView = true
            recognizer.delegate = self
            return recognizer
        }()

        init(configuration: SubtitleRowInteractionView) { self.configuration = configuration }

        func attach() {
            var ancestor = marker?.superview
            while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
            guard let scroll = ancestor as? UIScrollView, marker?.window != nil else {
                detach()
                return
            }
            guard scroll !== scrollView else { return }
            detach()
            scrollView = scroll
            scroll.addGestureRecognizer(pan)
            scroll.addGestureRecognizer(tap)
        }

        func detach() {
            scrollView?.removeGestureRecognizer(pan)
            scrollView?.removeGestureRecognizer(tap)
            scrollView = nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard configuration.isEnabled, let marker, marker.window != nil,
                  marker.bounds.contains(touch.location(in: marker)) else { return false }
            if gestureRecognizer === tap, scrollView?.isDragging == true || scrollView?.isDecelerating == true {
                return false
            }
            return gestureRecognizer === pan ? configuration.canSwipe : configuration.handlesTap
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard configuration.isEnabled else { return false }
            guard gestureRecognizer === pan else { return configuration.handlesTap }
            let movement = pan.translation(in: nil)
            return configuration.canSwipe && (movement.x < 0 || configuration.canSwipeRight)
                && RowInteractionDecision.isHorizontalDrag(
                translationWidth: movement.x, translationHeight: movement.y)
        }

        // 横向先决，纵向一开始便失败给滚动；不在拖动结束后重新猜方向。
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            gestureRecognizer === pan && otherGestureRecognizer === scrollView?.panGestureRecognizer
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === pan { return otherGestureRecognizer === backGesture }
            return gestureRecognizer === tap
                && (otherGestureRecognizer === pan || otherGestureRecognizer === scrollView?.panGestureRecognizer)
        }

        private var backGesture: UIGestureRecognizer? {
            var responder: UIResponder? = scrollView
            while let current = responder {
                if let controller = current as? UIViewController,
                   let navigation = controller.navigationController {
                    return navigation.interactivePopGestureRecognizer
                }
                responder = current.next
            }
            return nil
        }

        @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, configuration.isEnabled, configuration.handlesTap else { return }
            if let onTapLocation = configuration.onTapLocation, let marker {
                onTapLocation(recognizer.location(in: marker))
            } else {
                configuration.onTap()
            }
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            let translation = recognizer.translation(in: nil).x
            switch recognizer.state {
            case .began, .changed:
                guard configuration.isEnabled, configuration.canSwipe else { return }
                configuration.onSwipeChanged(translation)
            case .ended: configuration.onSwipeEnded(translation, false)
            case .cancelled, .failed: configuration.onSwipeEnded(translation, true)
            default: break
            }
        }
    }

    /// 即使滚动被系统取消，越过点击边界的触摸也不能在松手时变成打开文件。
    final class BoundedTapRecognizer: UITapGestureRecognizer {
        private static let maximumMovement: CGFloat = 8
        private var origin: CGPoint?

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            origin = touches.first?.location(in: nil)
            super.touchesBegan(touches, with: event)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            if let origin, let point = touches.first?.location(in: nil) {
                let x = point.x - origin.x
                let y = point.y - origin.y
                if x * x + y * y >= Self.maximumMovement * Self.maximumMovement {
                    state = .failed
                    return
                }
            }
            super.touchesMoved(touches, with: event)
        }

        override func reset() {
            origin = nil
            super.reset()
        }
    }
}
