import SwiftUI
import UIKit

/// 按可见高度分配面板滚动区域，保持输入控件所属的 hosting controller 和父视图不变以保留焦点。
@MainActor
final class FittingPanelSectionsController: UIViewController {
    private enum ScrollMode: Equatable { case natural, content, wholePanel }

    private struct Geometry: Equatable {
        let width: CGFloat
        let headerHeight: CGFloat
        let contentHeight: CGFloat
        let footerHeight: CGFloat
        let innerHeight: CGFloat
        let viewportHeight: CGFloat
        let mode: ScrollMode

        var size: CGSize { CGSize(width: width, height: viewportHeight) }
        var totalHeight: CGFloat { headerHeight + innerHeight + footerHeight }
    }

    private let outerScroll = UIScrollView()
    private let innerScroll = UIScrollView()
    private let headerHost = UIHostingController(rootView: AnyView(EmptyView()))
    private let contentHost = UIHostingController(rootView: AnyView(EmptyView()))
    private let footerHost = UIHostingController(rootView: AnyView(EmptyView()))
    private var targetWidth: CGFloat = 0
    private var maximumHeight: CGFloat = .infinity
    private var maximumContentHeight: CGFloat = .infinity
    private var lastGeometry: Geometry?
    private var isInstalling = false
    private var isUpdating = false
    private var isMeasuring = false
    private var isLayingOut = false

    override func loadView() {
        isInstalling = true
        defer { isInstalling = false }
        let container = PanelIntrinsicView()
        container.backgroundColor = .clear
        view = container
        configure(outerScroll)
        configure(innerScroll)
        container.addSubview(outerScroll)
        outerScroll.addSubview(innerScroll)
        install(headerHost, in: outerScroll)
        install(contentHost, in: innerScroll)
        install(footerHost, in: outerScroll)
    }

    func update(width: CGFloat, maximumHeight: CGFloat, maximumContentHeight: CGFloat,
                header: AnyView, content: AnyView, footer: AnyView) {
        isUpdating = true
        targetWidth = max(0, width)
        self.maximumHeight = max(0, maximumHeight)
        self.maximumContentHeight = max(0, maximumContentHeight)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        UIView.performWithoutAnimation {
            headerHost.rootView = header
            contentHost.rootView = content
            footerHost.rootView = footer
        }
        CATransaction.commit()
        loadViewIfNeeded()
        isUpdating = false
        invalidateContentSize()
    }

    func fittingSize(for proposedWidth: CGFloat?) -> CGSize {
        let width = proposedWidth.flatMap { $0.isFinite ? max(0, min(targetWidth, $0)) : nil } ?? targetWidth
        let measured = measure(width: width)
        (viewIfLoaded as? PanelIntrinsicView)?.measuredSize = measured.size
        return measured.size
    }

    override func preferredContentSizeDidChange(forChildContentContainer container: any UIContentContainer) {
        super.preferredContentSizeDidChange(forChildContentContainer: container)
        invalidateContentSize()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !isLayingOut, view.bounds.width > 0 else { return }
        isLayingOut = true
        defer { isLayingOut = false }
        let geometry = measure(width: view.bounds.width)
        let shouldRevealFocus = lastGeometry.map { $0 != geometry } ?? true

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        UIView.performWithoutAnimation {
            outerScroll.frame = view.bounds
            headerHost.view.frame = CGRect(x: 0, y: 0, width: geometry.width, height: geometry.headerHeight)
            innerScroll.frame = CGRect(x: 0, y: geometry.headerHeight,
                                       width: geometry.width, height: geometry.innerHeight)
            contentHost.view.frame = CGRect(x: 0, y: 0, width: geometry.width, height: geometry.contentHeight)
            footerHost.view.frame = CGRect(x: 0, y: geometry.headerHeight + geometry.innerHeight,
                                          width: geometry.width, height: geometry.footerHeight)
            innerScroll.contentSize = CGSize(width: geometry.width, height: geometry.contentHeight)
            outerScroll.contentSize = CGSize(width: geometry.width, height: geometry.totalHeight)
            innerScroll.isScrollEnabled = geometry.mode == .content
            outerScroll.isScrollEnabled = geometry.mode == .wholePanel
            headerHost.view.layoutIfNeeded()
            contentHost.view.layoutIfNeeded()
            footerHost.view.layoutIfNeeded()
            clampOffset(innerScroll)
            clampOffset(outerScroll)
        }
        CATransaction.commit()
        lastGeometry = geometry
        if shouldRevealFocus { revealExistingFirstResponder() }
    }

    private func configure(_ scroll: UIScrollView) {
        scroll.backgroundColor = .clear
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.alwaysBounceVertical = false
        scroll.alwaysBounceHorizontal = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.keyboardDismissMode = .none
        scroll.isDirectionalLockEnabled = true
    }

    private func install(_ host: UIHostingController<AnyView>, in parent: UIView) {
        addChild(host)
        host.sizingOptions = [.intrinsicContentSize, .preferredContentSize]
        // 外部宿主已扣除安全区和键盘遮挡，子 hosting 不再重复调整。
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        parent.addSubview(host.view)
        host.didMove(toParent: self)
    }

    private func measure(width: CGFloat) -> Geometry {
        guard width.isFinite, width > 0 else {
            return Geometry(width: 0, headerHeight: 0, contentHeight: 0, footerHeight: 0,
                            innerHeight: 0, viewportHeight: 0, mode: .natural)
        }
        isMeasuring = true
        defer { isMeasuring = false }
        let proposal = CGSize(width: width, height: .greatestFiniteMagnitude)
        let header = ceil(headerHost.sizeThatFits(in: proposal).height)
        let content = ceil(contentHost.sizeThatFits(in: proposal).height)
        let footer = ceil(footerHost.sizeThatFits(in: proposal).height)
        let chrome = header + footer
        let minimumContent = min(content, 44)
        if chrome + minimumContent > maximumHeight {
            return Geometry(width: width, headerHeight: header, contentHeight: content, footerHeight: footer,
                            innerHeight: content, viewportHeight: maximumHeight, mode: .wholePanel)
        }
        let innerHeight = min(content, max(minimumContent, min(maximumContentHeight, maximumHeight - chrome)))
        return Geometry(width: width, headerHeight: header, contentHeight: content, footerHeight: footer,
                        innerHeight: innerHeight, viewportHeight: chrome + innerHeight,
                        mode: innerHeight < content ? .content : .natural)
    }

    private func invalidateContentSize() {
        guard isViewLoaded, !isInstalling, !isUpdating, !isMeasuring, !isLayingOut,
              let container = view as? PanelIntrinsicView else { return }
        let size = measure(width: targetWidth).size
        if container.measuredSize != size {
            container.measuredSize = size
            container.invalidateIntrinsicContentSize()
        }
        container.setNeedsLayout()
    }

    private func clampOffset(_ scroll: UIScrollView) {
        let limit = max(0, scroll.contentSize.height - scroll.bounds.height)
        let offset = CGPoint(x: 0, y: min(max(0, scroll.contentOffset.y), limit))
        if scroll.contentOffset != offset { scroll.setContentOffset(offset, animated: false) }
    }

    private func revealExistingFirstResponder() {
        guard let responder = firstResponder(in: view) else { return }
        let scroll: UIScrollView
        if outerScroll.isScrollEnabled { scroll = outerScroll }
        else if innerScroll.isScrollEnabled, responder.isDescendant(of: contentHost.view) { scroll = innerScroll }
        else { return }
        let target: CGRect
        if let input = responder as? any UITextInput, let selection = input.selectedTextRange {
            let caret = input.caretRect(for: selection.end)
            target = caret.isEmpty ? responder.bounds : caret.insetBy(dx: -4, dy: -4)
        } else {
            target = responder.bounds
        }
        scroll.scrollRectToVisible(responder.convert(target, to: scroll), animated: false)
    }

    private func firstResponder(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view }
        for child in view.subviews {
            if let responder = firstResponder(in: child) { return responder }
        }
        return nil
    }
}

/// 将同步测得的面板尺寸提供给外层 SwiftUI 布局。
private final class PanelIntrinsicView: UIView {
    var measuredSize: CGSize = .zero
    override var intrinsicContentSize: CGSize { measuredSize }
}
