import SwiftUI
import UIKit

/// 协调原生 `ScrollView` 与卡片长按拖放排序的手势桥接组件：
/// 采用行内 `MarkerView` 限定命中区域，并将 `UILongPressGestureRecognizer` 挂到所属 `UIScrollView`，
/// 未达长按阈值前与原生滚动零冲突，命中行按住后独占纵向位移。
private struct ScrollSafeLongPressReorderModifier: ViewModifier {
    let isEnabled: Bool
    let minimumPressDuration: TimeInterval
    let onDragBegan: @MainActor () -> Void
    let onDragChanged: @MainActor (CGFloat) -> Void
    let onDragEnded: @MainActor () -> Void

    func body(content: Content) -> some View {
        content.background {
            if isEnabled {
                LongPressReorderAnchorView(
                    minimumPressDuration: minimumPressDuration,
                    onDragBegan: onDragBegan,
                    onDragChanged: onDragChanged,
                    onDragEnded: onDragEnded
                )
            }
        }
    }
}

private struct LongPressReorderAnchorView: UIViewRepresentable {
    let minimumPressDuration: TimeInterval
    let onDragBegan: @MainActor () -> Void
    let onDragChanged: @MainActor (CGFloat) -> Void
    let onDragEnded: @MainActor () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            minimumPressDuration: minimumPressDuration,
            onDragBegan: onDragBegan,
            onDragChanged: onDragChanged,
            onDragEnded: onDragEnded
        )
    }

    func makeUIView(context: Context) -> MarkerView {
        let view = MarkerView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        context.coordinator.marker = view
        view.onHierarchyChange = { [weak coordinator = context.coordinator] in
            coordinator?.attachIfNeeded()
        }
        return view
    }

    func updateUIView(_ uiView: MarkerView, context: Context) {
        context.coordinator.marker = uiView
        context.coordinator.updateCallbacks(
            minimumPressDuration: minimumPressDuration,
            onDragBegan: onDragBegan,
            onDragChanged: onDragChanged,
            onDragEnded: onDragEnded
        )
        context.coordinator.attachIfNeeded()
    }

    static func dismantleUIView(_ uiView: MarkerView, coordinator: Coordinator) {
        uiView.onHierarchyChange = nil
        coordinator.detach()
    }

    final class MarkerView: UIView {
        var onHierarchyChange: (() -> Void)?

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            onHierarchyChange?()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onHierarchyChange?()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            onHierarchyChange?()
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var marker: MarkerView?
        private var minimumPressDuration: TimeInterval
        private var onDragBegan: @MainActor () -> Void
        private var onDragChanged: @MainActor (CGFloat) -> Void
        private var onDragEnded: @MainActor () -> Void

        private weak var attachedScrollView: UIScrollView?
        private var recognizer: UILongPressGestureRecognizer?
        private var dragStartWindowY: CGFloat = 0
        private var isActiveDrag = false

        init(
            minimumPressDuration: TimeInterval,
            onDragBegan: @escaping @MainActor () -> Void,
            onDragChanged: @escaping @MainActor (CGFloat) -> Void,
            onDragEnded: @escaping @MainActor () -> Void
        ) {
            self.minimumPressDuration = minimumPressDuration
            self.onDragBegan = onDragBegan
            self.onDragChanged = onDragChanged
            self.onDragEnded = onDragEnded
            super.init()
        }

        func updateCallbacks(
            minimumPressDuration: TimeInterval,
            onDragBegan: @escaping @MainActor () -> Void,
            onDragChanged: @escaping @MainActor (CGFloat) -> Void,
            onDragEnded: @escaping @MainActor () -> Void
        ) {
            self.minimumPressDuration = minimumPressDuration
            self.onDragBegan = onDragBegan
            self.onDragChanged = onDragChanged
            self.onDragEnded = onDragEnded
            recognizer?.minimumPressDuration = minimumPressDuration
        }

        func attachIfNeeded() {
            var ancestor = marker?.superview
            while let view = ancestor, !(view is UIScrollView) {
                ancestor = view.superview
            }
            guard let scrollView = ancestor as? UIScrollView, marker?.window != nil else {
                detach()
                return
            }
            guard attachedScrollView !== scrollView else { return }
            detach()
            let gesture = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            gesture.minimumPressDuration = minimumPressDuration
            gesture.allowableMovement = 8
            gesture.delaysTouchesBegan = false
            gesture.cancelsTouchesInView = true
            gesture.delegate = self
            scrollView.addGestureRecognizer(gesture)
            attachedScrollView = scrollView
            recognizer = gesture
        }

        func detach() {
            cancelActiveDragIfNeeded()
            if let recognizer, let attachedScrollView {
                attachedScrollView.removeGestureRecognizer(recognizer)
            }
            recognizer = nil
            attachedScrollView = nil
        }

        func cancelActiveDragIfNeeded() {
            guard isActiveDrag else { return }
            isActiveDrag = false
            onDragEnded()
        }

        @objc
        private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began:
                isActiveDrag = true
                dragStartWindowY = gesture.location(in: nil).y
                onDragBegan()
            case .changed:
                guard isActiveDrag else { return }
                let deltaY = gesture.location(in: nil).y - dragStartWindowY
                onDragChanged(deltaY)
            case .ended, .cancelled, .failed:
                guard isActiveDrag else { return }
                isActiveDrag = false
                onDragEnded()
            default:
                break
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let marker, marker.window != nil,
                  !(attachedScrollView?.isDragging == true || attachedScrollView?.isDecelerating == true) else {
                return false
            }
            return marker.bounds.contains(touch.location(in: marker))
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            gestureRecognizer.state == .possible
        }
    }
}

extension View {
    /// 为滚动列表卡片挂载不阻断上下滑屏的长按拖拽重排手势。
    func scrollSafeLongPressReorder(
        isEnabled: Bool,
        minimumPressDuration: TimeInterval = 0.25,
        onDragBegan: @escaping @MainActor () -> Void,
        onDragChanged: @escaping @MainActor (CGFloat) -> Void,
        onDragEnded: @escaping @MainActor () -> Void
    ) -> some View {
        modifier(ScrollSafeLongPressReorderModifier(
            isEnabled: isEnabled,
            minimumPressDuration: minimumPressDuration,
            onDragBegan: onDragBegan,
            onDragChanged: onDragChanged,
            onDragEnded: onDragEnded
        ))
    }
}
