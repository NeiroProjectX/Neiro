import SwiftUI
import UIKit

/// 非泛型布局与手势常量命名空间（规避泛型类型 static 存储属性的编译限制）。
private enum SwipeRowLayout {
    static let buttonSize: CGFloat = 48
    static let buttonGap: CGFloat = 8
    /// 吸附阈值：拖动比例超过 0.5 判定为展开
    static let snapThreshold: CGFloat = 0.5
}

/// 可复用的“左滑显示删除”行。
/// 行主体与删除操作按钮横向相邻排列，支持滑动手势与点击操作。
struct SwipeDeleteRow<Content: View>: View {
    let accessibilityLabel: String
    let enabled: Bool
    /// 是否使用原生 DragGesture 驱动滑动展开。
    let useDirectSwipe: Bool
    let deleteButtonSize: CGFloat
    let deleteButtonVisualSize: CGFloat
    let onDelete: () -> Void
    /// 行主体被轻点时触发（预设用它来“应用这一条”）。
    let onOpen: (() -> Void)?
    private let content: Content

    @Environment(\.isEnabled) private var isEnabled
    /// 当前展开程度：0 = 收起，1 = 完全展开。
    @State private var reveal: CGFloat = 0
    @State private var dragStartReveal: CGFloat?

    init(enabled: Bool = true,
         useDirectSwipe: Bool = false,
         deleteButtonSize: CGFloat = SwipeRowLayout.buttonSize,
         deleteButtonVisualSize: CGFloat? = nil,
         accessibilityLabel: String,
         onDelete: @escaping () -> Void,
         onOpen: (() -> Void)? = nil,
         @ViewBuilder content: () -> Content) {
        self.enabled = enabled
        self.useDirectSwipe = useDirectSwipe
        self.deleteButtonSize = deleteButtonSize
        self.deleteButtonVisualSize = deleteButtonVisualSize ?? deleteButtonSize
        self.accessibilityLabel = accessibilityLabel
        self.onDelete = onDelete
        self.onOpen = onOpen
        self.content = content()
    }

    private var isOpen: Bool { reveal > SwipeRowLayout.snapThreshold }
    private var revealDistance: CGFloat { deleteButtonSize + SwipeRowLayout.buttonGap }

    var body: some View {
        rowBody
            .overlay(alignment: .trailing) {
                deleteButton
                    // 将删除按钮偏移到卡片右侧外边缘。
                    .offset(x: revealDistance)
            }
            // 整个链条随 reveal 向左平移
            .offset(x: -reveal * revealDistance)
            // 裁剪卡片区域。
            .clipShape(RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))
            .contentShape(Rectangle())
            .background {
                // 手势桥接器：处理与外层 ScrollView 的手势协同。
                if !useDirectSwipe {
                    SwipeRowInteractionBridge(
                        isEnabled: isEnabled,
                        canSwipe: enabled,
                        canSwipeRight: isOpen,
                        handlesTap: true,
                        onTap: handleTap,
                        onSwipeChanged: handleSwipeChanged,
                        onSwipeEnded: handleSwipeEnded
                    )
                }
            }
            .modifier(DirectSwipeModifier(
                isActive: useDirectSwipe && isEnabled && enabled,
                onChanged: handleSwipeChanged,
                onEnded: handleSwipeEnded
            ))
            // 直接手势模式下的轻点操作处理。
            .onTapGesture { if useDirectSwipe { handleTap() } }
            .onChange(of: enabled) { _, isNowEnabled in
                if !isNowEnabled && reveal > 0 {
                    withAnimation(.easeOut(duration: 0.2)) { reveal = 0 }
                }
            }
    }

    private var rowBody: some View {
        content
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(onOpen == nil ? [] : .isButton)
            .accessibilityActions {
                if let onOpen { Button("应用", action: onOpen) }
                if enabled { Button(accessibilityLabel, action: performDelete) }
            }
    }

    private var deleteButton: some View {
        Button(action: performDelete) {
            Image(systemName: "trash.fill")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: deleteButtonVisualSize, height: deleteButtonVisualSize)
                .background(NeiroTheme.destructiveAccent)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .frame(width: deleteButtonSize, height: deleteButtonSize)
        .contentShape(Rectangle())
        .accessibilityLabel(accessibilityLabel)
        // 收起时隐藏按钮以防误触与无障碍遍历。
        .opacity(reveal > 0 ? 1 : 0)
        .allowsHitTesting(isOpen)
        .accessibilityHidden(!isOpen)
    }

    // MARK: - 交互决策逻辑

    private func handleTap() {
        guard isEnabled else { return }
        if isOpen {
            // 已展开时轻点收起。
            withAnimation(.easeOut(duration: 0.2)) {
                reveal = 0
            }
        } else {
            // 未展开时触发打开操作。
            onOpen?()
        }
    }

    private func handleSwipeChanged(_ translation: CGFloat) {
        guard enabled, isEnabled else { return }
        if dragStartReveal == nil {
            dragStartReveal = reveal
        }
        let start = dragStartReveal ?? 0
        // translation 向左为负数：向左拖动时增加 reveal
        let rawReveal = start - translation / revealDistance
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            reveal = min(1, max(0, rawReveal))
        }
    }

    private func handleSwipeEnded(_ translation: CGFloat, cancelled: Bool) {
        let start = dragStartReveal ?? 0
        dragStartReveal = nil
        guard enabled, isEnabled, !cancelled else {
            withAnimation(.easeOut(duration: 0.2)) {
                reveal = start >= SwipeRowLayout.snapThreshold ? 1 : 0
            }
            return
        }

        // 吸附决策：超过半程展开，否则收起
        let targetReveal: CGFloat = reveal >= SwipeRowLayout.snapThreshold ? 1 : 0
        withAnimation(.easeOut(duration: 0.2)) {
            reveal = targetReveal
        }
    }

    private func performDelete() {
        guard enabled, isOpen else { return }
        withAnimation(.easeOut(duration: 0.2)) {
            reveal = 0
        }
        onDelete()
    }
}

// MARK: - 自包含 UIKit 手势仲裁桥接器（零外部业务依赖）

private struct SwipeRowInteractionBridge: UIViewRepresentable {
    let isEnabled: Bool
    let canSwipe: Bool
    let canSwipeRight: Bool
    let handlesTap: Bool
    let onTap: () -> Void
    let onSwipeChanged: (CGFloat) -> Void
    let onSwipeEnded: (_ translation: CGFloat, _ cancelled: Bool) -> Void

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
        var configuration: SwipeRowInteractionBridge
        weak var marker: MarkerView?
        private weak var targetScrollView: UIScrollView?
        private weak var fallbackHostView: UIView?

        private lazy var pan: UIPanGestureRecognizer = {
            let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan))
            recognizer.maximumNumberOfTouches = 1
            recognizer.cancelsTouchesInView = true
            recognizer.delegate = self
            return recognizer
        }()

        private lazy var tap: BoundedSwipeTapRecognizer = {
            let recognizer = BoundedSwipeTapRecognizer(target: self, action: #selector(handleTap))
            recognizer.cancelsTouchesInView = true
            recognizer.delegate = self
            return recognizer
        }()

        init(configuration: SwipeRowInteractionBridge) {
            self.configuration = configuration
        }

        func attach() {
            guard let marker, marker.window != nil else {
                detach()
                return
            }

            // 寻找最近的祖先 UIScrollView
            var ancestor = marker.superview
            while let current = ancestor, !(current is UIScrollView) {
                ancestor = current.superview
            }

            if let scroll = ancestor as? UIScrollView {
                guard scroll !== targetScrollView else { return }
                detach()
                targetScrollView = scroll
                scroll.addGestureRecognizer(pan)
                scroll.addGestureRecognizer(tap)
            } else if let host = marker.superview {
                guard host !== fallbackHostView else { return }
                detach()
                fallbackHostView = host
                host.addGestureRecognizer(pan)
                host.addGestureRecognizer(tap)
            }
        }

        func detach() {
            targetScrollView?.removeGestureRecognizer(pan)
            targetScrollView?.removeGestureRecognizer(tap)
            targetScrollView = nil

            fallbackHostView?.removeGestureRecognizer(pan)
            fallbackHostView?.removeGestureRecognizer(tap)
            fallbackHostView = nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard configuration.isEnabled, let marker, marker.window != nil else { return false }
            let locationInMarker = touch.location(in: marker)
            guard marker.bounds.contains(locationInMarker) else { return false }

            if gestureRecognizer === tap, targetScrollView?.isDragging == true || targetScrollView?.isDecelerating == true {
                return false
            }
            return gestureRecognizer === pan ? configuration.canSwipe : configuration.handlesTap
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard configuration.isEnabled else { return false }
            guard gestureRecognizer === pan else { return configuration.handlesTap }

            let movement = pan.translation(in: nil)
            // 仅在横向位移大于纵向时接管手势。
            guard abs(movement.x) > abs(movement.y) else { return false }

            // 向右滑时，只有处于展开状态（canSwipeRight 为真）才激活
            if movement.x > 0 && !configuration.canSwipeRight {
                return false
            }
            return configuration.canSwipe
        }

        // 横向 pan 激活时要求 ScrollView 识别器失败。
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            gestureRecognizer === pan && otherGestureRecognizer === targetScrollView?.panGestureRecognizer
        }

        // Tap 识别要求 pan 与滚动识别失败后触发。
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === pan { return false }
            return gestureRecognizer === tap
                && (otherGestureRecognizer === pan || otherGestureRecognizer === targetScrollView?.panGestureRecognizer)
        }

        @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, configuration.isEnabled, configuration.handlesTap else { return }
            configuration.onTap()
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            let translation = recognizer.translation(in: nil).x
            switch recognizer.state {
            case .began, .changed:
                guard configuration.isEnabled, configuration.canSwipe else { return }
                configuration.onSwipeChanged(translation)
            case .ended:
                configuration.onSwipeEnded(translation, false)
            case .cancelled, .failed:
                configuration.onSwipeEnded(translation, true)
            default:
                break
            }
        }
    }

    /// 位移限制轻点识别器：位移超过 8pt 判定失败。
    final class BoundedSwipeTapRecognizer: UITapGestureRecognizer {
        private static let maximumMovement: CGFloat = 8
        private var initialPoint: CGPoint?

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            initialPoint = touches.first?.location(in: nil)
            super.touchesBegan(touches, with: event)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            if let initialPoint, let current = touches.first?.location(in: nil) {
                let dx = current.x - initialPoint.x
                let dy = current.y - initialPoint.y
                if dx * dx + dy * dy >= Self.maximumMovement * Self.maximumMovement {
                    state = .failed
                    return
                }
            }
            super.touchesMoved(touches, with: event)
        }

        override func reset() {
            initialPoint = nil
            super.reset()
        }
    }
}

/// 直接手势模式：用 SwiftUI 原生 `DragGesture` 驱动左右滑动展开删除。
///
/// 只有在宿主整块画布挂了 `.highPriorityGesture` 时才需要（否则桥接器已足够）。
/// 纵向分量占优时完全不接管，把下滑收起与列表滚动留给宿主。
private struct DirectSwipeModifier: ViewModifier {
    let isActive: Bool
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat, Bool) -> Void

    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        if isActive && isEnabled {
            content.gesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { value in
                        guard abs(value.translation.width) > abs(value.translation.height) else { return }
                        onChanged(value.translation.width)
                    }
                    .onEnded { value in
                        guard abs(value.translation.width) > abs(value.translation.height) else { return }
                        onEnded(value.translation.width, false)
                    }
            )
        } else {
            content
        }
    }
}
