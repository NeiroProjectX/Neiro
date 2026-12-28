import SwiftUI

/// 播放器、歌词与转场期的互斥触摸和无障碍前景。
enum PlayerActiveSurface: Equatable {
    case none, player, lyrics
}

/// 播放器与歌词的呈现状态；歌词关闭后先回播放器，再回迷你态。
enum PlayerPresentationPhase: Equatable {
    case mini
    case expanding
    case expanded
    case lyricsPresenting
    case lyricsFullscreen
    case lyricsDismissing
    case dismissingVertical
    case dismissingHorizontal
}

/// 在单次竖向手势中保留首次确定的激活或阻断结果。
enum PlayerVerticalDragOwner: Equatable {
    case idle
    case active
    case blocked
}

/// 按首次越过死区的方向裁定竖向拖动，防止中途改变手势归属。
enum PlayerVerticalDragDirectionLock {
    static let deadZone: CGFloat = 12

    static func resolve(owner: PlayerVerticalDragOwner,
                        translationWidth: CGFloat,
                        translationHeight: CGFloat) -> PlayerVerticalDragOwner {
        guard owner == .idle else { return owner }
        guard max(abs(translationWidth), abs(translationHeight)) >= deadZone else { return .idle }
        guard translationHeight > 0, abs(translationHeight) > abs(translationWidth) else {
            return .blocked
        }
        return .active
    }
}

/// 下滑关闭的死区与实际、预测位移阈值，单位均为点。
enum PlayerVerticalDragMetrics {
    static let deadZone: CGFloat = PlayerVerticalDragDirectionLock.deadZone
    static let dismissThreshold: CGFloat = 90
    static let predictedDismissThreshold: CGFloat = 140

    static func effectiveDisplacement(_ displacement: CGFloat) -> CGFloat {
        max(0, displacement - deadZone)
    }
}

/// 歌词呈现与关闭使用的动画曲线。
enum PlayerLyricsAnimationCurve: Equatable {
    case spring
    case easeInOut
}

/// 根据减少动态效果设置选择歌词转场曲线与时长。
struct PlayerLyricsAnimationPlan: Equatable {
    let curve: PlayerLyricsAnimationCurve
    let durationMilliseconds: Int64

    static func resolve(reduceMotion: Bool) -> Self {
        if reduceMotion {
            return Self(curve: .easeInOut, durationMilliseconds: 200)
        }
        return Self(curve: .spring, durationMilliseconds: 360)
    }
}

/// 仅按最近位移窗口估算松手瞬时正方向速度（pt/s），避免 SwiftUI DragGesture.onEnded 偶发速度归零造成先刹停再滑走。
@MainActor
final class PlayerDragVelocityTracker {
    private var samples: [(value: CGFloat, time: TimeInterval)] = []

    func record(_ value: CGFloat, time: TimeInterval) {
        guard value.isFinite, time.isFinite else { return }
        samples.append((value, time))
        let cutoff = time - 0.12
        while samples.count > 2, let first = samples.first, first.time < cutoff {
            samples.removeFirst()
        }
        if samples.count > 12 {
            samples.removeFirst(samples.count - 12)
        }
    }

    func velocity() -> CGFloat {
        guard let last = samples.last, samples.count >= 2 else { return 0 }
        let targetCutoff = last.time - 0.08
        let anchor = samples.first(where: { $0.time >= targetCutoff }) ?? samples[samples.count - 2]
        let dt = last.time - anchor.time
        guard dt > 0.004 else { return 0 }
        return max(0, (last.value - anchor.value) / dt)
    }

    func reset() {
        samples.removeAll(keepingCapacity: true)
    }
}

/// 协调共享播放器的卡片、歌词与手势转场，取消旧任务以免迟到完成回调覆盖新状态。
@Observable
@MainActor
final class PlayerPresentationCoordinator {
    private(set) var phase: PlayerPresentationPhase = .mini

    /// 卡片进度：0 为迷你态，1 为全屏态；供宿主插值几何与透明度。
    private(set) var cardProgress: CGFloat = 0

    /// 右滑进度：0 为原位，1 为右侧离屏；返回迷你态时归零。
    private(set) var horizontalProgress: CGFloat = 0

    /// 当前激活的功能页索引（0 为播放器主画布）。
    private(set) var currentPageIndex: Int = 0

    /// 横向切页跟手进度：0 为主画布，1 为第一张功能页；稳态下等于 currentPageIndex。
    private(set) var pagingProgress: CGFloat = 0

    /// 是否处于切页拖拽或吸附转场中。
    private(set) var isPaging = false

    /// 歌词呈现进度（0=歌词完全显示, 1=位于屏幕底部外）。
    private(set) var lyricsPresentationProgress: CGFloat = 1

    private(set) var isAnimating = false

    /// 下滑未达阈值或系统取消拖动时的回弹窗口。回弹不算转场动画，允许新拖动立即接管，
    /// 但歌词入口在此期间禁用，避免 lyrics offset 与 cardProgress 同时变化。
    private(set) var isBouncing = false

    var reduceMotion: Bool = false

    private static let transitionAnimation = Animation.spring(duration: 0.34, bounce: 0.0)
    /// 收起兜底动画明显缓于展开，确保卡片从顶部滑向底部 Mini 条的下落过程清晰可见。
    private static let dismissFallbackAnimation = Animation.spring(duration: 0.56, bounce: 0.0)
    /// 左缘右滑无卡片下落过程，使用柔和平滑的水平收敛曲线与 Mini 淡入同步交接。
    private static let horizontalDismissFallbackAnimation = Animation.spring(duration: 0.48, bounce: 0.0)
    /// 切页吸附弹簧动画曲线。
    private static let pagingSnapAnimation = Animation.spring(response: 0.34, dampingFraction: 0.88)
    private static let reduceMotionAnimation = Animation.easeOut(duration: 0.20)
    private static let lyricsSpringAnimation = Animation.spring(response: 0.34, dampingFraction: 0.92)
    private static let lyricsReduceMotionAnimation = Animation.easeOut(duration: 0.20)
    private static let animationDuration: Duration = .milliseconds(360)
    private static let dismissDuration: Duration = .milliseconds(580)
    private static let horizontalDismissDuration: Duration = .milliseconds(500)
    private static let reduceMotionDuration: Duration = .milliseconds(200)

    private var transitionAnim: Animation {
        reduceMotion ? Self.reduceMotionAnimation : Self.transitionAnimation
    }
    /// 切页吸附动画：与卡片转场分开，便于单独调优翻页手感而不影响展开/收起。
    private var pagingSnapAnim: Animation {
        reduceMotion ? Self.reduceMotionAnimation : Self.pagingSnapAnimation
    }
    private var transitionDuration: Duration {
        reduceMotion ? Self.reduceMotionDuration : Self.animationDuration
    }
    private var dismissAnimationDuration: Duration {
        reduceMotion ? Self.reduceMotionDuration : Self.dismissDuration
    }
    private var horizontalDismissAnimationDuration: Duration {
        reduceMotion ? Self.reduceMotionDuration : Self.horizontalDismissDuration
    }
    private var lyricsAnimationPlan: PlayerLyricsAnimationPlan {
        .resolve(reduceMotion: reduceMotion)
    }
    private var lyricsAnim: Animation {
        switch lyricsAnimationPlan.curve {
        case .spring: return Self.lyricsSpringAnimation
        case .easeInOut: return Self.lyricsReduceMotionAnimation
        }
    }
    private var lyricsTransitionDuration: Duration {
        .milliseconds(lyricsAnimationPlan.durationMilliseconds)
    }

    private var transitionTask: Task<Void, Never>?

    private var bounceTask: Task<Void, Never>?
    private var bounceGeneration: UInt64 = 0

    // MARK: - 派生

    var isPlayerPresented: Bool { phase != .mini }

    func miniPlayerOpacity(cardProgress: CGFloat, horizontalProgress: CGFloat) -> CGFloat {
        PlayerTransitionVisibility(cardProgress: cardProgress, horizontalProgress: horizontalProgress).miniOpacity
    }

    func allowsMiniPlayerInteraction(blocked: Bool) -> Bool { phase == .mini && !blocked }

    var activeSurface: PlayerActiveSurface {
        switch phase {
        case .expanded: return .player
        case .lyricsFullscreen: return .lyrics
        default: return .none
        }
    }

    var miniPlayerZIndex: Double {
        horizontalProgress > 0.0001 || phase == .dismissingHorizontal ? 99 : 101
    }

    /// 歌词层是否已进入树（presenting/fullscreen/dismissing 期间均存在，用于 offset 动画）。
    var isLyricsPresented: Bool {
        phase == .lyricsPresenting || phase == .lyricsFullscreen || phase == .lyricsDismissing
    }

    var isLyricsActive: Bool { activeSurface == .lyrics }

    /// 仅播放器或歌词稳态接收点击，避免转场中误触控件。
    var playerHitTestingEnabled: Bool { activeSurface != .none }

    // MARK: - 卡片转场（垂直拉开/收拢）

    /// 从迷你态展开播放器；其他状态忽略调用。
    func expand() {
        guard phase == .mini else { return }
        cancelBounce()
        transitionTask?.cancel()
        phase = .expanding
        isAnimating = true
        withAnimation(transitionAnim) { cardProgress = 1 }
        let expected = phase
        let duration = transitionDuration
        transitionTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard let self, !Task.isCancelled, self.phase == expected else { return }
            self.phase = .expanded
            self.isAnimating = false
        }
    }

    private enum DismissAxis {
        case vertical
        case horizontal

        var fallbackAnimation: Animation {
            switch self {
            case .vertical: return PlayerPresentationCoordinator.dismissFallbackAnimation
            case .horizontal: return PlayerPresentationCoordinator.horizontalDismissFallbackAnimation
            }
        }

        var spring: (stiffness: Double, damping: Double) {
            switch self {
            case .vertical: return (125, 22.4)
            case .horizontal: return (118, 21.7)
            }
        }
    }

    private func dismissAnimation(velocity: CGFloat, travelDistance: CGFloat, remainingProgress: CGFloat,
                                  axis: DismissAxis = .vertical) -> Animation {
        guard !reduceMotion else { return Self.reduceMotionAnimation }
        guard travelDistance > 0 else { return axis.fallbackAnimation }
        // 保留温和延续初速避免松手刹停，纵向与水平退场共用速度映射并按方向采用各自刚度。
        let effectiveVelocity = max(velocity, remainingProgress < 0.98 ? 90 : 0)
        guard effectiveVelocity > 0 else { return axis.fallbackAnimation }
        let progressRate = effectiveVelocity / travelDistance
        let maxVelocity = axis == .horizontal ? CGFloat(2.0) : CGFloat(3.2)
        let normalizedVelocity = min(maxVelocity, progressRate / max(0.08, remainingProgress))
        let spring = axis.spring
        return Animation.interpolatingSpring(mass: 1.0, stiffness: spring.stiffness,
                                             damping: spring.damping, initialVelocity: normalizedVelocity)
    }

    /// 收起已展开或正在展开的卡片，取消尚未完成的展开任务。
    func collapse(initialVelocity: CGFloat = 0, travelDistance: CGFloat = 0) {
        guard phase == .expanded || phase == .expanding else { return }
        cancelBounce()
        transitionTask?.cancel()
        phase = .dismissingVertical
        isAnimating = true
        let anim = dismissAnimation(velocity: initialVelocity, travelDistance: travelDistance, remainingProgress: cardProgress)
        withAnimation(anim) { cardProgress = 0 }
        let expected = phase
        let duration = dismissAnimationDuration
        transitionTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard let self, !Task.isCancelled, self.phase == expected else { return }
            self.cardProgress = 0
            self.horizontalProgress = 0
            self.currentPageIndex = 0
            self.pagingProgress = 0
            self.isPaging = false
            if self.phase == .dismissingVertical { self.phase = .mini }
            self.isAnimating = false
        }
    }

    /// 统一收起入口；歌词先回到播放器，不直接跳到迷你态。
    func dismissPlayer() {
        switch phase {
        case .lyricsFullscreen, .lyricsDismissing, .lyricsPresenting: closeLyrics()
        case .expanded: collapse()
        default: break
        }
    }

    // MARK: - 水平转场（左边缘右滑）

    /// 左边缘右滑跟手：dragWidth 向右为正，按屏宽转 0..1 进度写 horizontalProgress。
    func updateHorizontalDrag(dragWidth: CGFloat, screenWidth: CGFloat) {
        guard phase == .expanded, !isAnimating, !isPaging, pagingProgress == 0, screenWidth > 0 else { return }
        cancelBounce()
        let p = max(0, min(1, dragWidth / screenWidth))
        horizontalProgress = p
    }

    /// 以扣除死区后的点位移判定右滑完成，保证不同屏宽手感一致；未达阈值可立即再次拖动。
    func endHorizontalDrag(dragWidth: CGFloat, screenWidth: CGFloat,
                           predictedWidth: CGFloat, velocityX: CGFloat = 0) {
        guard phase == .expanded, !isAnimating, !isPaging, pagingProgress == 0, screenWidth > 0 else { return }
        cancelBounce()
        let dismiss = dragWidth >= 72 || predictedWidth >= 110
        if dismiss {
            collapseHorizontal(initialVelocity: max(0, velocityX), screenWidth: screenWidth)
        } else if horizontalProgress > 0.001 {
            withAnimation(transitionAnim) { horizontalProgress = 0 }
        }
    }

    private func collapseHorizontal(initialVelocity: CGFloat = 0, screenWidth: CGFloat = 0) {
        guard phase == .expanded || phase == .expanding else { return }
        transitionTask?.cancel()
        phase = .dismissingHorizontal
        isAnimating = true
        let anim = dismissAnimation(velocity: initialVelocity, travelDistance: screenWidth,
                                    remainingProgress: max(0.05, 1 - horizontalProgress), axis: .horizontal)
        withAnimation(anim) { horizontalProgress = 1 }
        let expected = phase
        let duration = horizontalDismissAnimationDuration
        transitionTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard let self, !Task.isCancelled, self.phase == expected else { return }
            // 先清卡片进度再清横向进度，避免离屏卡片在复位时闪回。
            self.cardProgress = 0
            self.horizontalProgress = 0
            self.currentPageIndex = 0
            self.pagingProgress = 0
            self.isPaging = false
            self.phase = .mini
            self.isAnimating = false
        }
    }

    // MARK: - 垂直跟手（全屏播放器下滑关闭）

    /// 按宿主到 mini 的实际行程映射进度；新拖动可立即接管尚未完成的回弹。
    /// 无论在第 0 页主播放器还是功能页，稳态下均允许下滑关闭播放器。
    func updateVerticalDrag(effectiveY: CGFloat, screenHeight travelDistance: CGFloat) {
        guard phase == .expanded, !isAnimating, !isPaging,
              pagingProgress == CGFloat(currentPageIndex),
              travelDistance.isFinite, travelDistance > 0,
              effectiveY.isFinite else { return }
        cancelBounce()
        let effectiveY = max(0, effectiveY)
        let p = max(0, min(1, 1 - effectiveY / travelDistance))
        cardProgress = p
    }

    /// 按已扣除死区的实际与预测位移决定收起；未达阈值时启动可取消的回弹。
    func endVerticalDrag(effectiveY: CGFloat, screenHeight travelDistance: CGFloat,
                         effectivePredictedY: CGFloat, velocityY: CGFloat = 0) {
        guard phase == .expanded, !isAnimating, !isPaging,
              pagingProgress == CGFloat(currentPageIndex),
              travelDistance.isFinite, travelDistance > 0,
              effectiveY.isFinite, effectivePredictedY.isFinite else { return }
        cancelBounce()
        let effectiveY = max(0, effectiveY)
        let effectivePredictedY = max(0, effectivePredictedY)
        let dismiss = effectiveY >= PlayerVerticalDragMetrics.dismissThreshold
            || effectivePredictedY >= PlayerVerticalDragMetrics.predictedDismissThreshold
        if dismiss {
            collapse(initialVelocity: max(0, velocityY), travelDistance: travelDistance)
        } else if cardProgress < 1 {
            beginDragBounce()
        }
    }

    // 回弹不设 isAnimating，新手势才能立即接管。
    private func beginDragBounce() {
        bounceTask?.cancel()
        bounceGeneration &+= 1
        let generation = bounceGeneration
        let animation = transitionAnim
        let duration = transitionDuration
        isBouncing = true
        withAnimation(animation) {
            cardProgress = 1
            horizontalProgress = 0
        }
        bounceTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard let self,
                  !Task.isCancelled,
                  self.bounceGeneration == generation,
                  self.phase == .expanded else { return }
            self.isBouncing = false
            self.bounceTask = nil
        }
    }

    private func cancelBounce() {
        guard isBouncing || bounceTask != nil else { return }
        bounceGeneration &+= 1
        bounceTask?.cancel()
        bounceTask = nil
        isBouncing = false
    }

    // MARK: - 新拖动立即接管

    /// 取消尚未完成的回弹任务并重置回弹状态，使新拖动手势能够立即接管。
    func cancelBounceForNewDrag() {
        cancelBounce()
        isBouncing = false
    }

    // MARK: - 手势取消恢复

    func cancelInteractiveGestureAndRestoreExpanded(animated: Bool = false) {
        guard phase == .expanded else { return }
        cancelBounce()
        isAnimating = false
        if animated {
            if cardProgress < 1 || horizontalProgress > 0 { beginDragBounce() }
            if pagingProgress != CGFloat(currentPageIndex) { cancelPageDrag() }
            return
        }
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            cardProgress = 1
            horizontalProgress = 0
            pagingProgress = CGFloat(currentPageIndex)
            isPaging = false
        }
    }

    // MARK: - 横向切页（左划切页状态机）

    func updatePageDrag(translationWidth: CGFloat, pageWidth: CGFloat, pageCount: Int) {
        guard phase == .expanded,
              cardProgress >= 0.95, horizontalProgress <= 0,
              pageWidth > 0, pageCount > 1 else { return }
        if isAnimating || isBouncing {
            cancelBounce()
            isBouncing = false
            isAnimating = false
        }
        isPaging = true
        let progress = PlayerPagingMetrics.progress(
            translationWidth: translationWidth,
            pageIndex: currentPageIndex,
            pageCount: pageCount,
            pageWidth: pageWidth
        )
        pagingProgress = progress
    }

    /// 释放切页拖拽：按实际或预测位移吸附到目标页。
    func endPageDrag(translationWidth: CGFloat, predictedWidth: CGFloat,
                     pageWidth: CGFloat, pageCount: Int) {
        guard phase == .expanded, !isAnimating, pageWidth > 0, pageCount > 1 else {
            cancelPageDrag()
            return
        }
        cancelBounce()
        let target = PlayerPagingMetrics.targetIndex(
            translationWidth: translationWidth,
            predictedWidth: predictedWidth,
            pageIndex: currentPageIndex,
            pageCount: pageCount,
            pageWidth: pageWidth
        )
        currentPageIndex = target
        let animation = pagingSnapAnim
        withAnimation(animation) {
            pagingProgress = CGFloat(target)
        }
        let duration = transitionDuration
        Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard let self, !Task.isCancelled else { return }
            self.isPaging = false
        }
    }

    /// 取消切页跟手并恢复当前页稳态。
    func cancelPageDrag() {
        cancelBounce()
        let animation = pagingSnapAnim
        withAnimation(animation) {
            pagingProgress = CGFloat(currentPageIndex)
        }
        let duration = transitionDuration
        Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard let self, !Task.isCancelled else { return }
            self.isPaging = false
        }
    }

    /// 直接切换到指定功能页。
    func selectPage(at index: Int, pageCount: Int, animated: Bool = true) {
        guard pageCount > 0 else { return }
        let clamped = min(max(index, 0), pageCount - 1)
        currentPageIndex = clamped
        if animated {
            withAnimation(pagingSnapAnim) {
                pagingProgress = CGFloat(clamped)
            }
        } else {
            var transaction = Transaction()
            transaction.animation = nil
            withTransaction(transaction) {
                pagingProgress = CGFloat(clamped)
            }
        }
    }

    // MARK: - 歌词

    /// 先挂载离屏歌词，再异步启动动画，避免同次更新吞掉初始位置。
    func openLyrics() {
        guard phase == .expanded, !isAnimating, !isBouncing, !isPaging, pagingProgress == 0 else { return }
        transitionTask?.cancel()
        phase = .lyricsPresenting
        lyricsPresentationProgress = 1
        isAnimating = true
        let expected = phase
        let animation = lyricsAnim
        let duration = lyricsTransitionDuration
        transitionTask = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, self.phase == expected else { return }
            withAnimation(animation) { self.lyricsPresentationProgress = 0 }
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, self.phase == expected else { return }
            self.phase = .lyricsFullscreen
            self.isAnimating = false
        }
    }

    /// 将歌词向下滑出，允许打断尚未完成的歌词呈现。
    func closeLyrics() {
        guard phase == .lyricsFullscreen || phase == .lyricsPresenting else { return }
        cancelBounce()
        transitionTask?.cancel()
        phase = .lyricsDismissing
        isAnimating = true
        let animation = lyricsAnim
        let duration = lyricsTransitionDuration
        withAnimation(animation) { lyricsPresentationProgress = 1 }
        let expected = phase
        transitionTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard let self, !Task.isCancelled, self.phase == expected else { return }
            self.lyricsPresentationProgress = 1
            self.phase = .expanded
            self.isAnimating = false
        }
    }

    /// 停止播放时取消仍在途的转场；浏览页面由各自宿主保留。
    func resetAfterPlaybackStopped() {
        transitionTask?.cancel()
        transitionTask = nil
        cancelBounce()
        phase = .mini
        cardProgress = 0
        horizontalProgress = 0
        currentPageIndex = 0
        pagingProgress = 0
        isPaging = false
        lyricsPresentationProgress = 1
        isAnimating = false
    }

    /// 字幕 URL 消失后立即返回播放器；歌词视图已被移除，无需再做退出动画。
    func safeCollapseLyricsToExpanded() {
        transitionTask?.cancel()
        transitionTask = nil
        cancelBounce()
        phase = .expanded
        isAnimating = false
        lyricsPresentationProgress = 1
    }
}

// MARK: - 呈现状态别名

extension PlayerPresentationCoordinator {
    /// 包含展开、收起和歌词状态，非仅 expanded 稳态。
    var isExpanded: Bool { isPlayerPresented }
}
