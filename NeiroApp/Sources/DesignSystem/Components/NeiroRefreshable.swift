import SwiftUI
import UIKit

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
