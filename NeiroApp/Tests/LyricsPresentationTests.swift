import XCTest
@testable import Neiro

/// 歌词呈现、安全回收、ReduceMotion 动画策略与正文遮罩布局测试。
/// 覆盖：openLyrics 首帧同步挂载 progress=1、异步完成到 lyricsFullscreen、close 对称回 expanded、
/// safeCollapse 从 fullscreen/presenting 回收、快速重复一致性、ReduceMotion 策略、mask 布局规格。
@MainActor
final class LyricsPresentationTests: XCTestCase {

    func testOnlyTheStableForegroundSurfaceAcceptsTouchAndAccessibility() async throws {
        let coordinator = PlayerPresentationCoordinator()
        coordinator.reduceMotion = true
        func waitFor(_ expected: PlayerActiveSurface) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while coordinator.activeSurface != expected && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(coordinator.activeSurface, expected)
        }
        XCTAssertEqual(coordinator.activeSurface, .none)
        coordinator.expand()
        XCTAssertEqual(coordinator.activeSurface, .none)
        try await waitFor(.player)
        coordinator.openLyrics()
        XCTAssertEqual(coordinator.activeSurface, .none, "离屏歌词与被覆盖播放器不能同时被 VoiceOver 访问")
        XCTAssertFalse(coordinator.playerHitTestingEnabled)
        try await waitFor(.lyrics)
        XCTAssertTrue(coordinator.isLyricsActive)
        coordinator.closeLyrics()
        XCTAssertEqual(coordinator.activeSurface, .none)
        try await waitFor(.player)
        XCTAssertFalse(coordinator.isLyricsActive)
        coordinator.collapse()
        XCTAssertEqual(coordinator.activeSurface, .none)
        coordinator.resetAfterPlaybackStopped()
    }

    /// 等待展开动画完成，确保测试从 expanded 稳态开始。
    private func makeExpandedCoordinator(reduceMotion: Bool = false) async -> PlayerPresentationCoordinator {
        let c = PlayerPresentationCoordinator()
        c.reduceMotion = reduceMotion
        c.expand()
        try? await Task.sleep(for: .milliseconds(450))
        return c
    }

    // MARK: - openLyrics 首帧挂载

    func testOpenLyricsMountsAtProgressOneSynchronously() async {
        let c = await makeExpandedCoordinator()
        c.openLyrics()
        // 同步立即：phase=lyricsPresenting, progress=1（挂载离屏）, isAnimating=true
        XCTAssertEqual(c.phase, .lyricsPresenting)
        XCTAssertEqual(c.lyricsPresentationProgress, 1, accuracy: 0.001)
        XCTAssertTrue(c.isAnimating)
    }

    func testOpenLyricsCompletesToLyricsFullscreen() async {
        let c = await makeExpandedCoordinator()
        c.openLyrics()
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(c.phase, .lyricsFullscreen)
        XCTAssertFalse(c.isAnimating)
        XCTAssertEqual(c.lyricsPresentationProgress, 0, accuracy: 0.001)
    }

    // MARK: - closeLyrics 对称

    func testCloseLyricsCompletesToExpanded() async {
        let c = await makeExpandedCoordinator()
        c.openLyrics()
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(c.phase, .lyricsFullscreen)
        c.closeLyrics()
        XCTAssertEqual(c.phase, .lyricsDismissing)
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(c.phase, .expanded)
        XCTAssertFalse(c.isAnimating)
        XCTAssertEqual(c.lyricsPresentationProgress, 1, accuracy: 0.001)
    }

    // MARK: - 安全回收（URL 中途消失）

    func testSafeCollapseFromFullscreenAndPresenting() async {
        // 从 fullscreen 稳态回收
        let c = await makeExpandedCoordinator()
        c.openLyrics()
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(c.phase, .lyricsFullscreen)
        c.safeCollapseLyricsToExpanded()
        XCTAssertEqual(c.phase, .expanded)
        XCTAssertFalse(c.isAnimating)
        XCTAssertEqual(c.lyricsPresentationProgress, 1, accuracy: 0.001)

        // 从 presenting 中途回收
        let c2 = await makeExpandedCoordinator()
        c2.openLyrics()
        XCTAssertEqual(c2.phase, .lyricsPresenting)
        c2.safeCollapseLyricsToExpanded()
        XCTAssertEqual(c2.phase, .expanded)
        XCTAssertFalse(c2.isAnimating)
        XCTAssertEqual(c2.lyricsPresentationProgress, 1, accuracy: 0.001)
    }

    // MARK: - 快速重复

    func testRapidOpenCloseEndsExpanded() async {
        let c = await makeExpandedCoordinator()
        c.openLyrics()
        c.closeLyrics()  // 立即关闭，取消 openLyrics 的 transitionTask
        XCTAssertEqual(c.phase, .lyricsDismissing)
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(c.phase, .expanded)
        XCTAssertFalse(c.isAnimating)
    }

    // MARK: - ReduceMotion 动画策略

    func testReduceMotionLyricsUsesShortDurationAndEaseInOut() async {
        // 纯决策：常规 spring 360ms；ReduceMotion easeInOut 200ms
        let normal = PlayerLyricsAnimationPlan.resolve(reduceMotion: false)
        XCTAssertEqual(normal.curve, .spring)
        XCTAssertEqual(normal.durationMilliseconds, 360)
        let reduced = PlayerLyricsAnimationPlan.resolve(reduceMotion: true)
        XCTAssertEqual(reduced.curve, .easeInOut)
        XCTAssertEqual(reduced.durationMilliseconds, 200)

        // 行为：ReduceMotion 路径 openLyrics 仍正确完成（短时长路径可走通）
        let c = await makeExpandedCoordinator(reduceMotion: true)
        c.openLyrics()
        XCTAssertEqual(c.phase, .lyricsPresenting)
        XCTAssertEqual(c.lyricsPresentationProgress, 1, accuracy: 0.001)
        try? await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(c.phase, .lyricsFullscreen)
        XCTAssertFalse(c.isAnimating)
    }

    // MARK: - 歌词正文遮罩布局

    func testLyricsMaskLayoutFadeAndClearRegions() {
        // 固定 52pt 淡出；clear 区等于控制区高度（底栏不透明覆盖范围全透明）
        let layout = LyricsBodyMaskLayout(controlBarHeight: 120)
        XCTAssertEqual(LyricsBodyMaskLayout.fadeHeight, 52)
        XCTAssertEqual(layout.clearHeight, 120)
        // 控制区高度为 0 时 clear 区钳为 0，仅保留 52pt 淡出
        let zero = LyricsBodyMaskLayout(controlBarHeight: 0)
        XCTAssertEqual(zero.clearHeight, 0)
        // 负值防御钳为 0
        let negative = LyricsBodyMaskLayout(controlBarHeight: -30)
        XCTAssertEqual(negative.clearHeight, 0)
    }

    // MARK: - 后台悬浮模式开启策略

    /// 重试成功后同轨 URL 可能不触发重新配置；开启悬浮前须从 store 取得已加载的非空文档。
    func testBackgroundModeStartupResolvesLoadedNonEmpty() {
        let doc = SubtitleDocument(entries: [TimedSubtitle(id: 0, index: 0, start: 0, end: 1, text: "x")])
        let resolved = LyricsBackgroundModeStartupPolicy.resolvedDocument(
            state: .loaded(doc), hasTrack: true, hasSource: true)
        XCTAssertEqual(resolved?.entries.count, 1)
    }

    func testBackgroundModeStartupRejectsFailedLoadingIdleLoadedEmpty() {
        XCTAssertNil(LyricsBackgroundModeStartupPolicy.resolvedDocument(
            state: .failed("err"), hasTrack: true, hasSource: true))
        XCTAssertNil(LyricsBackgroundModeStartupPolicy.resolvedDocument(
            state: .loading, hasTrack: true, hasSource: true))
        XCTAssertNil(LyricsBackgroundModeStartupPolicy.resolvedDocument(
            state: .idle, hasTrack: true, hasSource: true))
        XCTAssertNil(LyricsBackgroundModeStartupPolicy.resolvedDocument(
            state: .loaded(.empty), hasTrack: true, hasSource: true))
    }

    func testBackgroundModeStartupRejectsMissingTrackOrURL() {
        let doc = SubtitleDocument(entries: [TimedSubtitle(id: 0, index: 0, start: 0, end: 1, text: "x")])
        // 无 track
        XCTAssertNil(LyricsBackgroundModeStartupPolicy.resolvedDocument(
            state: .loaded(doc), hasTrack: false, hasSource: true))
        // 无 URL
        XCTAssertNil(LyricsBackgroundModeStartupPolicy.resolvedDocument(
            state: .loaded(doc), hasTrack: true, hasSource: false))
    }
}
