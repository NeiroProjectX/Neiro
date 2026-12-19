import XCTest
@testable import Neiro

/// 全屏播放器纵向下滑关闭：协调器逻辑 + owner 方向锁纯决策测试。
/// 覆盖：owner 纯决策与锁定、active 结束必走 end 不半停、effective 位移映射与阈值、
/// 回弹并发（禁 open、可被新拖取消）、左缘水平/纵向互斥 owner。
@MainActor
final class PlayerVerticalDragTests: XCTestCase {

    private let screenHeight: CGFloat = 844

    private func waitFor(_ expected: PlayerPresentationPhase, on c: PlayerPresentationCoordinator,
                         timeout: Duration = .seconds(3)) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while (c.phase != expected || c.isAnimating) && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(c.phase, expected)
        XCTAssertFalse(c.isAnimating)
    }

    /// 展开到 expanded 稳态（等待 transitionDuration 完成）。
    private func makeExpandedCoordinator(reduceMotion: Bool = false) async -> PlayerPresentationCoordinator {
        let c = PlayerPresentationCoordinator()
        c.reduceMotion = reduceMotion
        c.expand()
        await waitFor(.expanded, on: c)
        return c
    }

    // MARK: - owner 方向锁纯决策

    func testOwnerDecisionActivatesOnVerticalDown() {
        let r = PlayerVerticalDragDirectionLock.resolve(
            owner: .idle, translationWidth: 5, translationHeight: 40)
        XCTAssertEqual(r, .active, "纵向向下占优且过死区应 active")
    }

    func testOwnerDecisionBlocksOnNonVertical() {
        // 水平占优（无论左右）→ blocked
        XCTAssertEqual(PlayerVerticalDragDirectionLock.resolve(
            owner: .idle, translationWidth: 60, translationHeight: 10), .blocked)
        // 纵向上滑 → blocked
        XCTAssertEqual(PlayerVerticalDragDirectionLock.resolve(
            owner: .idle, translationWidth: 0, translationHeight: -40), .blocked)
        // 未过死区 → idle（等待更多位移）
        XCTAssertEqual(PlayerVerticalDragDirectionLock.resolve(
            owner: .idle, translationWidth: 3, translationHeight: 5), .idle)
    }

    func testOwnerStateLocksAfterDecision() {
        let active = PlayerVerticalDragDirectionLock.resolve(
            owner: .idle, translationWidth: 0, translationHeight: 50)
        XCTAssertEqual(active, .active)
        // active 后即使方向反转或水平占优，本次序列保持 active
        let stillActive = PlayerVerticalDragDirectionLock.resolve(
            owner: active, translationWidth: 80, translationHeight: -30)
        XCTAssertEqual(stillActive, .active)
        let blocked = PlayerVerticalDragDirectionLock.resolve(
            owner: .idle, translationWidth: 80, translationHeight: 5)
        XCTAssertEqual(blocked, .blocked)
        XCTAssertEqual(PlayerVerticalDragDirectionLock.resolve(
            owner: blocked, translationWidth: 0, translationHeight: 80), .blocked)
    }

    // MARK: - active 结束必走 end，不半停

    func testActiveEndingResolvesCardProgressNotHalfStopped() async {
        let c = await makeExpandedCoordinator()
        c.updateVerticalDrag(effectiveY: 100, screenHeight: screenHeight)
        let partial = c.cardProgress
        XCTAssertLessThan(partial, 1, "跟手写入部分进度")
        // 释放时有效位移为 0（手指抬起无额外移动）：低于阈值，必须回弹到 1，不能停在 partial
        c.endVerticalDrag(effectiveY: 0, screenHeight: screenHeight, effectivePredictedY: 0)
        XCTAssertEqual(c.cardProgress, 1, accuracy: 0.001, "active 结束必须解析到 1，不半停")
        XCTAssertEqual(c.phase, .expanded)
        XCTAssertFalse(c.isAnimating)
    }

    // MARK: - effective 位移映射

    func testEffectiveYSubtractsDeadZoneAndMaps() async {
        // 纯决策：effective 位移 = max(0, raw - 12)
        XCTAssertEqual(PlayerVerticalDragMetrics.effectiveDisplacement(0), 0)
        XCTAssertEqual(PlayerVerticalDragMetrics.effectiveDisplacement(12), 0)
        XCTAssertEqual(PlayerVerticalDragMetrics.effectiveDisplacement(13), 1)
        XCTAssertEqual(PlayerVerticalDragMetrics.effectiveDisplacement(100), 88)
        XCTAssertEqual(PlayerVerticalDragMetrics.effectiveDisplacement(-50), 0, "负位移钳为 0")

        // 协调器映射：effective 半屏 → 0.5；全屏 → 0；溢出钳制；负钳为 1
        let c = await makeExpandedCoordinator()
        c.updateVerticalDrag(effectiveY: screenHeight / 2, screenHeight: screenHeight)
        XCTAssertEqual(c.cardProgress, 0.5, accuracy: 0.001)
        c.updateVerticalDrag(effectiveY: screenHeight, screenHeight: screenHeight)
        XCTAssertEqual(c.cardProgress, 0, accuracy: 0.001)
        c.updateVerticalDrag(effectiveY: screenHeight * 1.5, screenHeight: screenHeight)
        XCTAssertEqual(c.cardProgress, 0, accuracy: 0.001)
        c.updateVerticalDrag(effectiveY: -50, screenHeight: screenHeight)
        XCTAssertEqual(c.cardProgress, 1, accuracy: 0.001)

        // mini 稳态门禁：不应更新 cardProgress
        let mini = PlayerPresentationCoordinator()
        XCTAssertEqual(mini.phase, .mini)
        mini.updateVerticalDrag(effectiveY: screenHeight / 2, screenHeight: screenHeight)
        XCTAssertEqual(mini.cardProgress, 0, "mini 状态不应更新")
    }

    // MARK: - 释放阈值（effective）

    func testEffectiveThresholdDismissAt90() async {
        let c = await makeExpandedCoordinator()
        c.updateVerticalDrag(effectiveY: 60, screenHeight: screenHeight)
        c.endVerticalDrag(effectiveY: 90, screenHeight: screenHeight, effectivePredictedY: 0)
        XCTAssertEqual(c.phase, .dismissingVertical)
        XCTAssertTrue(c.isAnimating)
    }

    func testEffectiveThresholdDismissByPredicted140() async {
        let c = await makeExpandedCoordinator()
        c.updateVerticalDrag(effectiveY: 50, screenHeight: screenHeight)
        c.endVerticalDrag(effectiveY: 50, screenHeight: screenHeight, effectivePredictedY: 140)
        XCTAssertEqual(c.phase, .dismissingVertical)
    }

    func testDismissWithReleaseVelocityCompletesToMini() async {
        let c = await makeExpandedCoordinator()
        c.updateVerticalDrag(effectiveY: 120, screenHeight: screenHeight)
        c.endVerticalDrag(effectiveY: 120, screenHeight: screenHeight, effectivePredictedY: 260, velocityY: 1200)
        XCTAssertEqual(c.phase, .dismissingVertical)
        XCTAssertTrue(c.isAnimating)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while c.phase != .mini, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(c.phase, .mini)
        XCTAssertFalse(c.isAnimating)
    }

    func testEffectiveBounceBelowThreshold() async {
        let c = await makeExpandedCoordinator()
        c.updateVerticalDrag(effectiveY: 60, screenHeight: screenHeight)
        XCTAssertLessThan(c.cardProgress, 1)
        c.endVerticalDrag(effectiveY: 60, screenHeight: screenHeight, effectivePredictedY: 60)
        XCTAssertEqual(c.cardProgress, 1, accuracy: 0.001, "低于阈值回弹到 1")
        XCTAssertEqual(c.phase, .expanded)
        XCTAssertFalse(c.isAnimating, "回弹不设 isAnimating")
        XCTAssertTrue(c.isBouncing, "进入回弹窗口")
    }

    // MARK: - 回弹并发

    func testBounceForbidsOpenLyrics() async {
        let c = await makeExpandedCoordinator()
        c.updateVerticalDrag(effectiveY: 60, screenHeight: screenHeight)
        c.endVerticalDrag(effectiveY: 60, screenHeight: screenHeight, effectivePredictedY: 60)
        XCTAssertTrue(c.isBouncing, "进入回弹")
        // 回弹期间 openLyrics 应被 guard 拦截
        c.openLyrics()
        XCTAssertEqual(c.phase, .expanded, "回弹禁 openLyrics")
        XCTAssertFalse(c.isLyricsPresented)
    }

    func testNewDragCancelsBounce() async {
        let c = await makeExpandedCoordinator()
        c.updateVerticalDrag(effectiveY: 60, screenHeight: screenHeight)
        c.endVerticalDrag(effectiveY: 60, screenHeight: screenHeight, effectivePredictedY: 60)
        XCTAssertTrue(c.isBouncing)
        // 新拖动立即接管，取消回弹并写入新进度
        c.updateVerticalDrag(effectiveY: 40, screenHeight: screenHeight)
        XCTAssertFalse(c.isBouncing, "新拖动取消回弹")
        XCTAssertLessThan(c.cardProgress, 1, "新拖动接管进度")
        // 回弹取消后 openLyrics 恢复可用
        c.endVerticalDrag(effectiveY: 40, screenHeight: screenHeight, effectivePredictedY: 40)
        XCTAssertTrue(c.isBouncing, "再次低于阈值重新回弹")
    }

    // MARK: - 左缘水平/纵向互斥 owner

    func testLeftEdgeRoutesVerticalAndHorizontalMutuallyExclusively() {
        let hdz: CGFloat = 10
        // 右滑水平占优 → horizontalActive
        let h = PlayerEdgeDragDirectionLock.resolve(
            owner: .idle, translationWidth: 40, translationHeight: 5, horizontalDeadZone: hdz)
        XCTAssertEqual(h, .horizontalActive)
        // 下滑纵向占优 → verticalActive
        let v = PlayerEdgeDragDirectionLock.resolve(
            owner: .idle, translationWidth: 3, translationHeight: 40, horizontalDeadZone: hdz)
        XCTAssertEqual(v, .verticalActive)
        // 锁定后互斥：horizontal 即使后续纵向占优仍保持 horizontal
        XCTAssertEqual(PlayerEdgeDragDirectionLock.resolve(
            owner: h, translationWidth: 0, translationHeight: 80, horizontalDeadZone: hdz), h)
        // vertical 锁定后保持 vertical
        XCTAssertEqual(PlayerEdgeDragDirectionLock.resolve(
            owner: v, translationWidth: 80, translationHeight: 0, horizontalDeadZone: hdz), v)
        // 左滑 → blocked
        XCTAssertEqual(PlayerEdgeDragDirectionLock.resolve(
            owner: .idle, translationWidth: -40, translationHeight: 5, horizontalDeadZone: hdz), .blocked)
    }

    // MARK: - 系统取消与后台恢复

    func testCancelledHorizontalDragRestoresCardAndAllowsAnotherDrag() async {
        let c = await makeExpandedCoordinator(reduceMotion: true)
        c.updateHorizontalDrag(dragWidth: 80, screenWidth: 390)
        XCTAssertGreaterThan(c.horizontalProgress, 0)
        c.cancelInteractiveGestureAndRestoreExpanded(animated: true)
        XCTAssertEqual(c.horizontalProgress, 0)
        XCTAssertEqual(c.cardProgress, 1)
        XCTAssertTrue(c.isBouncing)

        c.updateVerticalDrag(effectiveY: 40, screenHeight: screenHeight)
        XCTAssertFalse(c.isBouncing, "下一次拖动可以立即接管取消回弹")
        XCTAssertLessThan(c.cardProgress, 1)
        c.cancelInteractiveGestureAndRestoreExpanded()
        XCTAssertEqual(c.phase, .expanded)
        XCTAssertEqual(c.cardProgress, 1)
        XCTAssertFalse(c.isBouncing)
        c.resetAfterPlaybackStopped()
    }

    func testImmediateRecoveryClearsBothAxesAndCannotReverseCompletedDismissal() async throws {
        let c = await makeExpandedCoordinator(reduceMotion: true)
        c.updateHorizontalDrag(dragWidth: 50, screenWidth: 390)
        c.updateVerticalDrag(effectiveY: 300, screenHeight: screenHeight)
        c.cancelInteractiveGestureAndRestoreExpanded()
        XCTAssertEqual(c.horizontalProgress, 0)
        XCTAssertEqual(c.cardProgress, 1)
        XCTAssertFalse(c.isBouncing)
        XCTAssertTrue(c.playerHitTestingEnabled)

        c.endHorizontalDrag(dragWidth: 100, screenWidth: 390, predictedWidth: 100)
        c.cancelInteractiveGestureAndRestoreExpanded(animated: true)
        XCTAssertEqual(c.phase, .dismissingHorizontal, "迟到的取消不能逆转正常结束")
        await waitFor(.mini, on: c)
        XCTAssertTrue(c.allowsMiniPlayerInteraction(blocked: false))
        c.expand()
        await waitFor(.expanded, on: c)
        XCTAssertEqual(c.cardProgress, 1)
        XCTAssertEqual(c.horizontalProgress, 0)
        c.resetAfterPlaybackStopped()
    }

    func testRecoveryCannotInterruptExpansionOrLyricsPresentation() async {
        let c = PlayerPresentationCoordinator()
        c.expand()
        c.cancelInteractiveGestureAndRestoreExpanded()
        XCTAssertEqual(c.phase, .expanding)
        XCTAssertTrue(c.isAnimating)
        c.resetAfterPlaybackStopped()

        let lyrics = await makeExpandedCoordinator(reduceMotion: true)
        lyrics.openLyrics()
        lyrics.cancelInteractiveGestureAndRestoreExpanded()
        XCTAssertEqual(lyrics.phase, .lyricsPresenting)
        XCTAssertTrue(lyrics.isAnimating)
        lyrics.resetAfterPlaybackStopped()
    }

    // MARK: - 拖动取消

    func testCancelMidDragBouncesCardProgressToOne() async {
        let c = await makeExpandedCoordinator()
        c.updateVerticalDrag(effectiveY: 120, screenHeight: screenHeight)
        let partial = c.cardProgress
        XCTAssertLessThan(partial, 1, "跟手写入部分进度")
        c.cancelInteractiveGestureAndRestoreExpanded(animated: true)
        XCTAssertEqual(c.cardProgress, 1, accuracy: 0.001, "取消 mid-drag 不半停，回弹到 1")
        XCTAssertEqual(c.phase, .expanded)
        XCTAssertTrue(c.isBouncing, "进入回弹窗口")
    }

    // MARK: - 展开状态恢复

    /// 打开歌词前恢复系统取消后残留的卡片进度。
    func testCancelVerticalGestureRestoresToOneThenOpenLyricsEntersPresenting() async {
        let c = await makeExpandedCoordinator()
        // 模拟未收到 endVerticalDrag 的系统取消。
        c.updateVerticalDrag(effectiveY: 200, screenHeight: screenHeight)
        let partial = c.cardProgress
        XCTAssertLessThan(partial, 1, "系统取消留下 partial")
        XCTAssertFalse(c.isBouncing, "取消未启动回弹")

        c.cancelInteractiveGestureAndRestoreExpanded()
        XCTAssertEqual(c.cardProgress, 1, accuracy: 0.001, "原子归 1")
        XCTAssertEqual(c.phase, .expanded)
        XCTAssertFalse(c.isAnimating)
        XCTAssertFalse(c.isBouncing, "未开回弹")

        c.openLyrics()
        XCTAssertEqual(c.phase, .lyricsPresenting)
        XCTAssertEqual(c.lyricsPresentationProgress, 1, accuracy: 0.001)
        XCTAssertTrue(c.isAnimating)
        XCTAssertEqual(c.cardProgress, 1, accuracy: 0.001, "开歌词后几何仍 1")
    }

    /// 恢复展开状态须取消回弹，允许打开歌词。
    func testCancelVerticalGestureCancelsBounceThenOpenLyrics() async {
        let c = await makeExpandedCoordinator()
        c.updateVerticalDrag(effectiveY: 60, screenHeight: screenHeight)
        c.endVerticalDrag(effectiveY: 60, screenHeight: screenHeight, effectivePredictedY: 60)
        XCTAssertTrue(c.isBouncing, "先进入回弹")
        c.cancelInteractiveGestureAndRestoreExpanded()
        XCTAssertFalse(c.isBouncing, "回弹被取消")
        XCTAssertEqual(c.cardProgress, 1, accuracy: 0.001)
        c.openLyrics()
        XCTAssertEqual(c.phase, .lyricsPresenting, "回弹取消后 openLyrics 不被阻塞")
    }

    /// 只允许恢复 expanded 状态。
    func testCancelVerticalGestureNoOpWhenNotExpanded() async {
        // dismissingVertical：真实收起中
        let c = await makeExpandedCoordinator()
        c.updateVerticalDrag(effectiveY: 100, screenHeight: screenHeight)
        c.endVerticalDrag(effectiveY: 100, screenHeight: screenHeight, effectivePredictedY: 200)
        XCTAssertEqual(c.phase, .dismissingVertical)
        XCTAssertTrue(c.isAnimating)
        let progressBefore = c.cardProgress
        c.cancelInteractiveGestureAndRestoreExpanded()
        XCTAssertEqual(c.phase, .dismissingVertical, "收起不被逆转")
        XCTAssertTrue(c.isAnimating)
        XCTAssertEqual(c.cardProgress, progressBefore, "dismissing 中不写几何")

        let mini = PlayerPresentationCoordinator()
        XCTAssertEqual(mini.phase, .mini)
        mini.cancelInteractiveGestureAndRestoreExpanded()
        XCTAssertEqual(mini.phase, .mini)
        XCTAssertEqual(mini.cardProgress, 0, "mini 不写几何")

        let c2 = await makeExpandedCoordinator()
        c2.openLyrics()
        await waitFor(.lyricsFullscreen, on: c2)
        c2.cancelInteractiveGestureAndRestoreExpanded()
        XCTAssertEqual(c2.phase, .lyricsFullscreen, "lyrics 不受影响")
    }

    func testDragVelocityTrackerCapturesRecentDownwardSpeed() {
        let tracker = PlayerDragVelocityTracker()
        XCTAssertEqual(tracker.velocity(), 0)

        tracker.record(20, time: 1.00)
        tracker.record(50, time: 1.03)
        tracker.record(90, time: 1.06)
        // 最近窗口 60ms 内向下移动 70pt，速度约 1166 pt/s。
        XCTAssertGreaterThan(tracker.velocity(), 900)

        tracker.reset()
        XCTAssertEqual(tracker.velocity(), 0)
    }

    func testHorizontalDismissSettlesFasterThanVerticalDropWithInteractiveMiniPlayer() async throws {
        let c = await makeExpandedCoordinator(reduceMotion: false)
        c.updateHorizontalDrag(dragWidth: 85, screenWidth: 390)
        XCTAssertGreaterThan(c.miniPlayerOpacity(cardProgress: c.cardProgress, horizontalProgress: c.horizontalProgress), 0)

        c.endHorizontalDrag(dragWidth: 85, screenWidth: 390, predictedWidth: 130, velocityX: 640)
        XCTAssertEqual(c.phase, .dismissingHorizontal)
        // 右滑收敛不干等竖向 580ms 下落周期；等待水平退场状态机完成并恢复 Mini 交互。
        await waitFor(.mini, on: c)
        XCTAssertEqual(c.cardProgress, 0)
        XCTAssertEqual(c.horizontalProgress, 0)
        XCTAssertTrue(c.allowsMiniPlayerInteraction(blocked: false))
        c.resetAfterPlaybackStopped()
    }
}
