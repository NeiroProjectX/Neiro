import UIKit

/// 统一管理全屏视频与日常界面的屏幕方向许可：非全屏视频期默认锁定竖屏，仅在视频全屏会话中放开横竖屏并支持按视频比例旋转。
@MainActor
final class InterfaceOrientationController {
    static let shared = InterfaceOrientationController()

    private var activeVideoTokens: Set<UUID> = []
    private var preferredFullscreenMask: UIInterfaceOrientationMask = .landscape
    private var isTransitioningOrientation = false
    private var transitionFinishTask: Task<Void, Never>?

    var isFullscreenVideoActive: Bool { !activeVideoTokens.isEmpty }

    var isSceneCurrentlyLandscape: Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return activeScene?.effectiveGeometry.interfaceOrientation.isLandscape ?? false
    }

    var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        if UIDevice.current.userInterfaceIdiom == .pad {
            return .all
        }
        guard isFullscreenVideoActive else { return .portrait }
        if isTransitioningOrientation {
            // 旋转动画期间同时允许竖屏与横屏，避免切换掩码时先踢掉当前方向导致系统无动画硬切。
            return [.portrait, .landscapeLeft, .landscapeRight]
        }
        // 全屏稳定期按当前选定方向收敛掩码，避免横屏播放时同时声明 `.portrait` 与系统截屏预览窗方向冲突。
        return preferredFullscreenMask == .landscape ? [.landscapeLeft, .landscapeRight] : .portrait
    }

    func beginFullscreenVideo(token: UUID, preferredLandscape: Bool) {
        transitionFinishTask?.cancel()
        transitionFinishTask = nil
        isTransitioningOrientation = false
        activeVideoTokens.insert(token)
        preferredFullscreenMask = preferredLandscape ? .landscape : .portrait
        applyGeometryUpdate(mask: preferredFullscreenMask)
    }

    func setFullscreenOrientation(landscape: Bool) {
        guard isFullscreenVideoActive else { return }
        transitionFinishTask?.cancel()
        transitionFinishTask = nil
        isTransitioningOrientation = false
        preferredFullscreenMask = landscape ? .landscape : .portrait
        applyGeometryUpdate(mask: preferredFullscreenMask)
    }

    /// 两阶段平滑切换全屏横竖屏：先保留双向掩码再发起几何旋转请求，待真实转场完成后再收紧掩码。
    func requestSmoothFullscreenOrientation(landscape: Bool) {
        guard isFullscreenVideoActive else { return }
        guard UIDevice.current.userInterfaceIdiom != .pad else { return }
        transitionFinishTask?.cancel()
        preferredFullscreenMask = landscape ? .landscape : .portrait
        isTransitioningOrientation = true

        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            for window in scene.windows {
                notifyOrientationUpdate(from: window.rootViewController)
            }
            if scene.activationState == .foregroundActive || scenes.count == 1 {
                let targetMask: UIInterfaceOrientationMask = landscape ? .landscapeRight : .portrait
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: targetMask)) { _ in }
            }
        }

        // 兜底收尾：若系统判定无需旋转（viewWillTransition 未触发），超时后自动锁定目标方向掩码。
        transitionFinishTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(480))
            guard !Task.isCancelled else { return }
            self?.finishOrientationTransition()
        }
    }

    func finishOrientationTransition() {
        transitionFinishTask?.cancel()
        transitionFinishTask = nil
        guard isTransitioningOrientation else { return }
        isTransitioningOrientation = false
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            for window in scene.windows {
                notifyOrientationUpdate(from: window.rootViewController)
            }
        }
    }

    func endFullscreenVideo(token: UUID) {
        activeVideoTokens.remove(token)
        guard activeVideoTokens.isEmpty else { return }
        transitionFinishTask?.cancel()
        transitionFinishTask = nil
        isTransitioningOrientation = false
        preferredFullscreenMask = .portrait
        applyGeometryUpdate(mask: .portrait)
    }

    private func applyGeometryUpdate(mask: UIInterfaceOrientationMask) {
        guard UIDevice.current.userInterfaceIdiom != .pad else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            for window in scene.windows {
                notifyOrientationUpdate(from: window.rootViewController)
            }
            if scene.activationState == .foregroundActive || scenes.count == 1 {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
            }
        }
    }

    private func notifyOrientationUpdate(from controller: UIViewController?) {
        guard let controller else { return }
        controller.setNeedsUpdateOfSupportedInterfaceOrientations()
        notifyOrientationUpdate(from: controller.presentedViewController)
        for child in controller.children {
            notifyOrientationUpdate(from: child)
        }
    }
}
