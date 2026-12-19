import SwiftUI
import UIKit

enum NeiroMenuPresentationStyle: Equatable {
    case anchored
    case text
    case work
}

/// 从原始来源视图读取锚点，菜单内容只在自有透明呈现层中绘制。
struct NeiroAnchoredMenuPresenter<Content: View>: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    var preview: AnyView? = nil
    var presentationStyle = NeiroMenuPresentationStyle.anchored
    var appearance = NeiroMenuAppearance.standard
    var sizePolicy = NeiroMenuSizePolicy.default
    var initialScrollID: String? = nil
    @ViewBuilder let content: Content

    func makeUIViewController(context: Context) -> NeiroMenuSourceController {
        let controller = NeiroMenuSourceController()
        updateUIViewController(controller, context: context)
        return controller
    }

    func updateUIViewController(_ controller: NeiroMenuSourceController, context: Context) {
        controller.update(requested: isPresented, content: AnyView(content), preview: preview,
                          presentationStyle: presentationStyle,
                          appearance: appearance,
                          sizePolicy: sizePolicy,
                          initialScrollID: initialScrollID,
                          environment: context.environment) { value in
            if isPresented != value { isPresented = value }
        }
    }

    static func dismantleUIViewController(_ controller: NeiroMenuSourceController, coordinator: ()) {
        controller.detachSource()
    }
}

/// 在当前呈现页上显示锚定菜单，并用同一代次校验关闭与动作交付。
@MainActor
final class NeiroMenuSourceController: UIViewController {
    private var requested = false
    private var content = AnyView(EmptyView())
    private var preview: AnyView?
    private var presentationStyle = NeiroMenuPresentationStyle.anchored
    private var appearance = NeiroMenuAppearance.standard
    private var sizePolicy = NeiroMenuSizePolicy.default
    private var initialScrollID: String?
    private var environment = EnvironmentValues()
    private var setPresented: ((Bool) -> Void)?
    private var presentation = NeiroMenuPresentationState()
    private var isPreparingMenu = false
    private lazy var contextFeedback = UIImpactFeedbackGenerator(style: .medium)
    private(set) var menuController: NeiroAnchoredMenuController?

    override func loadView() {
        view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
    }

    func update(requested: Bool, content: AnyView, preview: AnyView?, presentationStyle: NeiroMenuPresentationStyle = .anchored,
                appearance: NeiroMenuAppearance = .standard,
                sizePolicy: NeiroMenuSizePolicy = .default,
                initialScrollID: String? = nil,
                environment: EnvironmentValues,
                setPresented: @escaping (Bool) -> Void) {
        self.requested = requested
        self.content = content
        self.preview = preview
        self.presentationStyle = presentationStyle
        self.appearance = appearance
        self.sizePolicy = sizePolicy
        self.initialScrollID = initialScrollID
        self.environment = environment
        self.setPresented = setPresented
        guard environment.isEnabled else { invalidateMenu(); return }
        if requested {
            if presentation.isDismissing {
                self.requested = false
                synchronizeBinding(false)
            } else if let menuController {
                menuController.update(content: content, preview: preview, appearance: appearance,
                                      sizePolicy: sizePolicy, initialScrollID: initialScrollID,
                                      environment: environment)
            } else {
                presentIfReady()
            }
        } else {
            dismissMenu(generation: presentation.generation)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        presentIfReady()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let menuController, presentation.isPresented {
            menuController.view.setNeedsLayout()
        } else {
            presentIfReady()
        }
    }

    private func sourcePage() -> UIViewController? {
        guard var page = parent else { return nil }
        while let ancestor = page.parent { page = ancestor }
        guard let window = viewIfLoaded?.window, page.viewIfLoaded?.window === window else { return nil }
        return page
    }

    private func presentIfReady() {
        guard requested, environment.isEnabled, menuController == nil, !presentation.isDismissing, !isPreparingMenu,
              let source = viewIfLoaded, !source.bounds.isEmpty, let window = source.window, let page = sourcePage(),
              !page.isBeingPresented else { return }
        guard page.presentedViewController == nil else {
            requested = false
            synchronizeBinding(false)
            return
        }
        if presentationStyle != .anchored, sourceIsScrolling(source) {
            requested = false
            synchronizeBinding(false)
            return
        }
        isPreparingMenu = true
        defer { isPreparingMenu = false }
        #if DEBUG
        let preparationStarted = CACurrentMediaTime()
        #endif
        let pageFrames: [UIImage]
        do {
            pageFrames = presentationStyle == .work && !environment.accessibilityReduceTransparency
                ? try WorkMenuPageBackdrop.captureFrames(window: window) : []
        } catch {
            reportBackdropFailure(error, page: page)
            return
        }
        guard requested, environment.isEnabled, source.window === window, page.presentedViewController == nil else { return }
        guard presentation.present() else { return }
        let generation = presentation.generation
        let menu = NeiroAnchoredMenuController(source: source, generation: generation, presentationStyle: presentationStyle)
        menu.setPageBackdrop(pageFrames, window: window)
        menu.update(content: content, preview: preview, appearance: appearance,
                    sizePolicy: sizePolicy, initialScrollID: initialScrollID,
                    environment: environment)
        menu.onAction = { [weak self] action in self?.dismissMenu(generation: generation, action: action) }
        menu.onCancel = { [weak self] in self?.dismissMenu(generation: generation) }
        menu.onDisappear = { [weak self, weak menu] in
            guard let self, let menu, self.menuController === menu,
                  !self.presentation.isDismissing else { return }
            self.presentation.invalidate()
            self.finishDismissal(menu)
        }
        menuController = menu
        menu.view.isUserInteractionEnabled = false
        if presentationStyle == .text, InteractionPreferences.isHapticFeedbackEnabled() {
            contextFeedback.impactOccurred(intensity: 0.75)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(applicationDidEnterBackground),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
        #if DEBUG
        NSLog("Neiro menu preparation before present: %.1f ms", (CACurrentMediaTime() - preparationStarted) * 1000)
        #endif
        page.present(menu, animated: presentationStyle != .anchored || !environment.accessibilityReduceMotion) { [weak self] in
            guard let self else { menu.dismiss(animated: false); return }
            guard self.menuController === menu, self.presentation.generation == generation else {
                menu.dismiss(animated: false) { [weak self] in self?.finishDismissal(menu) }
                return
            }
            if self.presentation.isDismissing {
                self.performDismissal(menu, animated: false)
            } else {
                menu.view.isUserInteractionEnabled = true
            }
        }
    }

    private func reportBackdropFailure(_ error: Error, page: UIViewController) {
        requested = false
        presentation.invalidate()
        synchronizeBinding(false)
        NSLog("Work menu page capture failed: %@", error.localizedDescription)
        DispatchQueue.main.async { [weak page] in
            guard let page, page.viewIfLoaded?.window != nil, page.presentedViewController == nil else { return }
            let alert = UIAlertController(
                title: "无法打开作品菜单",
                message: NetworkErrorText.message(for: error, fallback: "操作失败，请稍后重试"),
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "好", style: .default))
            page.present(alert, animated: true)
        }
    }

    private func sourceIsScrolling(_ source: UIView) -> Bool {
        var ancestor = source.superview
        while let current = ancestor {
            if let scroll = current as? UIScrollView, scroll.isDragging || scroll.isDecelerating { return true }
            ancestor = current.superview
        }
        return false
    }

    private func dismissMenu(generation: UInt64, action: (() -> Void)? = nil) {
        guard let menu = menuController, menu.generation == generation else { return }
        if action != nil, !menu.view.isUserInteractionEnabled { return }
        guard presentation.dismiss(generation: generation, action: action) else { return }
        requested = false
        synchronizeBinding(false)
        performDismissal(menu, animated: presentationStyle != .anchored || !environment.accessibilityReduceMotion)
    }

    private func performDismissal(_ menu: NeiroAnchoredMenuController, animated: Bool) {
        menu.view.isUserInteractionEnabled = false
        guard !menu.isBeingPresented, !menu.isBeingDismissed else { return }
        menu.dismiss(animated: animated) { [weak self] in self?.finishDismissal(menu) }
    }

    func invalidateMenu() {
        requested = false
        presentation.invalidate()
        synchronizeBinding(false)
        guard let menu = menuController else { return }
        menu.view.isUserInteractionEnabled = false
        if menu.isBeingPresented {
            menu.view.isHidden = true
        } else {
            performDismissal(menu, animated: false)
        }
    }

    func detachSource() {
        // 复用来源可能共享 Binding；拆卸后的旧控制器不能再关闭替代来源的菜单。
        setPresented = nil
        invalidateMenu()
    }

    private func finishDismissal(_ menu: NeiroAnchoredMenuController) {
        guard menuController === menu else { return }
        requested = false
        menuController = nil
        NotificationCenter.default.removeObserver(self, name: UIApplication.didEnterBackgroundNotification, object: nil)
        let completion = presentation.complete(generation: menu.generation, cancelled: false)
        synchronizeBinding(false)
        guard let action = completion?.action else { return }
        let generation = presentation.generation
        // 无动画退出也先交付 Binding 关闭；动作可立即重开菜单，不能被较晚的 false 覆盖。
        DispatchQueue.main.async { [weak self] in
            guard let self, self.presentation.generation == generation,
                  self.viewIfLoaded?.window != nil, self.environment.isEnabled,
                  UIApplication.shared.applicationState != .background else { return }
            action()
        }
    }

    private func synchronizeBinding(_ value: Bool) {
        guard setPresented != nil else { return }
        let generation = presentation.generation
        // UIKit 的拆卸和转场回调也可能发生在 SwiftUI 更新内，所有回写都延后并校验所属代次。
        DispatchQueue.main.async { [weak self] in
            guard let self, self.presentation.generation == generation else { return }
            self.setPresented?(value)
        }
    }

    @objc private func applicationDidEnterBackground() { invalidateMenu() }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil { detachSource() }
    }
}

/// 只在可用空间内定位菜单，不使用系统 popover 的边框或箭头。
struct NeiroAnchoredMenuPlacement {
    let anchor: CGRect
    let bounds: CGRect
    private let gap: CGFloat = 2

    private var above: CGFloat { max(0, min(anchor.minY, bounds.maxY) - bounds.minY - gap) }
    private var below: CGFloat { max(0, bounds.maxY - max(anchor.maxY, bounds.minY) - gap) }
    var maximumHeight: CGFloat { max(above, below) >= 44 ? max(above, below) : bounds.height }

    func frame(for size: CGSize) -> CGRect {
        let width = min(size.width, bounds.width)
        let height = min(size.height, bounds.height)
        let x = min(max(anchor.midX - width / 2, bounds.minX), bounds.maxX - width)
        let desiredY: CGFloat
        if height <= below { desiredY = max(anchor.maxY, bounds.minY) + gap }
        else if height <= above { desiredY = min(anchor.minY, bounds.maxY) - gap - height }
        else { desiredY = anchor.midY - height / 2 }
        let y = min(max(desiredY, bounds.minY), bounds.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// 锚定菜单在来源元素下方的重叠边距，使菜单顶部轻微覆盖触发元素底边缘。
    private var anchoredOverlap: CGFloat { -6 }
    /// 翻到上方时的间距：同样留一点重叠。
    private var flipOverlap: CGFloat { 2 }

    func anchoredFrame(for size: CGSize) -> CGRect {
        let width = min(size.width, bounds.width)
        // 先挡住"高度超过可用区"的情况：不挡的话下面的居中兜底会被钳制到顶边。
        let height = min(size.height, max(0, bounds.height - 2 * gap - 2 * abs(anchoredOverlap)))
        let x = min(max(anchor.midX - width / 2, bounds.minX), bounds.maxX - width)
        let desiredY: CGFloat
        if height <= below {
            // 略微盖住来源下边缘：这才是"贴着触发处"的观感。
            desiredY = max(anchor.maxY, bounds.minY) + anchoredOverlap
        } else if height <= above {
            desiredY = min(anchor.minY, bounds.maxY) + flipOverlap - height
        } else {
            // 上下均不足以容纳时以来源中心对齐：`anchor.midY` 位于可用区内，避免钳制后偏离触发元素过远。
            desiredY = anchor.midY - height / 2
        }
        let y = min(max(desiredY, bounds.minY), max(bounds.minY, bounds.maxY - height))
        return CGRect(x: x, y: y, width: width, height: height)
    }

    func contextFrames(preview: CGSize, menu: CGSize,
                       alignsTrailing: Bool = false) -> (preview: CGRect, menu: CGRect) {
        let gap: CGFloat = 8
        let width = max(preview.width, menu.width)
        let height = preview.height + gap + menu.height
        let desiredCenter = alignsTrailing ? anchor.midX + (preview.width - width) / 2 : anchor.midX
        let centerX = min(max(desiredCenter, bounds.minX + width / 2), bounds.maxX - width / 2)
        let right = centerX + width / 2
        let top = min(max(anchor.midY - preview.height / 2, bounds.minY), bounds.maxY - height)
        return (
            CGRect(x: alignsTrailing ? right - preview.width : centerX - preview.width / 2,
                   y: top, width: preview.width, height: preview.height),
            CGRect(x: alignsTrailing ? right - menu.width : centerX - menu.width / 2,
                   y: top + preview.height + gap, width: menu.width, height: menu.height)
        )
    }
}

/// 共用呈现层，作品模糊来源页、文字轻微压暗，内部触摸保留给按钮和滚动。
@MainActor
final class NeiroAnchoredMenuController: UIViewController, UIGestureRecognizerDelegate,
                                         UIViewControllerTransitioningDelegate, WorkMenuTransitionProviding {
    let generation: UInt64
    private weak var source: UIView?
    private let presentationStyle: NeiroMenuPresentationStyle
    private lazy var backdrop = WorkMenuBackdropView()
    private let menuHost = UIHostingController(rootView: AnyView(EmptyView()))
    private let previewHost = UIHostingController(rootView: AnyView(EmptyView()))
    private var content = AnyView(EmptyView())
    private var preview: AnyView?
    private var appearance = NeiroMenuAppearance.standard
    private var sizePolicy = NeiroMenuSizePolicy.default
    private var initialScrollID: String?
    private var environment = EnvironmentValues()
    private var menuLimits: CGSize?
    private var previewLimits: CGSize?
    private var isLayingOut = false
    private var isTransitionInProgress = false
    private var backdropWindowSize: CGSize?
    private var hasConfiguredEnvironment = false
    private(set) var transitionSourceImage: UIImage?
    private var sourceCaptureFrame: CGRect?
    private weak var sourceCaptureWindow: UIWindow?
    var onAction: ((@escaping () -> Void) -> Void)?
    var onCancel: (() -> Void)?
    var onDisappear: (() -> Void)?

    var menuContentView: UIView { menuHost.view }
    var menuFrame: CGRect { menuHost.view.frame }
    var previewFrame: CGRect? { preview == nil ? nil : previewHost.view.frame }

    init(source: UIView, generation: UInt64, presentationStyle: NeiroMenuPresentationStyle = .anchored) {
        self.source = source
        self.generation = generation
        self.presentationStyle = presentationStyle
        super.init(nibName: nil, bundle: nil)
        if presentationStyle != .anchored {
            modalPresentationStyle = .custom
            transitioningDelegate = self
        } else {
            modalPresentationStyle = .overFullScreen
            modalTransitionStyle = .crossDissolve
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = UIView()
        view.backgroundColor = .clear
        view.accessibilityViewIsModal = true
        view.keyboardLayoutGuide.followsUndockedKeyboard = true
        if presentationStyle != .anchored {
            backdrop.isUserInteractionEnabled = false
            backdrop.accessibilityElementsHidden = true
            backdrop.configure(reduceTransparency: environment.accessibilityReduceTransparency, style: presentationStyle)
            view.addSubview(backdrop)
        }
        install(menuHost)
        install(previewHost)
        let outsideTap = UITapGestureRecognizer(target: self, action: #selector(outsideTapped))
        outsideTap.cancelsTouchesInView = false
        outsideTap.delegate = self
        view.addGestureRecognizer(outsideTap)
    }

    private func install(_ host: UIHostingController<AnyView>) {
        addChild(host)
        host.safeAreaRegions = []
        host.sizingOptions = [.intrinsicContentSize, .preferredContentSize]
        host.view.backgroundColor = .clear
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }

    func update(content: AnyView, preview: AnyView?, appearance: NeiroMenuAppearance = .standard,
                sizePolicy: NeiroMenuSizePolicy = .default,
                initialScrollID: String? = nil,
                environment: EnvironmentValues) {
        if hasConfiguredEnvironment, presentationStyle == .work, backdrop.pageImage != nil,
           self.environment.colorScheme != environment.colorScheme {
            // 采样属于打开菜单时的主题，不能把旧页面图与新主题面板混合显示。
            onCancel?()
            return
        }
        self.content = content
        self.preview = preview
        self.appearance = appearance
        self.sizePolicy = sizePolicy
        self.initialScrollID = initialScrollID
        self.environment = environment
        hasConfiguredEnvironment = true
        menuLimits = nil
        previewLimits = nil
        overrideUserInterfaceStyle = environment.colorScheme == .dark ? .dark : .light
        if presentationStyle != .anchored, isViewLoaded {
            backdrop.configure(reduceTransparency: environment.accessibilityReduceTransparency, style: presentationStyle)
        }
        if isViewLoaded { view.setNeedsLayout() }
    }

    var transitionSourceView: UIView? {
        guard let source else { return nil }
        if let captured = sourceCaptureFrame {
            guard let window = sourceCaptureWindow, source.window === window else { return nil }
            let current = source.convert(source.bounds, to: window)
            let pixel = 1 / max(window.traitCollection.displayScale, 1)
            guard abs(current.width - captured.width) <= pixel,
                  abs(current.height - captured.height) <= pixel else { return nil }
        }
        return source
    }

    var transitionArtworkViews: (source: UIView, preview: UIView)? {
        guard transitionSourceView != nil,
              let artwork = environment.workMenuArtworkTransition,
              let source = artwork.source, let preview = artwork.preview else { return nil }
        return (source, preview)
    }

    func setPageBackdrop(_ frames: [UIImage], window: UIWindow) {
        backdropWindowSize = frames.isEmpty ? nil : window.bounds.size
        backdrop.setPageFrames(frames, window: window)
        sourceCaptureWindow = window
        sourceCaptureFrame = source.flatMap { source in
            guard source.window === window else { return nil }
            return source.convert(source.bounds, to: window)
        }
        transitionSourceImage = sourceCaptureFrame.flatMap { backdrop.sourceImage(in: $0) }
    }

    func setTransitionInProgress(_ inProgress: Bool) {
        isTransitionInProgress = inProgress
        if !inProgress { view.setNeedsLayout() }
    }

    var transitionSurfaces: WorkMenuTransitionSurfaces? {
        guard presentationStyle != .anchored, isViewLoaded else { return nil }
        return WorkMenuTransitionSurfaces(preview: previewHost.view, menu: menuHost.view, backdrop: backdrop)
    }

    func presentationController(forPresented presented: UIViewController, presenting: UIViewController?,
                                source: UIViewController) -> UIPresentationController? {
        WorkMenuPresentationController(presentedViewController: presented, presenting: presenting)
    }

    func animationController(forPresented presented: UIViewController, presenting: UIViewController,
                             source: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        WorkMenuAnimator(presenting: true, reduceMotion: environment.accessibilityReduceMotion)
    }

    func animationController(forDismissed dismissed: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        WorkMenuAnimator(presenting: false, reduceMotion: environment.accessibilityReduceMotion)
    }

    override func preferredContentSizeDidChange(forChildContentContainer container: any UIContentContainer) {
        super.preferredContentSizeDidChange(forChildContentContainer: container)
        if !isLayingOut { view.setNeedsLayout() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if presentationStyle != .anchored { backdrop.frame = view.bounds }
        guard !isLayingOut, !isTransitionInProgress, view.window != nil else { return }
        guard let source, source.window != nil else { onCancel?(); return }
        if let backdropWindowSize, source.window?.bounds.size != backdropWindowSize {
            // 旋转或窗口调整后旧采样不再对应当前页面，关闭而非拉伸过期背景。
            onCancel?()
            return
        }
        isLayingOut = true
        defer { isLayingOut = false }
        var available = view.bounds.inset(by: view.safeAreaInsets)
        let keyboard = view.keyboardLayoutGuide.layoutFrame
        if available.intersects(keyboard), keyboard.height > 0 {
            available.size.height = max(0, min(available.maxY, keyboard.minY) - available.minY)
        }
        available = available.insetBy(dx: 12, dy: 12)
        guard !available.isNull, !available.isInfinite,
              available.width >= 44, available.height >= 44 else {
            menuHost.view.frame = .zero
            previewHost.view.frame = .zero
            onCancel?()
            return
        }
        let anchor = source.convert(source.bounds, to: view)
        let placement = NeiroAnchoredMenuPlacement(anchor: anchor, bounds: available)
        let baseMaxHeight = presentationStyle != .anchored && preview != nil ? available.height : placement.maximumHeight
        let maximumHeight = presentationStyle == .anchored
            ? sizePolicy.resolveMaximumHeight(available: available.size, placementMaxHeight: baseMaxHeight)
            : baseMaxHeight
        let reservedPreview = preview == nil ? 0 : min(96, maximumHeight / 3) + 8
        let menuWidth: CGFloat
        switch presentationStyle {
        case .work:
            menuWidth = min(320, available.width)
        case .anchored:
            menuWidth = sizePolicy.resolveMaximumWidth(available: available.size)
        case .text:
            menuWidth = available.width
        }
        let limits = CGSize(width: menuWidth, height: max(44, maximumHeight - reservedPreview))
        if menuLimits != limits {
            menuLimits = limits
            menuHost.rootView = AnyView(NeiroCompactMenuContent(maximumWidth: limits.width, maximumHeight: limits.height,
                                                              minimumWidth: presentationStyle == .work ? NeiroMenuMetrics.workMinimumWidth
                                                                                                       : NeiroMenuMetrics.minimumWidth,
                                                              verticalPadding: appearance == .compactActions ? 0 : 6,
                                                              initialScrollID: initialScrollID) {
                content
            }
            .modifier(NeiroMenuContainerSurface())
            .environment(\.neiroMenuAppearance, appearance)
            .environment(\.neiroMenuAction) { [weak self] action in self?.onAction?(action) }
            .environment(\.self, environment))
        }
        let menuSize = menuHost.sizeThatFits(in: limits)
        var previewSize = CGSize.zero
        previewHost.view.isHidden = preview == nil
        if let preview {
            let limits = CGSize(width: min(320, available.width),
                                height: max(0, maximumHeight - menuSize.height - 8))
            if previewLimits != limits {
                previewLimits = limits
                previewHost.rootView = AnyView(NeiroMenuPreviewViewport(maximumSize: limits, content: preview)
                    .neiroGlassSurface(cornerRadius: presentationStyle == .work ? NativePanelMetrics.cardCornerRadius
                                                                               : NativePanelMetrics.menuCornerRadius,
                                       interactive: false)
                    .environment(\.self, environment))
            }
            previewSize = previewHost.sizeThatFits(in: limits)
        }
        if presentationStyle != .anchored, previewSize.height > 0 {
            let frames = placement.contextFrames(preview: previewSize, menu: menuSize,
                                                  alignsTrailing: presentationStyle == .work)
            previewHost.view.frame = frames.preview
            menuHost.view.frame = frames.menu
        } else {
            let spacing: CGFloat = previewSize.height > 0 ? 8 : 0
            // 锚定菜单（无预览）走"贴着来源"的布局，不居中到来源——
            // 居中会让高菜单的顶边跑出几十点，看起来离触发行很远。
            let group = previewSize.height > 0
                ? placement.frame(for: CGSize(width: max(menuSize.width, previewSize.width),
                                              height: menuSize.height + spacing))
                : placement.anchoredFrame(for: CGSize(width: menuSize.width, height: menuSize.height))
            previewHost.view.frame = CGRect(x: group.maxX - previewSize.width, y: group.minY,
                                            width: previewSize.width, height: previewSize.height)
            menuHost.view.frame = CGRect(x: group.maxX - menuSize.width, y: group.minY + previewSize.height + spacing,
                                        width: menuSize.width, height: menuSize.height)
        }
        menuHost.view.layoutIfNeeded()
        previewHost.view.layoutIfNeeded()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        let point = touch.location(in: view)
        return !menuFrame.contains(point) && !(previewFrame?.contains(point) ?? false)
    }

    @objc private func outsideTapped(_ recognizer: UITapGestureRecognizer) {
        if recognizer.state == .ended { onCancel?() }
    }

    override func accessibilityPerformEscape() -> Bool { onCancel?(); return true }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        onDisappear?()
    }
}

/// 文件名等只读预览自然展开，空间不足时保留完整内容的滚动入口。
private struct NeiroMenuPreviewViewport: View {
    let maximumSize: CGSize
    let content: AnyView
    var body: some View {
        FittingViewportLayout(maximumWidth: maximumSize.width, maximumHeight: maximumSize.height) {
            ViewThatFits(in: .vertical) {
                content.fixedSize(horizontal: false, vertical: true)
                ScrollView { content }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize)
            }
        }
    }
}
