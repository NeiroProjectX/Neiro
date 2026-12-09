import AVFoundation
import UIKit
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

    // MARK: - 悬浮歌词开启策略

    /// 重试成功后同轨 URL 可能不触发重新配置；开启悬浮前须从 store 取得已加载的非空文档。
    func testFloatingLyricsStartupResolvesLoadedNonEmpty() {
        let doc = SubtitleDocument(entries: [TimedSubtitle(id: 0, index: 0, start: 0, end: 1, text: "x")])
        let resolved = FloatingLyricsStartupPolicy.resolvedDocument(
            state: .loaded(doc), hasTrack: true, hasSource: true)
        XCTAssertEqual(resolved?.entries.count, 1)
    }

    func testFloatingLyricsStartupRejectsFailedLoadingIdleLoadedEmpty() {
        XCTAssertNil(FloatingLyricsStartupPolicy.resolvedDocument(
            state: .failed("err"), hasTrack: true, hasSource: true))
        XCTAssertNil(FloatingLyricsStartupPolicy.resolvedDocument(
            state: .loading, hasTrack: true, hasSource: true))
        XCTAssertNil(FloatingLyricsStartupPolicy.resolvedDocument(
            state: .idle, hasTrack: true, hasSource: true))
        XCTAssertNil(FloatingLyricsStartupPolicy.resolvedDocument(
            state: .loaded(.empty), hasTrack: true, hasSource: true))
    }

    func testFloatingLyricsStartupRejectsMissingTrackOrURL() {
        let doc = SubtitleDocument(entries: [TimedSubtitle(id: 0, index: 0, start: 0, end: 1, text: "x")])
        // 无 track
        XCTAssertNil(FloatingLyricsStartupPolicy.resolvedDocument(
            state: .loaded(doc), hasTrack: false, hasSource: true))
        // 无 URL
        XCTAssertNil(FloatingLyricsStartupPolicy.resolvedDocument(
            state: .loaded(doc), hasTrack: true, hasSource: false))
    }

    // MARK: - 悬浮歌词配色渲染与切轨热更新

    func testPiPRendererDrawsCustomPaletteAndSteadyFrames() {
        let renderer = LyricsPiPRenderer(backgroundRGB: 0xFFFFFF)
        XCTAssertNotNil(renderer.displayLayer.controlTimebase)
        XCTAssertTrue(renderer.timelineTimeProvider().seconds.isFinite)
        renderer.syncTimeline(position: 45, duration: 120, rate: 1.0)
        let syncedSeconds = renderer.timelineTimeProvider().seconds
        XCTAssertGreaterThanOrEqual(syncedSeconds, 44.5)
        XCTAssertLessThan(syncedSeconds, 47.0)

        renderer.syncTimeline(position: 200, duration: 120, rate: 0.0)
        XCTAssertLessThanOrEqual(renderer.timelineTimeProvider().seconds, 120.0)

        XCTAssertTrue(renderer.renderAndEnqueue(PiPRenderContent(
            text: "Test lyric",
            backgroundRGB: 0xFFFFFF,
            textRGB: 0x000000
        )))
        let steadyContent = PiPRenderContent(
            text: "Test lyric",
            backgroundRGB: 0x161D29,
            textRGB: 0xF2DFB4
        )
        XCTAssertTrue(renderer.renderAndEnqueue(steadyContent))
        XCTAssertTrue(renderer.renderAndEnqueue(steadyContent))
        renderer.flush()
        XCTAssertNotNil(renderer.displayLayer.controlTimebase)
        renderer.tearDown()
    }

    func testPiPPlaybackDelegateTimeRangePrefersFiniteTrackDuration() {
        let finite = LyricsPiPPlaybackDelegate.resolvedTimeRange(duration: 185.5)
        XCTAssertEqual(finite.start.seconds, 0, accuracy: 0.001)
        XCTAssertEqual(finite.duration.seconds, 185.5, accuracy: 0.001)
        XCTAssertNotEqual(finite.duration, .positiveInfinity)

        XCTAssertEqual(LyricsPiPPlaybackDelegate.resolvedTimeRange(duration: nil).duration, .positiveInfinity)
        XCTAssertEqual(LyricsPiPPlaybackDelegate.resolvedTimeRange(duration: 0).duration, .positiveInfinity)
        XCTAssertEqual(LyricsPiPPlaybackDelegate.resolvedTimeRange(duration: .nan).duration, .positiveInfinity)
        XCTAssertEqual(LyricsPiPPlaybackDelegate.resolvedTimeRange(duration: .infinity).duration, .positiveInfinity)
    }

    func testSystemPlaybackSnapshotInterpolatedPositionClampsBounds() {
        let paused = SystemPlaybackSnapshot(duration: 120, isPlaying: false, position: 45, hostTime: 10, speed: 1.5)
        XCTAssertEqual(paused.interpolatedPosition, 45)
        XCTAssertFalse(paused.isSessionActive)

        let buffering = SystemPlaybackSnapshot(duration: 120, isPlaying: false, isSessionActive: true, position: 45)
        XCTAssertTrue(buffering.isSessionActive)

        let overflow = SystemPlaybackSnapshot(duration: 120, isPlaying: false, position: 180, hostTime: 10, speed: 1.0)
        XCTAssertEqual(overflow.interpolatedPosition, 120)

        let negative = SystemPlaybackSnapshot(duration: 120, isPlaying: false, position: -5, hostTime: 10, speed: 1.0)
        XCTAssertEqual(negative.interpolatedPosition, 0)
    }

    @MainActor
    func testPiPManagerHotSwapsTrackSubtitlesAndShutsDownWhenNextTrackHasNoLyrics() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PiPManagerHotSwap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        if AudioPlayerService.shared.currentTrack != nil {
            AudioPlayerService.shared.stopPlayback()
        }
        let library = SubtitleLibraryStore(directory: directory)
        let store = LyricsStore()
        let manager = LyricsPiPManager()
        defer { manager.tearDown() }
        manager.bindSubtitleServices(library: library, store: store)

        let doc1 = SubtitleDocument(entries: [
            TimedSubtitle(id: 0, index: 0, start: 0, end: 5, text: "Track 1 Line")
        ])
        let doc2 = SubtitleDocument(entries: [
            TimedSubtitle(id: 0, index: 0, start: 0, end: 5, text: "Track 2 Line")
        ])
        let track1 = AudioTrack(id: "t1", title: "01.mp3", streamUrl: "https://audio.example/1",
                                lyricUrl: "https://lyrics.example/1.lrc", mediaRoute: .asmrOne)
        let track2 = AudioTrack(id: "t2", title: "02.mp3", streamUrl: "https://audio.example/2",
                                lyricUrl: "https://lyrics.example/2.lrc", mediaRoute: .asmrOne)
        let key2 = SubtitlePlaybackRequest(track: track2, library: library).key

        manager.configure(document: doc1, track: track1)
        manager.enableFloatingLyrics()
        manager.handleScenePhase(.inactive)
        manager.handlePlaybackStateChanged()
        XCTAssertTrue(manager.modeEnabled)
        XCTAssertTrue(manager.lyricsAvailable)

        manager.beginSourceTransition(track: track2, sourceKey: key2)
        XCTAssertTrue(manager.modeEnabled, "切轨等待新字幕期间不得熄灭悬浮模式")
        XCTAssertFalse(manager.lyricsAvailable)

        manager.configure(document: doc2, track: track2, sourceKey: key2)
        XCTAssertTrue(manager.modeEnabled)
        XCTAssertTrue(manager.lyricsAvailable)

        // 重复通知同一轨与同 sourceKey 不应回退清除已加载文档
        manager.beginSourceTransition(track: track2, sourceKey: key2)
        XCTAssertTrue(manager.lyricsAvailable)

        // 确认下一轨无字幕时应关闭模式
        let track3 = AudioTrack(id: "t3", title: "03.mp3", streamUrl: "https://audio.example/3",
                                mediaRoute: .asmrOne)
        manager.configure(document: nil, track: track3)
        XCTAssertFalse(manager.modeEnabled)

        // 退后台阶段不得从非活跃状态拉起画中画，保持系统退桌面动画。
        manager.handleScenePhase(.background)
        XCTAssertEqual(manager.state, .inactive)
    }

    @MainActor
    func testPiPHostPlayerViewIsInertSampleBufferHostAndHiddenByDefault() {
        let host = PiPHostPlayerView(frame: CGRect(origin: .zero, size: LyricsPiPManager.hostPointSize))
        XCTAssertEqual(host.alpha, 1.0, accuracy: 0.001)
        XCTAssertFalse(host.isUserInteractionEnabled)
        XCTAssertTrue(host.accessibilityElementsHidden)
        XCTAssertTrue(host.layer is AVSampleBufferDisplayLayer)
        XCTAssertEqual(host.layer.cornerRadius, LyricsPiPManager.hostCornerRadius, accuracy: 0.001)
        XCTAssertEqual(host.displayLayer.opacity, 1.0, accuracy: 0.001)
        XCTAssertEqual(host.displayLayer.videoGravity, .resizeAspect)

        let customRenderer = LyricsPiPRenderer(backgroundRGB: 0x000000, displayLayer: host.displayLayer)
        XCTAssertTrue(customRenderer.displayLayer === host.displayLayer)

        let manager = LyricsPiPManager()
        defer { manager.tearDown() }
        manager.bindHostPlayerView(host)
        XCTAssertEqual(manager.hostOverlayZIndex, -100)
        XCTAssertEqual(manager.hostTopOffset, 2.0, accuracy: 0.001)
        XCTAssertEqual(LyricsPiPManager.preferredHostTopOffset(topInset: 59, isPhone: true), 20.5, accuracy: 0.001)
        XCTAssertEqual(LyricsPiPManager.preferredHostTopOffset(topInset: 47, isPhone: true), 14.5, accuracy: 0.001)
        XCTAssertEqual(manager.state, .inactive)
        XCTAssertFalse(manager.modeEnabled)
    }
}
