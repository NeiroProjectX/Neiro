import SwiftUI
import UIKit

/// 全屏内容转场可让播放条继承同一个动画视图；普通 sheet 仍固定在呈现容器。
@MainActor
protocol WindowMiniPlayerTransitionContainer: AnyObject {
    var miniPlayerTransitionView: UIView? { get }
}

/// 每个窗口只有一条真实播放条；登记项只决定呈现归属，不保存音频状态。
@MainActor @Observable
final class WindowMiniPlayerOverlay {
    @ObservationIgnored private weak var window: UIWindow?
    @ObservationIgnored private var entries: [ObjectIdentifier: Entry] = [:]
    @ObservationIgnored private var active: Entry?
    @ObservationIgnored private var renderedRevision = -1
    @ObservationIgnored private var transitionIDs: Set<ObjectIdentifier> = []
    @ObservationIgnored private let bar = WindowMiniPlayerBar()
    @ObservationIgnored private var hostedContent: (UIView & UIContentView)?
    @ObservationIgnored private let player: AudioPlayerService
    @ObservationIgnored private let playbackAvailable: @MainActor () -> Bool
    @ObservationIgnored private var isRefreshing = false
    @ObservationIgnored private var sceneActive = true
    @ObservationIgnored private var wasHiddenForSplash = false

    init(player: AudioPlayerService? = nil, playbackAvailable: (@MainActor () -> Bool)? = nil) {
        let player = player ?? .shared
        self.player = player
        self.playbackAvailable = playbackAvailable ?? { player.currentTrack != nil }
        bar.accessibilityIdentifier = "window-mini-player-bar"
        NotificationCenter.default.addObserver(
            forName: AudioPlayerService.currentTrackChangedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refresh()
        }
    }

    var sourceFrame: CGRect? {
        guard let window, let root = window.rootViewController, bar.window === window, !bar.bounds.isEmpty else { return nil }
        let liveFrame = bar.convert(bar.bounds, to: window)
        let expected = Self.barFrame(in: window.bounds, safeArea: root.view.safeAreaInsets)
        // 横竖屏切换或弹窗收起过渡期若布局尚未刷新，自愈回当前窗口真实底栏坐标，避免下拉动画斜飞向旧位置。
        if abs(liveFrame.width - expected.width) > 2 || abs(liveFrame.midY - expected.midY) > 12 {
            DispatchQueue.main.async { [weak self] in self?.refresh() }
            return expected
        }
        return liveFrame
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        sceneActive = phase == .active
        refresh()
    }

    fileprivate final class Entry {
        weak var controller: WindowMiniPlayerRegistrationController?
        weak var owner: UIViewController?
        var coordinator: PlayerPresentationCoordinator
        var environment: Appearance
        var blocked: Bool
        var hiddenForSplash: Bool
        var canActivate: Bool
        var activate: (CGRect) -> Void
        var anchor: PlayerTransitionSourceAnchor?
        var onFrame: ((CGRect) -> Void)?
        var revision = 0
        init(controller: WindowMiniPlayerRegistrationController, coordinator: PlayerPresentationCoordinator,
             environment: EnvironmentValues, blocked: Bool, hiddenForSplash: Bool, canActivate: Bool,
             anchor: PlayerTransitionSourceAnchor?, onFrame: ((CGRect) -> Void)?, activate: @escaping (CGRect) -> Void) {
            self.controller = controller; self.coordinator = coordinator; self.environment = Appearance(environment)
            self.blocked = blocked; self.hiddenForSplash = hiddenForSplash; self.canActivate = canActivate; self.anchor = anchor
            self.onFrame = onFrame; self.activate = activate
        }
    }

    fileprivate struct Appearance: Equatable {
        let colorScheme: ColorScheme
        let dynamicTypeSize: DynamicTypeSize
        let locale: Locale
        let displayScale: CGFloat
        init(_ environment: EnvironmentValues) {
            colorScheme = environment.colorScheme; dynamicTypeSize = environment.dynamicTypeSize
            locale = environment.locale; displayScale = environment.displayScale
        }
    }

    fileprivate func update(_ controller: WindowMiniPlayerRegistrationController,
                            coordinator: PlayerPresentationCoordinator, environment: EnvironmentValues,
                            blocked: Bool, hiddenForSplash: Bool = false, canActivate: Bool, anchor: PlayerTransitionSourceAnchor?,
                            onFrame: ((CGRect) -> Void)?, activate: @escaping (CGRect) -> Void) {
        let id = ObjectIdentifier(controller)
        let appearance = Appearance(environment)
        let entry = entries[id] ?? Entry(controller: controller, coordinator: coordinator, environment: environment,
                                         blocked: blocked, hiddenForSplash: hiddenForSplash, canActivate: canActivate, anchor: anchor,
                                         onFrame: onFrame, activate: activate)
        let contentChanged = entry.coordinator !== coordinator || entry.environment != appearance
        entry.coordinator = coordinator; entry.environment = appearance; entry.blocked = blocked
        entry.hiddenForSplash = hiddenForSplash; entry.canActivate = canActivate
        entry.activate = activate; entry.anchor = anchor; entry.onFrame = onFrame
        // 生命周期和布局重算不重新配置玻璃内容，避免回前台时重建材质产生闪烁。
        if contentChanged { entry.revision += 1 }
        entries[id] = entry
        // 弹窗关闭过渡期推迟交接，等转场 completion 统一刷新，避免松手瞬间跨容器抢帧。
        guard !hasActiveDismissalTransition else { return }
        refresh()
    }

    private var hasActiveDismissalTransition: Bool {
        if !transitionIDs.isEmpty { return true }
        var current = window?.rootViewController?.presentedViewController
        while let modal = current {
            if Self.isModalDismissing(modal) { return true }
            current = modal.presentedViewController
        }
        return false
    }

    private static func isModalDismissing(_ modal: UIViewController) -> Bool {
        if modal.isBeingDismissed { return true }
        guard let coordinator = modal.transitionCoordinator else { return false }
        return coordinator.isInteractive || coordinator.viewController(forKey: .from) === modal
    }

    fileprivate func remove(_ controller: WindowMiniPlayerRegistrationController) {
        if let removed = entries.removeValue(forKey: ObjectIdentifier(controller)) {
            removed.anchor?.view = nil
            if active === removed { active = nil; renderedRevision = -1 }
        }
        refresh()
    }

    fileprivate func observeTransition(_ controller: UIViewController) {
        var candidates: [UIViewControllerTransitionCoordinator] = []
        if let ownTransition = controller.transitionCoordinator {
            candidates.append(ownTransition)
        }
        var current = window?.rootViewController?.presentedViewController
        while let modal = current {
            if let modalTransition = modal.transitionCoordinator {
                candidates.append(modalTransition)
            }
            current = modal.presentedViewController
        }
        guard let transition = candidates.first(where: { $0.isAnimated }) else {
            if !hasActiveDismissalTransition { refresh() }
            return
        }
        let dismissing = isControllerOrAncestorBeingDismissed(controller)
            || Self.isTransitionDismissingAncestor(of: controller, transition: transition)
            || hasActiveDismissalTransition
        let id = ObjectIdentifier(transition as AnyObject)
        guard transitionIDs.insert(id).inserted else {
            if !transition.isInteractive, !dismissing { refresh() }
            return
        }
        let registered = transition.animate(alongsideTransition: { [weak self] context in
            // 交互期及关闭动画首帧跳过刷新与跨容器搬移，待转场完成后再统一交接。
            if !context.isInteractive, !dismissing {
                self?.refresh()
            }
        }) { [weak self] context in
            guard let self else { return }
            self.transitionIDs.remove(id)
            if !context.isCancelled {
                self.refresh()
            }
            // 完成或取消后，等 UIKit 解绑旧呈现关系再核对一次，不依赖计时轮询。
            DispatchQueue.main.async { [weak self] in self?.refresh() }
        }
        if !registered { transitionIDs.remove(id) }
        if !transition.isInteractive, !dismissing {
            refresh()
        }
    }

    private static func isTransitionDismissingAncestor(
        of controller: UIViewController,
        transition: UIViewControllerTransitionCoordinator
    ) -> Bool {
        guard let fromVC = transition.viewController(forKey: .from) else { return false }
        var current: UIViewController? = controller
        while let c = current {
            if c === fromVC { return true }
            current = c.parent ?? c.presentingViewController
        }
        return false
    }

    private func isControllerOrAncestorBeingDismissed(_ controller: UIViewController) -> Bool {
        var current: UIViewController? = controller
        while let c = current {
            if c.isBeingDismissed { return true }
            current = c.parent
        }
        return false
    }

    fileprivate func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        entries = entries.filter { $0.value.controller != nil }
        if entries.isEmpty {
            clearHost()
            return
        }
        for entry in entries.values {
            guard let controller = entry.controller, var owner = controller.parent else {
                entry.owner = nil
                continue
            }
            while let parent = owner.parent { owner = parent }
            if let attachedWindow = controller.viewIfLoaded?.window {
                guard window == nil || window === attachedWindow else { entry.owner = nil; continue }
                window = attachedWindow
            }
            entry.owner = owner
        }
        guard let window, let root = window.rootViewController else { clearHost(); return }
        let hasTrack = playbackAvailable()
        guard hasTrack else {
            bar.isHidden = true
            return
        }
        var presentationChain = [root]
        while let presented = presentationChain.last?.presentedViewController {
            presentationChain.append(presented)
        }
        // fullScreen 会暂时移除 presenting view；归属由控制器呈现链决定，不能将离窗误作拆卸。
        // 按层级寻找最近登记页，也覆盖原生弹窗先出现、底层登记随后更新的情况。
        let selected = presentationChain.reversed().lazy.compactMap { owner in
            self.entries.values.first { $0.owner === owner }
        }.first
        guard let selected,
              let owner = selected.owner else { clearHost(); return }
        let ownsTopPresentation = owner === presentationChain.last
        let changedOwner = active !== selected
        active = selected
        let transitionContainer = owner.presentationController as? WindowMiniPlayerTransitionContainer
        let container = transitionContainer?.miniPlayerTransitionView
            ?? owner.presentationController?.containerView ?? window
        let windowFrame = Self.barFrame(in: window.bounds, safeArea: root.view.safeAreaInsets)
        let frame = container.convert(windowFrame, from: window)
        let changedContainer = bar.superview !== container
        let changedFrame = bar.frame != frame || changedContainer
        let coveringSubview = Self.directSubview(containing: presentationChain.last?.viewIfLoaded, in: container)
        // 交接可能发生在 UIKit 的动画闭包内，播放条几何不参加 sheet 的位移动画。
        UIView.performWithoutAnimation {
            if changedContainer {
                if !ownsTopPresentation, let coveringSubview {
                    container.insertSubview(bar, belowSubview: coveringSubview)
                } else {
                    container.addSubview(bar)
                }
            }
            if changedFrame { bar.frame = frame }
            // 后续未登记的原生 modal 仍位于整个当前呈现之上。
            if ownsTopPresentation, container.subviews.last !== bar { container.bringSubviewToFront(bar) }
        }
        let hideForSplash = selected.hiddenForSplash || entries.values.contains { $0.hiddenForSplash }
        if hideForSplash {
            // 开屏期间彻底隐藏窗口级播放条，结束后再淡出显露，避免压盖开屏视觉。
            wasHiddenForSplash = true
            bar.isHidden = true
            bar.alpha = 0
        } else {
            // 浮层只隔离交互，不能把底下的播放条从视觉或系统快照中撤掉。
            bar.isHidden = false
            if wasHiddenForSplash {
                wasHiddenForSplash = false
                let reduceMotion = UIAccessibility.isReduceMotionEnabled || selected.coordinator.reduceMotion
                if reduceMotion || bar.window == nil {
                    bar.alpha = 1
                } else {
                    UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                        self.bar.alpha = 1
                    }
                }
            } else {
                bar.alpha = 1
            }
        }
        bar.accessibilityElementsHidden = hideForSplash || !sceneActive || !ownsTopPresentation || selected.blocked || !selected.canActivate
        bar.canReceiveTouch = { [weak self, weak selected] in
            guard let self, let selected else { return false }
            return self.canUsePlaybackControls(selected)
        }
        for entry in entries.values { entry.anchor?.view = bar }
        if changedOwner || renderedRevision != selected.revision {
            renderedRevision = selected.revision
            let player = self.player
            let configuration = UIHostingConfiguration {
                WindowMiniPlayerContent(entry: selected, player: player, onActivate: { [weak self, weak selected] in
                    guard let self, let selected else { return }
                    self.refresh()
                    guard self.canActivate(selected), let frame = self.sourceFrame else { return }
                    selected.activate(frame)
                })
            }.margins(.all, 0)
            if let hostedContent { hostedContent.configuration = configuration }
            else {
                let content = configuration.makeContentView()
                content.frame = bar.bounds
                content.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                bar.addSubview(content)
                hostedContent = content
            }
            hostedContent?.overrideUserInterfaceStyle = selected.environment.colorScheme == .dark ? .dark : .light
        }
        if changedOwner || changedFrame, let frame = sourceFrame {
            let callback = selected.onFrame
            DispatchQueue.main.async { [weak self, weak selected] in
                guard let self, let selected, self.active === selected else { return }
                callback?(frame)
            }
        }
    }

    private func canActivate(_ entry: Entry) -> Bool {
        guard canUsePlaybackControls(entry), transitionIDs.isEmpty, entry.canActivate,
              let window,
              let owner = entry.owner, owner.viewIfLoaded?.window === window,
              !owner.isBeingDismissed, !owner.isBeingPresented else { return false }
        guard var top = window.rootViewController else { return false }
        while let presented = top.presentedViewController { top = presented }
        return top === owner
    }

    private func canUsePlaybackControls(_ entry: Entry) -> Bool {
        guard active === entry, sceneActive, !entry.blocked, !entry.hiddenForSplash, entry.coordinator.phase == .mini,
              playbackAvailable(), let controller = entry.controller,
              entries[ObjectIdentifier(controller)] === entry, let window,
              window.windowScene?.activationState == .foregroundActive else { return false }
        guard var top = window.rootViewController else { return false }
        while let presented = top.presentedViewController { top = presented }
        // 已登记 sheet 的交接期间播放/暂停仍使用同一音频服务，只有展开需等待归属稳定。
        return entries.values.contains { $0.owner === top && !$0.blocked && $0.controller?.viewIfLoaded?.window === window }
    }

    static func barFrame(in bounds: CGRect, safeArea: UIEdgeInsets) -> CGRect {
        CGRect(x: bounds.minX + safeArea.left + 10,
               y: bounds.maxY - safeArea.bottom - MiniPlayer.occupiedHeight,
               width: max(0, bounds.width - safeArea.left - safeArea.right - 20), height: MiniPlayer.visualHeight)
    }

    private static func directSubview(containing view: UIView?, in container: UIView) -> UIView? {
        var child = view
        while let current = child, current !== container {
            if current.superview === container { return current }
            child = current.superview
        }
        return nil
    }

    private func clearHost() {
        bar.removeFromSuperview()
        hostedContent?.removeFromSuperview()
        hostedContent = nil
        bar.canReceiveTouch = nil
        transitionIDs.removeAll()
        active = nil
        renderedRevision = -1
        window = nil
    }

    deinit {
        let bar = bar
        DispatchQueue.main.async { bar.removeFromSuperview() }
    }
}

private final class WindowMiniPlayerBar: UIView {
    var canReceiveTouch: (() -> Bool)?
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard bounds.contains(point), !isHidden, canReceiveTouch?() == true else { return nil }
        return super.hitTest(point, with: event)
    }
}

private struct WindowMiniPlayerContent: View {
    let entry: WindowMiniPlayerOverlay.Entry
    let player: AudioPlayerService
    let onActivate: () -> Void
    var body: some View {
        MiniPlayer(player: player, onActivate: onActivate)
            .modifier(MiniPlayerTransitionOpacity(cardProgress: entry.coordinator.cardProgress,
                                                  horizontalProgress: entry.coordinator.horizontalProgress))
            .environment(entry.coordinator)
            .environment(\.colorScheme, entry.environment.colorScheme)
            .environment(\.dynamicTypeSize, entry.environment.dynamicTypeSize)
            .environment(\.locale, entry.environment.locale)
            .environment(\.displayScale, entry.environment.displayScale)
            .accessibilityHidden(entry.coordinator.phase != .mini)
    }
}

struct WindowMiniPlayerRegistration: UIViewControllerRepresentable {
    let overlay: WindowMiniPlayerOverlay
    let coordinator: PlayerPresentationCoordinator
    var blocked = false
    var canActivate = true
    var anchor: PlayerTransitionSourceAnchor? = nil
    var onFrame: ((CGRect) -> Void)? = nil
    let onActivate: (CGRect) -> Void
    func makeUIViewController(context: Context) -> WindowMiniPlayerRegistrationController {
        let controller = WindowMiniPlayerRegistrationController()
        controller.overlay = overlay
        updateUIViewController(controller, context: context)
        return controller
    }
    func updateUIViewController(_ controller: WindowMiniPlayerRegistrationController, context: Context) {
        overlay.update(controller, coordinator: coordinator, environment: context.environment,
                       blocked: blocked, hiddenForSplash: context.environment.isLaunchSplashActive,
                       canActivate: canActivate, anchor: anchor, onFrame: onFrame, activate: onActivate)
    }
    static func dismantleUIViewController(_ controller: WindowMiniPlayerRegistrationController, coordinator: ()) {
        controller.overlay?.remove(controller)
    }
}

final class WindowMiniPlayerRegistrationController: UIViewController {
    weak var overlay: WindowMiniPlayerOverlay?
    override func loadView() {
        let marker = MiniPlayerRegistrationView()
        marker.onWindowChange = { [weak self] in
            guard let self else { return }
            self.overlay?.observeTransition(self)
            // 祖先宿主先离窗再解绑父控制器，后代不会再次收到 didMove(toParent:)。
            if self.viewIfLoaded?.window == nil {
                let overlay = self.overlay
                DispatchQueue.main.async { [weak overlay] in overlay?.refresh() }
            }
        }
        view = marker; view.backgroundColor = .clear; view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
    }
    override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); overlay?.observeTransition(self) }
    override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); overlay?.refresh() }
    override func viewWillDisappear(_ animated: Bool) { super.viewWillDisappear(animated); overlay?.observeTransition(self) }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        overlay?.refresh()
        let overlay = overlay
        // 非动画关闭也等 UIKit 完成 presentedViewController 的解绑，再核对归属。
        DispatchQueue.main.async { [weak overlay] in overlay?.refresh() }
    }
    private var isAnyAncestorOrPresentedDismissing: Bool {
        var owner = parent
        while let next = owner?.parent { owner = next }
        var current: UIViewController? = self
        while let c = current {
            if c.isBeingDismissed { return true }
            if let transition = c.transitionCoordinator,
               transition.isInteractive || transition.viewController(forKey: .from) === c {
                return true
            }
            current = c.parent ?? c.presentingViewController
        }
        var presented = owner?.presentedViewController
        while let modal = presented {
            if modal.isBeingDismissed { return true }
            if let transition = modal.transitionCoordinator,
               transition.isInteractive || transition.viewController(forKey: .from) === modal {
                return true
            }
            presented = modal.presentedViewController
        }
        return false
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            self?.overlay?.refresh()
            DispatchQueue.main.async { [weak self] in self?.overlay?.refresh() }
        }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        guard !isAnyAncestorOrPresentedDismissing else { return }
        overlay?.refresh()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // 本页、祖先或上方弹窗关闭过渡期跳过布局刷新，但挂接上层转场完成监听以确保解绑后必刷新。
        if isAnyAncestorOrPresentedDismissing {
            overlay?.observeTransition(self)
            return
        }
        overlay?.refresh()
    }
    override func didMove(toParent parent: UIViewController?) { super.didMove(toParent: parent); overlay?.refresh() }
}

private final class MiniPlayerRegistrationView: UIView {
    var onWindowChange: (() -> Void)?
    override func didMoveToWindow() { super.didMoveToWindow(); onWindowChange?() }
}
