import SwiftUI

/// 仅管理当前模态上方的播放器，不持有或改写父页面的呈现与导航状态。
@Observable
@MainActor
final class ModalPlayerPresentation {
    let coordinator = PlayerPresentationCoordinator()
    private(set) var isPresented = false
    private(set) var isDismissing = false
    private(set) var childPresented = false
    private(set) var openingSourceWindowFrame: CGRect?
    private(set) var latestReturnWindowFrame: CGRect?
    private(set) var isWaitingForSourceFrame = false
    private var hasStartedPresentation = false
    private var usesOpeningFrame = false
    private let sourceFrameProvider: () -> CGRect?

    init(sourceFrameProvider: @escaping () -> CGRect? = { nil }) {
        self.sourceFrameProvider = sourceFrameProvider
    }

    var sourceWindowFrame: CGRect? {
        guard let openingSourceWindowFrame else { return nil }
        if usesOpeningFrame && coordinator.phase == .expanding { return openingSourceWindowFrame }
        if let frame = sourceFrameProvider(), PlayerTransitionGeometry.isValid(frame) { return frame }
        // 来源暂时离开窗口时保留最后一次实测位置，重新挂载后继续接收布局更新。
        return latestReturnWindowFrame
    }

    var transitionSource: PlayerTransitionGeometry.Source {
        !hasStartedPresentation || (usesOpeningFrame && coordinator.phase == .expanding)
            ? .opening(sourceWindowFrame) : .returning(sourceWindowFrame)
    }

    func present(hasCurrentTrack: Bool, sourceFrame: CGRect?) {
        guard hasCurrentTrack, !isPresented, !isDismissing else { return }
        guard let sourceFrame, PlayerTransitionGeometry.isValid(sourceFrame) else {
            isWaitingForSourceFrame = true
            return
        }
        isWaitingForSourceFrame = false
        openingSourceWindowFrame = sourceFrame
        latestReturnWindowFrame = sourceFrame
        setPresented(true)
    }

    func sourceDidLayout(_ frame: CGRect, hasCurrentTrack: Bool) {
        guard PlayerTransitionGeometry.isValid(frame) else { return }
        if latestReturnWindowFrame != frame { latestReturnWindowFrame = frame }
        guard isWaitingForSourceFrame else { return }
        present(hasCurrentTrack: hasCurrentTrack, sourceFrame: frame)
    }

    func cancelPendingActivation() {
        isWaitingForSourceFrame = false
    }

    func coverDidAppear(hasCurrentTrack: Bool) {
        guard isPresented, !isDismissing else { return }
        guard hasCurrentTrack else {
            playbackStopped()
            return
        }
        if !hasStartedPresentation {
            openingSourceWindowFrame = sourceWindowFrame
            usesOpeningFrame = true
        }
        hasStartedPresentation = true
        coordinator.expand()
    }

    func playerPhaseChanged() {
        if coordinator.phase != .expanding { usesOpeningFrame = false }
        guard coordinator.phase == .mini else { return }
        dismissCover()
    }

    func playbackStopped() {
        cancelPendingActivation()
        coordinator.resetAfterPlaybackStopped()
        dismissCover()
    }

    func playbackBecameAvailable() {
        guard isPresented, isDismissing, childPresented else { return }
        isDismissing = false
        usesOpeningFrame = false
        coordinator.expand()
    }

    func setChildPresented(_ presented: Bool) {
        childPresented = presented
        if !presented, coordinator.phase == .mini { dismissCover() }
    }

    func dismissCover() {
        // 上方仍有作品详情时保留宿主，避免停止播放连带销毁浏览上下文。
        guard isPresented else { return }
        isDismissing = true
        guard !childPresented else { return }
        setPresented(false)
    }

    func coverDidDismiss() {
        coordinator.resetAfterPlaybackStopped()
        isPresented = false
        isDismissing = false
        childPresented = false
        openingSourceWindowFrame = nil
        latestReturnWindowFrame = nil
        hasStartedPresentation = false
        usesOpeningFrame = false
        isWaitingForSourceFrame = false
    }

    private func setPresented(_ presented: Bool) {
        // 系统覆盖层只负责层级，开合动画沿用播放器卡片转场。
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { isPresented = presented }
    }
}
