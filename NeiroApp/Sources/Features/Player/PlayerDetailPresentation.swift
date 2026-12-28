import SwiftUI
import UIKit

/// 详情的呈现身份与作品快照，防止同一作品的旧关闭回调清空新请求。
struct PlayerDetailRequest: Identifiable {
    let id = UUID()
    let work: Work
    let artwork: PlayerDetailArtworkSnapshot?
    let originRoute: APIOriginRoute?

    init(work: Work, artwork: PlayerDetailArtworkSnapshot? = nil, originRoute: APIOriginRoute? = nil) {
        self.work = work
        self.artwork = artwork
        self.originRoute = originRoute
    }
}

private struct PlayerOriginRouteKey: EnvironmentKey {
    static let defaultValue: APIOriginRoute? = nil
}

extension EnvironmentValues {
    var playerOriginRoute: APIOriginRoute? {
        get { self[PlayerOriginRouteKey.self] }
        set { self[PlayerOriginRouteKey.self] = newValue }
    }
}

/// 将 SwiftUI 内容的关闭许可传给 UIKit，避免拖动浮层时关闭底下详情。
struct PlayerDetailInteractiveDismissAllowedKey: PreferenceKey {
    static var defaultValue: Bool { true }
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value && nextValue() }
}

/// 将详情请求交给 UIKit 独占转场，关闭完成后回写 SwiftUI 绑定。
struct PlayerDetailPresentation<Content: View>: UIViewControllerRepresentable {
    @Binding var request: PlayerDetailRequest?
    let reduceMotion: Bool
    let onDismiss: () -> Void
    @ViewBuilder let content: (Work) -> Content

    func makeUIViewController(context: Context) -> PlayerDetailPresenter {
        let presenter = PlayerDetailPresenter()
        updateUIViewController(presenter, context: context)
        return presenter
    }

    func updateUIViewController(_ presenter: PlayerDetailPresenter, context: Context) {
        presenter.update(request: request, reduceMotion: reduceMotion, colorScheme: context.environment.colorScheme,
                         content: { AnyView(content($0)) }) { id in
            if let request {
                guard request.id == id else { return }
                self.request = nil
            }
            onDismiss()
        }
    }

    static func dismantleUIViewController(_ presenter: PlayerDetailPresenter, coordinator: ()) {
        presenter.tearDown()
    }
}

/// 保留来源页面；转场中的详情请求在完成或取消后处理。
@MainActor
final class PlayerDetailPresenter: UIViewController, UIViewControllerTransitioningDelegate, UIGestureRecognizerDelegate {
    enum Phase { case idle, presenting, shown, dismissing }
    private(set) var phase = Phase.idle
    private(set) var detail: PlayerDetailHostingController?
    private(set) var interaction: UIPercentDrivenInteractiveTransition?
    private var requestedDetail: PlayerDetailRequest?
    private var makeContent: (Work) -> AnyView = { _ in AnyView(EmptyView()) }
    private var onDismiss: (UUID) -> Void = { _ in }
    private var reduceMotion = false
    private var interfaceStyle = UIUserInterfaceStyle.unspecified
    private var isTornDown = false
    private var deferredReconcileTask: Task<Void, Never>?
    private var deferredReconcileRequestID: UUID?

    override func loadView() {
        view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
    }

    /// 已显示详情保留原作品快照。
    func update(request: PlayerDetailRequest?, reduceMotion: Bool, colorScheme: ColorScheme? = nil,
                content: @escaping (Work) -> AnyView,
                onDismiss: @escaping (UUID) -> Void) {
        requestedDetail = request
        self.reduceMotion = reduceMotion
        interfaceStyle = colorScheme.map { $0 == .dark ? UIUserInterfaceStyle.dark : .light } ?? .unspecified
        makeContent = content
        self.onDismiss = onDismiss
        if let detail {
            detail.overrideUserInterfaceStyle = interfaceStyle
            detail.updateContent(content(detail.work))
        }
        reconcile()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        reconcile()
    }

    private func reconcile() {
        guard !isTornDown else { return }
        if phase == .shown, let detail, requestedDetail?.id != detail.request.id {
            detail.dismiss(animated: true)
            return
        }
        guard phase == .idle, let request = requestedDetail else {
            deferredReconcileTask?.cancel()
            deferredReconcileTask = nil
            deferredReconcileRequestID = nil
            return
        }
        guard let owner = presentationOwner(), owner.presentedViewController == nil else {
            scheduleDeferredReconcile(for: request.id)
            return
        }
        deferredReconcileTask?.cancel()
        deferredReconcileTask = nil
        deferredReconcileRequestID = nil
        let detail = PlayerDetailHostingController(request: request, rootView: makeContent(request.work))
        // UIKit 背景与 SwiftUI 内容沿用同一来源外观。
        detail.overrideUserInterfaceStyle = interfaceStyle
        detail.modalPresentationStyle = .custom
        detail.transitioningDelegate = self
        detail.onDismissCompletion = { [weak self, weak detail] completed in
            guard let self, let detail else { return }
            self.dismissalFinished(detail, completed: completed)
        }
        installDismissGestures(on: detail)
        self.detail = detail
        phase = .presenting
        owner.present(detail, animated: true)
    }

    /// 宿主页正有其他模态面板退出或尚未就绪时短暂延迟重试，若仍被阻塞则释放请求避免双击详情永久卡死。
    private func scheduleDeferredReconcile(for requestID: UUID) {
        if let existing = deferredReconcileTask, !existing.isCancelled, deferredReconcileRequestID == requestID {
            return
        }
        deferredReconcileTask?.cancel()
        deferredReconcileRequestID = requestID
        deferredReconcileTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self else { return }
            if self.deferredReconcileRequestID == requestID {
                self.deferredReconcileTask = nil
                self.deferredReconcileRequestID = nil
            }
            guard !Task.isCancelled, !self.isTornDown else { return }
            guard self.phase == .idle, self.requestedDetail?.id == requestID else { return }
            if let owner = self.presentationOwner(), owner.presentedViewController == nil {
                self.reconcile()
            } else {
                self.requestedDetail = nil
                self.onDismiss(requestID)
            }
        }
    }

    private func presentationOwner() -> UIViewController? {
        guard let window = viewIfLoaded?.window, var owner = parent else { return nil }
        while let ancestor = owner.parent { owner = ancestor }
        guard owner.viewIfLoaded?.window === window else { return nil }
        return owner
    }

    func presentationController(forPresented presented: UIViewController, presenting: UIViewController?,
                                source: UIViewController) -> UIPresentationController? {
        PlayerDetailPresentationController(presentedViewController: presented, presenting: presenting)
    }

    func animationController(forPresented presented: UIViewController, presenting: UIViewController,
                             source: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        // 转场短暂保活呈现器：来源在展开期间拆卸时，仍须完成随后关闭。
        PlayerDetailAnimator(presenting: true, reduceMotion: reduceMotion) { completed in
            guard self.phase == .presenting else { return }
            if completed {
                self.phase = .shown
                if self.isTornDown { self.dismissForTeardown() }
                else { self.reconcile() }
            } else if let detail = self.detail {
                self.dismissalFinished(detail, completed: true)
            }
        }
    }

    func animationController(forDismissed dismissed: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        guard let detail = dismissed as? PlayerDetailHostingController else { return nil }
        phase = .dismissing
        return PlayerDetailAnimator(presenting: false, reduceMotion: reduceMotion) { [weak detail] completed in
            guard let detail else { return }
            self.dismissalFinished(detail, completed: completed)
        }
    }

    func interactionControllerForDismissal(using animator: any UIViewControllerAnimatedTransitioning)
        -> (any UIViewControllerInteractiveTransitioning)? { interaction }

    /// 仅当前详情可结束请求；交互取消后仍须处理转场期间到达的更新。
    private func dismissalFinished(_ dismissed: PlayerDetailHostingController, completed: Bool) {
        guard detail === dismissed else { return }
        interaction = nil
        guard completed else {
            phase = .shown
            if isTornDown { dismissForTeardown() }
            else { reconcile() }
            return
        }
        let id = dismissed.request.id
        detail = nil
        phase = .idle
        if requestedDetail?.id == id { requestedDetail = nil }
        onDismiss(id)
        reconcile()
    }

    /// 来源拆卸时先收束在途转场，再关闭详情；最终释放由转场回调完成。
    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        deferredReconcileTask?.cancel()
        deferredReconcileTask = nil
        requestedDetail = nil
        interaction?.cancel()
        interaction = nil
        if phase == .shown { dismissForTeardown() }
    }

    private func dismissForTeardown() {
        guard let detail else { return }
        detail.presentingViewController?.dismiss(animated: false) { [weak self, weak detail] in
            guard let self, let detail else { return }
            self.dismissalFinished(detail, completed: true)
        }
    }

    private func installDismissGestures(on detail: PlayerDetailHostingController) {
        let edge = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
        edge.edges = .left
        edge.delegate = self
        detail.view.addGestureRecognizer(edge)
        detail.dismissEdge = edge
        let header = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
        header.delegate = self
        header.require(toFail: edge)
        detail.view.addGestureRecognizer(header)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard canBeginInteractiveDismissal(), let detail,
              let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
        let velocity = pan.velocity(in: detail.view)
        if pan is UIScreenEdgePanGestureRecognizer { return velocity.x > abs(velocity.y) }
        return velocity.y > abs(velocity.x)
            && Self.canStartVerticalDismissal(at: pan.location(in: detail.view), in: detail.view)
    }

    /// 只接管顶部竖向滚动或页头下拉；横向滚动与表单控件保持原行为。
    static func canStartVerticalDismissal(at point: CGPoint, in root: UIView) -> Bool {
        var candidate = root.hitTest(point, with: nil)
        var foundScroll = false
        while let view = candidate {
            if view is UIControl { return false }
            if let scroll = view as? UIScrollView {
                if scroll.alwaysBounceHorizontal || scroll.contentSize.width > scroll.bounds.width + 1 { return false }
                guard scroll.contentOffset.y <= -scroll.adjustedContentInset.top + 1 else { return false }
                foundScroll = true
            }
            if view === root { break }
            candidate = view.superview
        }
        return foundScroll || point.y <= root.safeAreaInsets.top + TransparentHeaderStyle.detail.slotHeight
    }

    /// 根详情且没有子呈现、浮层或输入焦点时，才允许手势关闭。
    func canBeginInteractiveDismissal() -> Bool {
        guard phase == .shown, let detail, detail.presentedViewController == nil,
              detail.allowsInteractiveDismissal else { return false }
        return !hasPushedPage(detail) && !hasFirstResponder(detail.view)
    }

    private func hasPushedPage(_ controller: UIViewController) -> Bool {
        if let navigation = controller as? UINavigationController, navigation.viewControllers.count > 1 { return true }
        return controller.children.contains { hasPushedPage($0) }
    }

    private func hasFirstResponder(_ view: UIView) -> Bool {
        view.isFirstResponder || view.subviews.contains { hasFirstResponder($0) }
    }

    @discardableResult
    func beginInteractiveDismissal() -> UIPercentDrivenInteractiveTransition? {
        guard canBeginInteractiveDismissal(), let detail else { return nil }
        let driver = UIPercentDrivenInteractiveTransition()
        driver.completionCurve = .easeOut
        interaction = driver
        detail.dismiss(animated: true)
        return driver
    }

    @objc private func handleDismissPan(_ pan: UIPanGestureRecognizer) {
        guard let detail else { return }
        let horizontal = pan is UIScreenEdgePanGestureRecognizer
        let translation = pan.translation(in: detail.view)
        let velocity = pan.velocity(in: detail.view)
        let distance = horizontal ? translation.x : translation.y
        let extent = horizontal ? detail.view.bounds.width : detail.view.bounds.height
        let progress = min(1, max(0, distance / max(1, extent)))
        switch pan.state {
        case .began:
            beginInteractiveDismissal()
        case .changed:
            interaction?.update(progress)
        case .ended:
            if progress > 0.25 || (horizontal ? velocity.x : velocity.y) > 600 {
                interaction?.finish()
            } else {
                interaction?.cancel()
            }
        case .cancelled, .failed:
            interaction?.cancel()
        default: break
        }
    }
}

/// 承载不可变详情快照，桥接关闭许可与原生导航手势。
@MainActor
final class PlayerDetailHostingController: UIHostingController<AnyView> {
    let request: PlayerDetailRequest
    var work: Work { request.work }
    var onDismissCompletion: ((Bool) -> Void)?
    weak var dismissEdge: UIScreenEdgePanGestureRecognizer?
    private(set) var allowsInteractiveDismissal = true

    init(request: PlayerDetailRequest, rootView: AnyView) {
        self.request = request
        super.init(rootView: AnyView(EmptyView()))
        updateContent(rootView)
    }

    @MainActor required dynamic init?(coder aDecoder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func updateContent(_ content: AnyView) {
        rootView = AnyView(content
            .environment(\.playerDetailArtwork, request.artwork)
            .environment(\.playerOriginRoute, request.originRoute)
            .onPreferenceChange(PlayerDetailInteractiveDismissAllowedKey.self) { [weak self] allowed in
                Task { @MainActor in self?.allowsInteractiveDismissal = allowed }
            })
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let dismissEdge { prioritizeDismissalAtRoot(in: self, edge: dismissEdge) }
    }

    private func prioritizeDismissalAtRoot(in controller: UIViewController, edge: UIScreenEdgePanGestureRecognizer) {
        if let navigation = controller as? UINavigationController {
            // 根页优先渐隐关闭；深层页面拒绝此手势后，仍由原生 pop 接管。
            navigation.interactivePopGestureRecognizer?.require(toFail: edge)
        }
        controller.children.forEach { prioritizeDismissalAtRoot(in: $0, edge: edge) }
    }

    override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
        super.dismiss(animated: flag) { [weak self] in
            // 动画与取消只由 animationEnded 收束，避免迟到回调重置下一次关闭。
            if !flag, let self { self.onDismissCompletion?(self.presentingViewController == nil) }
            completion?()
        }
    }
}

/// 全屏覆盖详情但保留来源视图，使交互取消能够恢复原上下文。
private final class PlayerDetailPresentationController: UIPresentationController, WindowMiniPlayerTransitionContainer {
    // 与详情共用动画视图，渐入、渐出和交互取消均由同一个 UIKit 动画驱动。
    var miniPlayerTransitionView: UIView? { presentedView }
    override var shouldRemovePresentersView: Bool { false }
    override var frameOfPresentedViewInContainerView: CGRect { containerView?.bounds ?? .zero }
    override func containerViewWillLayoutSubviews() {
        super.containerViewWillLayoutSubviews()
        presentedView?.frame = frameOfPresentedViewInContainerView
    }
}

/// 封面先行交接，详情随后渐入；返回支持交互渐隐。
@MainActor
final class PlayerDetailAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    let presenting: Bool
    private let reduceMotion: Bool
    private let completion: (Bool) -> Void
    private var animator: UIViewPropertyAnimator?

    init(presenting: Bool, reduceMotion: Bool, completion: @escaping (Bool) -> Void) {
        self.presenting = presenting
        self.reduceMotion = reduceMotion
        self.completion = completion
    }

    func transitionDuration(using transitionContext: (any UIViewControllerContextTransitioning)?) -> TimeInterval {
        reduceMotion ? 0.2 : (presenting ? 0.46 : 0.38)
    }

    func animateTransition(using context: any UIViewControllerContextTransitioning) {
        interruptibleAnimator(using: context).startAnimation()
    }

    func interruptibleAnimator(using context: any UIViewControllerContextTransitioning) -> any UIViewImplicitlyAnimating {
        if let animator { return animator }
        let animator = UIViewPropertyAnimator(duration: transitionDuration(using: context), curve: .easeInOut)
        self.animator = animator
        let key: UITransitionContextViewControllerKey = presenting ? .to : .from
        let viewKey: UITransitionContextViewKey = presenting ? .to : .from
        guard let controller = context.viewController(forKey: key), let movingView = context.view(forKey: viewKey) else {
            animator.addCompletion { _ in context.completeTransition(false) }
            return animator
        }
        if presenting {
            movingView.frame = context.finalFrame(for: controller)
            movingView.alpha = 0
            context.containerView.addSubview(movingView)
            movingView.setNeedsLayout()
            movingView.layoutIfNeeded()
        }

        let bridge = presenting && !reduceMotion
            ? makeArtworkBridge(controller: controller, container: context.containerView) : nil
        if let bridge {
            animator.addAnimations {
                bridge.imageView.frame = bridge.targetFrame
                bridge.imageView.layer.cornerRadius = bridge.destination.cornerRadius
                bridge.imageView.backgroundColor = bridge.destination.view?.backgroundColor
            }
        }
        animator.addAnimations({
            movingView.alpha = self.presenting ? 1 : 0
        }, delayFactor: bridge == nil ? 0 : 0.28)
        animator.addCompletion { _ in
            let completed = !context.transitionWasCancelled
            bridge?.restore()
            if !completed { movingView.alpha = self.presenting ? 0 : 1 }
            context.completeTransition(completed)
        }
        return animator
    }

    private func makeArtworkBridge(controller: UIViewController, container: UIView) -> PlayerDetailArtworkBridge? {
        guard let detail = controller as? PlayerDetailHostingController,
              let artwork = detail.request.artwork, artwork.workID == detail.work.id,
              let source = artwork.source, source.workID == artwork.workID, source.url == artwork.url,
              let sourceView = source.view, let destinationView = artwork.destination.view,
              sourceView.window === container.window, destinationView.window === container.window,
              sourceView.window != nil else { return nil }
        let sourceFrame = sourceView.convert(sourceView.bounds, to: container)
        let targetFrame = destinationView.convert(destinationView.bounds, to: container)
        guard PlayerDetailArtworkEndpoint.isUsable(sourceFrame),
              PlayerDetailArtworkEndpoint.isUsable(targetFrame) else { return nil }
        let bridge = PlayerDetailArtworkBridge(artwork: artwork, source: source, targetFrame: targetFrame)
        bridge.imageView.frame = sourceFrame
        container.addSubview(bridge.imageView)
        sourceView.alpha = 0
        destinationView.alpha = 0
        return bridge
    }

    func animationEnded(_ transitionCompleted: Bool) {
        animator = nil
        completion(transitionCompleted)
    }
}

/// 临时图像独占封面绘制，完成或取消时同步归还两个宿主。
@MainActor
private final class PlayerDetailArtworkBridge {
    let imageView: UIImageView
    let destination: PlayerDetailArtworkEndpoint
    let targetFrame: CGRect
    private weak var sourceView: UIView?
    private weak var destinationView: UIView?
    private let sourceAlpha: CGFloat
    private let destinationAlpha: CGFloat

    init(artwork: PlayerDetailArtworkSnapshot, source: PlayerDetailArtworkEndpoint, targetFrame: CGRect) {
        imageView = UIImageView(image: artwork.image)
        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        imageView.layer.cornerRadius = source.cornerRadius
        imageView.layer.cornerCurve = .continuous
        imageView.backgroundColor = source.view?.backgroundColor
        imageView.isUserInteractionEnabled = false
        imageView.isAccessibilityElement = false
        destination = artwork.destination
        self.targetFrame = targetFrame
        sourceView = source.view
        destinationView = destination.view
        sourceAlpha = source.view?.alpha ?? 1
        destinationAlpha = destination.view?.alpha ?? 1
    }

    func restore() {
        sourceView?.alpha = sourceAlpha
        destinationView?.alpha = destinationAlpha
        imageView.removeFromSuperview()
    }
}
