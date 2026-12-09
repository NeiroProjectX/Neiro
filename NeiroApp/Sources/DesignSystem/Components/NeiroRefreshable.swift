import Observation
import SwiftUI
import UIKit

/// 隔离滚动偏移追踪：仅订阅该对象的头部过渡视图会随滑动逐帧重绘，避免下方大型作品网格联动刷新。
@Observable @MainActor
final class NeiroScrollOffsetTracker {
    var offset: CGFloat = 0

    func progress(from start: CGFloat, to end: CGFloat) -> CGFloat {
        guard end > start else { return offset >= start ? 1 : 0 }
        return min(max((offset - start) / (end - start), 0), 1)
    }
}

/// 随滚动连续淡出原位控件的修饰器，保证吸顶停靠前平滑隐去且不阻挡拖动手势。
struct NeiroScrollFadeOutModifier: ViewModifier {
    let tracker: NeiroScrollOffsetTracker
    let fadeStart: CGFloat
    let fadeEnd: CGFloat

    func body(content: Content) -> some View {
        let fade = tracker.progress(from: fadeStart, to: fadeEnd)
        content
            .opacity(Double(1 - fade))
            .allowsHitTesting(fade < 0.7)
    }
}

/// 停靠副栏向下延伸的统一渐变高度与显现进度，使顶栏与副栏共用单一渐隐底幕。
struct NeiroDockedBackdropExtension: Equatable, Sendable {
    var reach: CGFloat = 0
    var progress: CGFloat = 0
}

struct NeiroDockedBackdropExtensionKey: PreferenceKey {
    static let defaultValue = NeiroDockedBackdropExtension()

    static func reduce(value: inout NeiroDockedBackdropExtension, nextValue: () -> NeiroDockedBackdropExtension) {
        let next = nextValue()
        value = NeiroDockedBackdropExtension(
            reach: max(value.reach, next.reach),
            progress: max(value.progress, next.progress)
        )
    }
}

/// 基于连续滚动进度平滑交接吸顶停靠栏，保持常驻挂载以消除显隐抖动。
struct NeiroDockedTransitionHost<Content: View>: View {
    let tracker: NeiroScrollOffsetTracker
    let dockStart: CGFloat
    let dockEnd: CGFloat
    var slidesVertically: Bool = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        let p = tracker.progress(from: dockStart, to: dockEnd)
        content()
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: NeiroDockedBackdropExtensionKey.self,
                        value: NeiroDockedBackdropExtension(
                            reach: max(0, proxy.size.height) * p,
                            progress: proxy.size.height > 0 ? p : 0
                        )
                    )
                }
            }
            .compositingGroup()
            .opacity(Double(p))
            .offset(y: slidesVertically ? (1 - p) * -4 : 0)
            .allowsHitTesting(p > 0.5)
            .accessibilityHidden(p <= 0.5)
    }
}

extension View {
    /// 保留系统下拉刷新的异步生命周期，仅隐藏当前滚动视口的刷新图标。
    func neiroRefreshable(action: @escaping @Sendable () async -> Void) -> some View {
        refreshable(action: action)
            .background {
                NeiroRefreshControlReader(content: self)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }

    /// 锁定部分页面过度的顶部越界高度，保留回弹弹簧手感的同时防止顶栏下方拉出大片空白。
    func neiroTopOverscroll(_ policy: NeiroTopOverscrollPolicy) -> some View {
        neiroScrollViewport(topOverscrollPolicy: policy, onOffsetChange: nil)
    }

    /// 柔顺有界顶部弹性：保留回弹手感，限制最大下拉距离以兼顾固定顶栏观感。
    func neiroSoftTopOverscroll(maxDistance: CGFloat = 52) -> some View {
        neiroTopOverscroll(.bounded(maxDistance: maxDistance))
    }

    /// 半屏/弹窗内禁用多余顶部越界回弹（保留底部弹性），防止内容超过半屏时与下拉收起手势抢帧冲突。
    func neiroSheetScrollStabilizer() -> some View {
        background {
            NeiroSheetScrollStabilizerReader()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// 绑定底层滚动视图，支持顶部弹性策略与基于真实 `contentOffset` 的位移回调。
    func neiroScrollViewport(
        topOverscrollPolicy: NeiroTopOverscrollPolicy = .bounded(maxDistance: 52),
        controller: NeiroScrollViewportController? = nil,
        onOffsetChange: (@MainActor @Sendable (CGFloat) -> Void)?
    ) -> some View {
        background {
            NeiroScrollViewportReader(
                topOverscrollPolicy: topOverscrollPolicy,
                controller: controller,
                onOffsetChange: onOffsetChange
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// 持有当前宿主 `UIScrollView` 弱引用，用于在惯性滑动中同步打断减速并执行精准滚动定位。
@MainActor
final class NeiroScrollViewportController {
    fileprivate weak var scrollView: UIScrollView?

    /// 先终止惯性减速再滚动到顶部；未绑定底层滚动视图时返回 `false` 以便回退 SwiftUI 锚点。
    @discardableResult
    func scrollToTop(animated: Bool = true) -> Bool {
        guard let scroll = scrollView, scroll.window != nil else { return false }
        scroll.setContentOffset(scroll.contentOffset, animated: false)
        let targetY = -scroll.adjustedContentInset.top
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: targetY), animated: animated)
        return true
    }

    /// 先终止惯性减速再直达内容底部；内容不足一屏时停在顶部。
    @discardableResult
    func scrollToBottom(animated: Bool = true) -> Bool {
        guard let scroll = scrollView, scroll.window != nil else { return false }
        scroll.setContentOffset(scroll.contentOffset, animated: false)
        let minY = -scroll.adjustedContentInset.top
        let maxY = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height
        let targetY = max(minY, maxY)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: targetY), animated: animated)
        return true
    }
}

/// 滚动视图顶部越界弹跳策略：全程保持 `scroll.bounces = true`，仅按场景约束最大下拉缓冲距离。
enum NeiroTopOverscrollPolicy: Equatable, Sendable {
    /// 原生完整弹性（主页、榜单、含下拉刷新的列表页）。
    case native
    /// 有界柔顺弹性：保留弹簧减速感，同时限制越界幅度防止拉出大片空白。
    case bounded(maxDistance: CGFloat)
}

private struct NeiroScrollViewportReader: UIViewRepresentable {
    let topOverscrollPolicy: NeiroTopOverscrollPolicy
    let controller: NeiroScrollViewportController?
    let onOffsetChange: (@MainActor @Sendable (CGFloat) -> Void)?

    func makeUIView(context: Context) -> NeiroScrollViewportAnchor {
        NeiroScrollViewportAnchor(
            topOverscrollPolicy: topOverscrollPolicy,
            controller: controller,
            onOffsetChange: onOffsetChange
        )
    }

    func updateUIView(_ view: NeiroScrollViewportAnchor, context: Context) {
        view.updateConfiguration(
            topOverscrollPolicy: topOverscrollPolicy,
            controller: controller,
            onOffsetChange: onOffsetChange
        )
    }

    static func dismantleUIView(_ view: NeiroScrollViewportAnchor, coordinator: ()) {
        view.stop()
    }
}

/// 绑定宿主 UIScrollView：通过真实安全区视口匹配避免零高度与安全区偏差，兼顾有界顶部弹性与稳定偏移上报。
@MainActor
private final class NeiroScrollViewportAnchor: UIView {
    private weak var scrollView: UIScrollView?
    private weak var trackedPanGesture: UIPanGestureRecognizer?
    private weak var controller: NeiroScrollViewportController?
    private var offsetObservation: NSKeyValueObservation?
    private var topOverscrollPolicy: NeiroTopOverscrollPolicy
    private var onOffsetChange: (@MainActor @Sendable (CGFloat) -> Void)?
    private var lastReportedOffset: CGFloat = 0
    private var lastObservedOffsetY: CGFloat = 0
    private var isActive = true
    private var isUpdatingLayout = false
    private var isApplyingClamp = false
    private var isReturningFromOverscroll = false
    private var pendingRecoveryTask: Task<Void, Never>?
    private lazy var scrollLifecycle = QuietRefreshScrollLifecycleView { [weak self] in
        self?.setNeedsLayout()
    }

    init(
        topOverscrollPolicy: NeiroTopOverscrollPolicy,
        controller: NeiroScrollViewportController?,
        onOffsetChange: (@MainActor @Sendable (CGFloat) -> Void)?
    ) {
        self.topOverscrollPolicy = topOverscrollPolicy
        self.controller = controller
        self.onOffsetChange = onOffsetChange
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func updateConfiguration(
        topOverscrollPolicy: NeiroTopOverscrollPolicy,
        controller: NeiroScrollViewportController?,
        onOffsetChange: (@MainActor @Sendable (CGFloat) -> Void)?
    ) {
        self.topOverscrollPolicy = topOverscrollPolicy
        if self.controller !== controller {
            if self.controller?.scrollView === scrollView {
                self.controller?.scrollView = nil
            }
            self.controller = controller
            controller?.scrollView = scrollView
        }
        self.onOffsetChange = onOffsetChange
        setNeedsLayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { detach() } else { setNeedsLayout() }
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        if superview == nil { detach() } else { setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard isActive, window != nil, !bounds.isEmpty else { return }
        isUpdatingLayout = true
        defer { isUpdatingLayout = false }
        attachIfNeeded()
    }

    func stop() {
        isActive = false
        detach()
    }

    private func detach() {
        pendingRecoveryTask?.cancel()
        pendingRecoveryTask = nil
        trackedPanGesture?.removeTarget(self, action: #selector(handlePanGesture(_:)))
        trackedPanGesture = nil
        offsetObservation?.invalidate()
        offsetObservation = nil
        scrollLifecycle.removeFromSuperview()
        if controller?.scrollView === scrollView {
            controller?.scrollView = nil
        }
        scrollView = nil
        lastReportedOffset = 0
        lastObservedOffsetY = 0
        isApplyingClamp = false
        isReturningFromOverscroll = false
    }

    private func attachIfNeeded() {
        guard let target = findOwningScrollView() else {
            if scrollView != nil { detach() }
            return
        }
        if scrollView === target {
            controller?.scrollView = target
            handleScrollUpdate(for: target)
            return
        }
        detach()
        scrollView = target
        controller?.scrollView = target
        lastObservedOffsetY = target.contentOffset.y
        target.panGestureRecognizer.addTarget(self, action: #selector(handlePanGesture(_:)))
        trackedPanGesture = target.panGestureRecognizer
        if scrollLifecycle.superview !== target {
            target.addSubview(scrollLifecycle)
        }
        handleScrollUpdate(for: target)
        offsetObservation = target.observe(\.contentOffset, options: [.initial, .new]) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, let scroll = self.scrollView else { return }
                self.handleScrollUpdate(for: scroll)
            }
        }
    }

    @objc private func handlePanGesture(_ gesture: UIPanGestureRecognizer) {
        guard case .bounded = topOverscrollPolicy, let scroll = scrollView else { return }
        switch gesture.state {
        case .began:
            pendingRecoveryTask?.cancel()
            pendingRecoveryTask = nil
            isReturningFromOverscroll = false
        case .ended, .cancelled, .failed:
            scheduleOverscrollRecovery(for: scroll)
        default:
            break
        }
    }

    private func scheduleOverscrollRecovery(for scroll: UIScrollView) {
        pendingRecoveryTask?.cancel()
        pendingRecoveryTask = Task { @MainActor [weak self, weak scroll] in
            await Task.yield()
            guard !Task.isCancelled, let self, let scroll, self.scrollView === scroll else { return }
            self.recoverOverscrollIfNeeded(for: scroll, force: false)
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let scroll = self.scrollView, !self.isReturningFromOverscroll || scroll.contentOffset.y < -scroll.adjustedContentInset.top - 0.5 else { return }
            self.recoverOverscrollIfNeeded(for: scroll, force: true)
        }
    }

    private func recoverOverscrollIfNeeded(for scroll: UIScrollView, force: Bool) {
        guard case .bounded = topOverscrollPolicy,
              !scroll.isDragging, !scroll.isTracking, !scroll.isDecelerating else { return }
        let minY = -scroll.adjustedContentInset.top
        guard scroll.contentOffset.y < minY - 0.5 else {
            isReturningFromOverscroll = false
            return
        }
        guard force || !isReturningFromOverscroll else { return }
        isReturningFromOverscroll = true
        isApplyingClamp = true
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: minY), animated: true)
        isApplyingClamp = false
    }

    private func handleScrollUpdate(for scroll: UIScrollView) {
        guard !isApplyingClamp else { return }
        let minY = -scroll.adjustedContentInset.top
        let currentY = scroll.contentOffset.y
        defer { lastObservedOffsetY = scroll.contentOffset.y }

        if scroll.showsVerticalScrollIndicator {
            scroll.showsVerticalScrollIndicator = false
        }
        if scroll.showsHorizontalScrollIndicator {
            scroll.showsHorizontalScrollIndicator = false
        }
        if !scroll.bounces {
            scroll.bounces = true
        }
        if currentY >= minY - 0.5 || scroll.isDragging {
            isReturningFromOverscroll = false
        }
        if case .bounded(let maxDistance) = topOverscrollPolicy {
            let floorY = minY - max(0, maxDistance)
            if currentY < floorY - 0.5 {
                if scroll.isDragging {
                    var clamped = scroll.contentOffset
                    clamped.y = floorY
                    isApplyingClamp = true
                    scroll.setContentOffset(clamped, animated: false)
                    isApplyingClamp = false
                } else if !isReturningFromOverscroll || currentY < lastObservedOffsetY - 0.1 {
                    // 越界回弹或惯性触顶时不能只用 animated: false 截停，须接续回弹到顶部避免滞留留白。
                    isReturningFromOverscroll = true
                    var clamped = scroll.contentOffset
                    clamped.y = floorY
                    isApplyingClamp = true
                    scroll.setContentOffset(clamped, animated: false)
                    scroll.setContentOffset(CGPoint(x: clamped.x, y: minY), animated: true)
                    isApplyingClamp = false
                }
            }
        }
        guard let callback = onOffsetChange else { return }
        let offset = max(0, scroll.contentOffset.y - minY)
        if abs(offset - lastReportedOffset) >= 0.5 || (offset <= 0.5 && lastReportedOffset > 0.5) {
            lastReportedOffset = offset
            if isUpdatingLayout {
                Task { @MainActor in
                    callback(offset)
                }
            } else {
                callback(offset)
            }
        }
    }

    private func findOwningScrollView() -> UIScrollView? {
        guard let window else { return nil }
        let selfRect = convert(bounds, to: window)
        var current: UIView? = superview
        while let container = current {
            let matches = allScrollViews(in: container).filter { scroll in
                guard scroll.window === window, !scroll.bounds.isEmpty else { return false }
                let isVerticalCandidate = scroll.bounds.height > 120
                    || scroll.alwaysBounceVertical
                    || scroll.contentSize.height > scroll.bounds.height + 4
                guard isVerticalCandidate else { return false }
                // 根 ScrollView 可延伸到安全区，SwiftUI 背景仍按安全区内的尺寸布局。
                let candidates = [scroll.bounds, scroll.bounds.inset(by: scroll.safeAreaInsets)]
                return candidates.contains { rect in
                    let candidate = scroll.convert(rect, to: window)
                    return !candidate.isEmpty && abs(candidate.width - selfRect.width) <= 2
                        && selfRect.insetBy(dx: -2, dy: -2).contains(candidate)
                }
            }
            if let primary = matches.max(by: { $0.bounds.height < $1.bounds.height }) {
                return primary
            }
            current = container.superview
        }
        return nil
    }

    private func allScrollViews(in view: UIView) -> [UIScrollView] {
        let own = (view as? UIScrollView).map { [$0] } ?? []
        return own + view.subviews.flatMap { allScrollViews(in: $0) }
    }
}

private struct NeiroRefreshControlReader<Content: View>: UIViewRepresentable {
    // 内容变化也触发桥接更新，覆盖视口尺寸不变时的滚动视图挂载与替换。
    let content: Content

    func makeUIView(context: Context) -> QuietRefreshControlAnchor { QuietRefreshControlAnchor(frame: .zero) }
    // SwiftUI 更新先使布局失效；在原生视图完成挂载和尺寸分配后读取控件。
    func updateUIView(_ view: QuietRefreshControlAnchor, context: Context) { view.setNeedsLayout() }
    static func dismantleUIView(_ view: QuietRefreshControlAnchor, coordinator: ()) { view.stop() }
}

/// 只持有刷新控件的颜色覆盖，不改动其事件、刷新状态或所属滚动视图。
@MainActor
final class QuietRefreshControlBinding {
    private(set) weak var scrollView: UIScrollView?
    private weak var control: UIRefreshControl?
    private var originalTint: UIColor?

    func apply(to scrollView: UIScrollView?) {
        let next = scrollView?.refreshControl
        if control !== next {
            restore()
            control = next
            originalTint = next?.tintColor
        }
        self.scrollView = scrollView
        guard let control else { return }
        if control.tintColor?.isEqual(UIColor.clear) != true {
            originalTint = control.tintColor
            control.tintColor = .clear
        }
    }

    func restore() {
        if let control, control.tintColor?.isEqual(UIColor.clear) == true {
            control.tintColor = originalTint
        }
        control = nil
        scrollView = nil
        originalTint = nil
    }
}

/// 限定在所属页面内寻找与修饰器视口相符的滚动视图，避免影响邻近列表或系统模态。
@MainActor
final class QuietRefreshControlAnchor: UIView {
    private let binding = QuietRefreshControlBinding()
    private lazy var scrollLifecycle = QuietRefreshScrollLifecycleView { [weak self] in
        self?.setNeedsLayout()
    }
    private var isActive = true

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { detach() } else { setNeedsLayout() }
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        if superview == nil { detach() } else { setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        synchronize()
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        setNeedsLayout()
    }

    func synchronize() {
        guard isActive else { return }
        reconcile()
    }

    func stop() {
        isActive = false
        detach()
    }

    private func detach() {
        binding.restore()
        scrollLifecycle.removeFromSuperview()
    }

    private func reconcile() {
        guard window != nil, !bounds.isEmpty, let owner = owningViewController(),
              let ownerView = owner.viewIfLoaded, isDescendant(of: ownerView) else {
            binding.restore()
            return
        }
        if let scroll = binding.scrollView, scroll.isDescendant(of: ownerView), matchesViewport(scroll) {
            binding.apply(to: scroll)
            return
        }
        let scroll = resolveScrollView(in: ownerView)
        binding.apply(to: scroll)
        if let scroll {
            if scrollLifecycle.superview !== scroll { scroll.addSubview(scrollLifecycle) }
        } else {
            scrollLifecycle.removeFromSuperview()
        }
    }

    private func owningViewController() -> UIViewController? {
        var responder = next
        while let current = responder {
            if let controller = current as? UIViewController { return controller }
            responder = current.next
        }
        return nil
    }

    private func resolveScrollView(in ownerView: UIView) -> UIScrollView? {
        var ancestor = superview
        while let container = ancestor {
            let candidates = scrollViews(in: container).filter(matchesViewport)
            if let largest = candidates.max(by: { $0.bounds.height < $1.bounds.height }) {
                let equallyLarge = candidates.filter { abs($0.bounds.height - largest.bounds.height) < 1 }
                return equallyLarge.count == 1 ? largest : nil
            }
            if container === ownerView { break }
            ancestor = container.superview
        }
        return nil
    }

    private func matchesViewport(_ scroll: UIScrollView) -> Bool {
        guard let window, scroll.window === window, !scroll.bounds.isEmpty else { return false }
        let viewport = convert(bounds, to: window)
        // 根 ScrollView 可延伸到安全区，SwiftUI 背景仍按安全区内的尺寸布局。
        let candidates = [scroll.bounds, scroll.bounds.inset(by: scroll.safeAreaInsets)]
        return candidates.contains { bounds in
            let candidate = scroll.convert(bounds, to: window)
            return !candidate.isEmpty && abs(candidate.width - viewport.width) <= 1
                && viewport.insetBy(dx: -1, dy: -1).contains(candidate)
        }
    }

    private func scrollViews(in view: UIView) -> [UIScrollView] {
        let own = (view as? UIScrollView).map { [$0] } ?? []
        return own + view.subviews.flatMap { scrollViews(in: $0) }
    }
}

/// 绑定在原生 Sheet 内部：当内容超过半屏高度时依然锁定顶部越界回弹（保留底部弹性），防止滚动与下滑关闭抢手势。
private struct NeiroSheetScrollStabilizerReader: UIViewRepresentable {
    func makeUIView(context: Context) -> NeiroSheetScrollStabilizerAnchor {
        NeiroSheetScrollStabilizerAnchor()
    }

    func updateUIView(_ view: NeiroSheetScrollStabilizerAnchor, context: Context) {
        view.setNeedsLayout()
    }

    static func dismantleUIView(_ view: NeiroSheetScrollStabilizerAnchor, coordinator: ()) {
        view.stop()
    }
}

@MainActor
private final class NeiroSheetScrollStabilizerAnchor: UIView {
    private weak var scrollView: UIScrollView?
    private var offsetObservation: NSKeyValueObservation?
    private var isActive = true
    private lazy var scrollLifecycle = SheetStabilizerLifecycleView { [weak self] in
        self?.setNeedsLayout()
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { detach() } else { setNeedsLayout() }
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        if superview == nil { detach() } else { setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard isActive, window != nil, !bounds.isEmpty else { return }
        attachIfNeeded()
    }

    func stop() {
        isActive = false
        detach()
    }

    private func detach() {
        offsetObservation?.invalidate()
        offsetObservation = nil
        scrollLifecycle.removeFromSuperview()
        scrollView = nil
    }

    private func attachIfNeeded() {
        guard hasOwningSheetPresentation(),
              let target = findTargetScrollView() else {
            if scrollView != nil { detach() }
            return
        }
        if scrollView === target {
            updateBounce(for: target)
            return
        }
        detach()
        scrollView = target
        if scrollLifecycle.superview !== target {
            target.addSubview(scrollLifecycle)
        }
        updateBounce(for: target)
        offsetObservation = target.observe(\.contentOffset, options: [.initial, .new]) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, let scroll = self.scrollView else { return }
                self.updateBounce(for: scroll)
            }
        }
    }

    private func updateBounce(for scroll: UIScrollView) {
        guard scroll.refreshControl == nil,
              !scroll.subviews.contains(where: { $0 is QuietRefreshScrollLifecycleView }) else {
            detach()
            return
        }
        let minY = -scroll.adjustedContentInset.top
        let nearTop = scroll.contentOffset.y <= minY + 2
        let shouldBounce = !nearTop
        if scroll.bounces != shouldBounce {
            scroll.bounces = shouldBounce
        }
    }

    private func hasOwningSheetPresentation() -> Bool {
        var responder: UIResponder? = next
        while let current = responder {
            if let vc = current as? UIViewController, vc.sheetPresentationController != nil {
                return true
            }
            responder = current.next
        }
        return false
    }

    private func findTargetScrollView() -> UIScrollView? {
        guard let window else { return nil }
        let selfRect = convert(bounds, to: window)
        var current: UIView? = superview
        while let container = current {
            let matches = collectScrollViews(in: container).filter { scroll in
                guard scroll.window === window, !scroll.bounds.isEmpty,
                      scroll.refreshControl == nil,
                      !scroll.alwaysBounceHorizontal,
                      scroll.contentSize.width <= scroll.bounds.width + 2,
                      !scroll.subviews.contains(where: { $0 is QuietRefreshScrollLifecycleView }) else { return false }
                let isVerticalCandidate = scroll.bounds.height > 120
                    || scroll.alwaysBounceVertical
                    || scroll.contentSize.height > scroll.bounds.height + 4
                guard isVerticalCandidate else { return false }
                let candidates = [scroll.bounds, scroll.bounds.inset(by: scroll.safeAreaInsets)]
                return candidates.contains { rect in
                    let candidate = scroll.convert(rect, to: window)
                    return !candidate.isEmpty && abs(candidate.width - selfRect.width) <= 2
                        && selfRect.insetBy(dx: -2, dy: -2).contains(candidate)
                }
            }
            if let primary = matches.max(by: { $0.bounds.height < $1.bounds.height }) {
                return primary
            }
            current = container.superview
        }
        return nil
    }

    private func collectScrollViews(in view: UIView) -> [UIScrollView] {
        let own = (view as? UIScrollView).map { [$0] } ?? []
        return own + view.subviews.flatMap { collectScrollViews(in: $0) }
    }
}

@MainActor
private final class SheetStabilizerLifecycleView: UIView {
    private let onWindowChange: () -> Void

    init(onWindowChange: @escaping () -> Void) {
        self.onWindowChange = onWindowChange
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange()
    }
}

/// 已绑定滚动视图离窗后重新定位控件，覆盖同尺寸视图替换而锚点未重新布局的情况。
@MainActor
private final class QuietRefreshScrollLifecycleView: UIView {
    private let onWindowChange: () -> Void

    init(onWindowChange: @escaping () -> Void) {
        self.onWindowChange = onWindowChange
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange()
    }
}
