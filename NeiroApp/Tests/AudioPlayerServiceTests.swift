import XCTest
import AVFoundation
@testable import Neiro

// MARK: - 播放状态与播放意图决策
/// 隔离验证播放状态与播放意图，不创建 AVPlayer 实例。
final class AudioPlayerServiceTests: XCTestCase {
    private typealias PlaybackStateDecision = AudioPlayerService.PlaybackStateDecision
    private typealias TogglePlayPauseDecision = AudioPlayerService.TogglePlayPauseDecision
    private typealias ResumePlayDecision = AudioPlayerService.ResumePlayDecision

    // MARK: - PlaybackStateDecision

    func testPlaybackStateDecisionPlayingIsActuallyPlaying() {
        let decision = PlaybackStateDecision.resolve(timeControlStatus: .playing)
        XCTAssertEqual(decision, .playing)
        XCTAssertTrue(decision.isActuallyPlaying)
    }

    func testPlaybackStateDecisionPausedIsNotActuallyPlaying() {
        let decision = PlaybackStateDecision.resolve(timeControlStatus: .paused)
        XCTAssertEqual(decision, .paused)
        XCTAssertFalse(decision.isActuallyPlaying)
    }

    /// 缓冲状态不视为正在出声；播放意图的处理由独立决策测试覆盖。
    func testPlaybackStateDecisionWaitingIsNotActuallyPlaying() {
        let decision = PlaybackStateDecision.resolve(timeControlStatus: .waitingToPlayAtSpecifiedRate)
        XCTAssertEqual(decision, .waiting)
        XCTAssertFalse(decision.isActuallyPlaying)
    }

    func testPlaybackStateDecisionMapsAllKnownCases() {
        let known: [AVPlayer.TimeControlStatus] = [.playing, .paused, .waitingToPlayAtSpecifiedRate]
        let results = known.map { PlaybackStateDecision.resolve(timeControlStatus: $0) }
        XCTAssertEqual(results, [.playing, .paused, .waiting])
    }

    // MARK: - TogglePlayPauseDecision

    /// 有播放意图时 toggle 执行暂停，允许用户取消缓冲中的播放。
    func testToggleDecisionShouldPauseWhenWantsToPlay() {
        XCTAssertEqual(TogglePlayPauseDecision.resolve(wantsToPlay: true), .shouldPause)
    }

    func testToggleDecisionShouldPlayWhenNotWantsToPlay() {
        XCTAssertEqual(TogglePlayPauseDecision.resolve(wantsToPlay: false), .shouldPlay)
    }

    // MARK: - ResumePlayDecision

    /// 当前曲目的 item 失败后无法直接恢复播放，必须先重建 item。
    func testResumeDecisionRebuildWhenItemFailedAndHasTrack() {
        XCTAssertEqual(
            ResumePlayDecision.resolve(itemStatus: .failed, hasCurrentTrack: true, wantsToPlay: false),
            .rebuildAndResume)
    }

    /// item 失败时重建优先于仍为 true 的播放意图。
    func testResumeDecisionRebuildWhenItemFailedEvenIfWantsTrue() {
        XCTAssertEqual(
            ResumePlayDecision.resolve(itemStatus: .failed, hasCurrentTrack: true, wantsToPlay: true),
            .rebuildAndResume)
    }

    /// 已有播放意图时重复请求不应再发送恢复事件。
    func testResumeDecisionNoOpWhenWantsToPlayAndItemReady() {
        XCTAssertEqual(
            ResumePlayDecision.resolve(itemStatus: .readyToPlay, hasCurrentTrack: true, wantsToPlay: true),
            .noOp)
    }

    func testResumeDecisionResumeWhenNotWantsToPlay() {
        XCTAssertEqual(
            ResumePlayDecision.resolve(itemStatus: .readyToPlay, hasCurrentTrack: true, wantsToPlay: false),
            .resume)
    }

    /// wants=true 时无需重复恢复；play() 本身另有无当前轨 guard。
    func testResumeDecisionNoOpWhenNoTrackAndWantsTrue() {
        XCTAssertEqual(
            ResumePlayDecision.resolve(itemStatus: .readyToPlay, hasCurrentTrack: false, wantsToPlay: true),
            .noOp)
    }

    /// 缺少 item 状态但有曲目且无播放意图时，决策为恢复播放。
    func testResumeDecisionResumeWhenStatusNilAndNotWants() {
        XCTAssertEqual(
            ResumePlayDecision.resolve(itemStatus: nil, hasCurrentTrack: true, wantsToPlay: false),
            .resume)
    }

    /// 已有播放意图且 item 尚未就绪时不误触发重建。
    func testResumeDecisionNoOpWhenStatusUnknownAndWantsTrue() {
        XCTAssertEqual(
            ResumePlayDecision.resolve(itemStatus: .unknown, hasCurrentTrack: true, wantsToPlay: true),
            .noOp)
    }
}
