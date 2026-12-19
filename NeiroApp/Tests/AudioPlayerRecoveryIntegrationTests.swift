import Foundation
import XCTest
import AVFoundation
import SwiftData
@testable import Neiro

// MARK: - 播放恢复策略与重建守卫
/// 验证恢复策略与重建门禁，使用独立实例避免共享播放器状态污染。

final class AudioPlayerRecoveryIntegrationTests: XCTestCase {

    private func key(_ id: Int) -> AudioCacheKey {
        AudioCacheKey(workId: id, hash: "100/200")!
    }

    // MARK: - RecoveryRebuildGuard 纯守卫矩阵

    /// 全部守卫通过 → 允许重建。
    func testGuardAllowsWhenAllValid() {
        let k = key(1)
        let input = RecoveryRebuildGuard.Input(
            scheduledToken: 5, currentToken: 5,
            generationSnapshot: 3, currentGeneration: 3,
            trackID: "T1", currentTrackID: "T1",
            trackKey: k, currentTrackKey: k,
            queueIndexValid: true)
        XCTAssertTrue(RecoveryRebuildGuard.shouldRebuild(input))
    }

    /// token 失配（取消后又调度新任务）→ 拒绝。
    func testGuardRejectsOnTokenMismatch() {
        let k = key(1)
        let input = RecoveryRebuildGuard.Input(
            scheduledToken: 5, currentToken: 6,
            generationSnapshot: 3, currentGeneration: 3,
            trackID: "T1", currentTrackID: "T1",
            trackKey: k, currentTrackKey: k,
            queueIndexValid: true)
        XCTAssertFalse(RecoveryRebuildGuard.shouldRebuild(input))
    }

    /// generation 失配（切轨/media-reset 推进 generation）→ 拒绝。
    func testGuardRejectsOnGenerationMismatch() {
        let k = key(1)
        let input = RecoveryRebuildGuard.Input(
            scheduledToken: 5, currentToken: 5,
            generationSnapshot: 3, currentGeneration: 4,
            trackID: "T1", currentTrackID: "T1",
            trackKey: k, currentTrackKey: k,
            queueIndexValid: true)
        XCTAssertFalse(RecoveryRebuildGuard.shouldRebuild(input))
    }

    /// trackID 失配（换轨）→ 拒绝。
    func testGuardRejectsOnTrackIDMismatch() {
        let k = key(1)
        let input = RecoveryRebuildGuard.Input(
            scheduledToken: 5, currentToken: 5,
            generationSnapshot: 3, currentGeneration: 3,
            trackID: "T1", currentTrackID: "T2",
            trackKey: k, currentTrackKey: k,
            queueIndexValid: true)
        XCTAssertFalse(RecoveryRebuildGuard.shouldRebuild(input))
    }

    /// AudioCacheKey 失配（同 id 但 workId/hash 变化）→ 拒绝（id 不足以覆盖）。
    func testGuardRejectsOnCacheKeyMismatch() {
        let k1 = key(1)
        let k2 = key(2)
        let input = RecoveryRebuildGuard.Input(
            scheduledToken: 5, currentToken: 5,
            generationSnapshot: 3, currentGeneration: 3,
            trackID: "T1", currentTrackID: "T1",
            trackKey: k1, currentTrackKey: k2,
            queueIndexValid: true)
        XCTAssertFalse(RecoveryRebuildGuard.shouldRebuild(input))
    }

    /// 当前无轨（currentTrackID=nil）→ 拒绝。
    func testGuardRejectsWhenNoCurrentTrack() {
        let k = key(1)
        let input = RecoveryRebuildGuard.Input(
            scheduledToken: 5, currentToken: 5,
            generationSnapshot: 3, currentGeneration: 3,
            trackID: "T1", currentTrackID: nil,
            trackKey: k, currentTrackKey: nil,
            queueIndexValid: true)
        XCTAssertFalse(RecoveryRebuildGuard.shouldRebuild(input))
    }

    /// queue 索引失效 → 拒绝。
    func testGuardRejectsOnInvalidQueueIndex() {
        let k = key(1)
        let input = RecoveryRebuildGuard.Input(
            scheduledToken: 5, currentToken: 5,
            generationSnapshot: 3, currentGeneration: 3,
            trackID: "T1", currentTrackID: "T1",
            trackKey: k, currentTrackKey: k,
            queueIndexValid: false)
        XCTAssertFalse(RecoveryRebuildGuard.shouldRebuild(input))
    }

    // MARK: - PlaybackRecoveryRequest 构造规范化

    func testRequestNormalizesNonFinitePosition() {
        let k = key(1)
        let r = PlaybackRecoveryRequest(
            trackKey: k, trackID: "T1", position: .nan,
            wantsToPlay: true, generationSnapshot: 1)
        XCTAssertEqual(r.position, 0, "NaN position 归 0")
        let inf = PlaybackRecoveryRequest(
            trackKey: k, trackID: "T1", position: .infinity,
            wantsToPlay: true, generationSnapshot: 1)
        XCTAssertEqual(inf.position, 0, "infinity position 归 0")
        let neg = PlaybackRecoveryRequest(
            trackKey: k, trackID: "T1", position: -5,
            wantsToPlay: true, generationSnapshot: 1)
        XCTAssertEqual(neg.position, 0, "负 position 归 0")
    }

    func testRequestPreservesValidPosition() {
        let k = key(1)
        let r = PlaybackRecoveryRequest(
            trackKey: k, trackID: "T1", position: 42.5,
            wantsToPlay: true, generationSnapshot: 1)
        XCTAssertEqual(r.position, 42.5)
        let zero = PlaybackRecoveryRequest(
            trackKey: k, trackID: "T1", position: 0,
            wantsToPlay: true, generationSnapshot: 1)
        XCTAssertEqual(zero.position, 0, "0 保留")
    }

    // MARK: - 恢复窗口隔离

    /// policy.cancel() 后 evaluate 一律 giveUp；reset() 解除并可重建。
    func testCancelThenResetRestoresRecovery() {
        let policy = PlaybackRecoveryPolicy()
        let clock = FixedTestClock(0)
        let k = key(1)
        // 取消前可重建。
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5))
        policy.cancel()
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .giveUp)
        policy.reset()
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5))
    }

    /// 换轨重置窗口：resetWindow 清该 track 计数，新窗口可再次重建。
    func testResetWindowRestoresRebuildCount() {
        let policy = PlaybackRecoveryPolicy()
        let clock = FixedTestClock(0)
        let k = key(1)
        _ = policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock)  // 用掉 1 次
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .giveUp)  // 二次 giveUp
        policy.resetWindow(for: k)  // 换轨重置该 track 窗口
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5))  // 重新可重建
    }

    /// 最多一次：第二次同 track 可恢复错误 giveUp（严格最多一次）。
    func testMaxOneRebuildSecondGivesUp() {
        let policy = PlaybackRecoveryPolicy(
            config: .default,
            jitterProvider: PlaybackRecoveryFixedJitter())
        let clock = FixedTestClock(0)
        let k = key(1)
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5))
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .giveUp, "最多一次，第二次严格 giveUp")
    }

    /// unknown / 不可恢复 → giveUp，不消耗窗口。
    func testNonRecoverableAndUnknownGiveUpWithoutConsuming() {
        let policy = PlaybackRecoveryPolicy()
        let clock = FixedTestClock(0)
        let k = key(1)
        // 不可恢复 loader 错误 → giveUp，不建窗口。
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: AudioCacheResourceLoaderError.unauthorized(403), clock: clock),
            .giveUp)
        XCTAssertNil(policy.window(for: k))
        struct MysteryError: Error {}
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: MysteryError(), clock: clock),
            .giveUp)
        // 后续仍可首次重建（不可恢复未消耗次数）。
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5))
    }

    /// 真实经过时间预算：clock 推进使 realElapsed + delay > budget → giveUp。
    func testRealElapsedBudgetExhaustion() {
        let policy = PlaybackRecoveryPolicy(
            config: PlaybackRecoveryPolicyConfig(
                maxAutoRebuilds: 5, totalBudgetSeconds: 15,
                baseDelaySeconds: 1.5, maxJitterSeconds: 0),
            jitterProvider: PlaybackRecoveryFixedJitter())
        let clock = FixedTestClock(1000)
        let k = key(1)
        _ = policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock)
        clock.advance(by: 14)  // realElapsed 14 + 1.5 = 15.5 > 15
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .giveUp)
    }

    /// 两个 policy 实例互不污染（验证不依赖 shared 单例的隔离性）。
    func testPolicyInstancesAreIsolated() {
        let p1 = PlaybackRecoveryPolicy()
        let p2 = PlaybackRecoveryPolicy()
        let clock = FixedTestClock(0)
        let k = key(1)
        _ = p1.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock)
        p1.cancel()
        XCTAssertEqual(
            p2.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5))
        XCTAssertTrue(p1.isCancelled)
        XCTAssertFalse(p2.isCancelled)
    }

    // MARK: - 延迟安全换算

    func testDelayNanosecondsFinitePositive() {
        XCTAssertEqual(AudioPlayerService.recoveryDelayNanoseconds(0), 0)
        XCTAssertEqual(AudioPlayerService.recoveryDelayNanoseconds(-1), 0)
        XCTAssertEqual(AudioPlayerService.recoveryDelayNanoseconds(.nan), 0)
        XCTAssertEqual(AudioPlayerService.recoveryDelayNanoseconds(.infinity), 0)
        XCTAssertEqual(AudioPlayerService.recoveryDelayNanoseconds(1.5), 1_500_000_000)
    }

    /// 超过 UInt64 纳秒范围的有限延迟应饱和，避免整数转换溢出。
    func testDelayNanosecondsOversizedClamps() {
        let huge = AudioPlayerService.recoveryDelayNanoseconds(1e20)
        XCTAssertEqual(huge, UInt64.max)
    }

    // MARK: - 用户操作后的恢复预算

    /// 模拟暂停时重置窗口，验证恢复后同轨失败仍有一次重建额度。
    func testPauseResumeThenFailureCanReschedule() {
        let policy = PlaybackRecoveryPolicy()
        let clock = FixedTestClock(0)
        let k = key(1)
        // 首次失败 → schedule（用掉额度）。
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5))
        // 模拟 pause：Service 调 cancelPendingRecovery(.reset) → policy.reset()。
        policy.reset()
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5),
            "pause→resume 后同轨再失败应可再次 schedule（reset 而非永久 cancel）")
    }

    /// 模拟 seek 后继续播放：失败 → schedule → seek（reset 窗口）→ 再失败 → 仍可 schedule。
    func testSeekThenFailureCanReschedule() {
        let policy = PlaybackRecoveryPolicy()
        let clock = FixedTestClock(0)
        let k = key(1)
        _ = policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock)
        policy.reset()  // 模拟 seek：.reset
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5),
            "seek 后同轨再失败应可恢复额度")
    }

    /// 模拟 stop 重置窗口，验证直接恢复播放后仍可重建，不依赖重新加载曲目。
    func testStopThenResumeCanReschedule() {
        let policy = PlaybackRecoveryPolicy()
        let clock = FixedTestClock(0)
        let k = key(1)
        _ = policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock)
        // 模拟 stop()：.reset（取消在飞 Task + 新失败窗口开窗）。
        policy.reset()
        // 直接恢复播放不再重置策略；此处检验 stop 的重置已经恢复额度。
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5),
            "stop→resume 后同轨再失败应可 schedule（stop 用 .reset 非永久 cancel）")
    }

    /// 模拟完全停止后取消恢复；新播放显式重置策略后才恢复重建额度。
    /// 这里只检验策略调用序列，实际服务命令链由下方生命周期测试覆盖。
    func testStopPlaybackCancelsUntilNewLoadReset() {
        let policy = PlaybackRecoveryPolicy()
        let clock = FixedTestClock(0)
        let k = key(1)
        _ = policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock)
        // 模拟清空队列时取消恢复，直到新播放重置策略。
        policy.cancel()
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .giveUp,
            "stopPlayback 后永久 cancel，同轨再失败 giveUp")
        // 后续新播放必经 loadAndPlay（.reset）解除 cancel。
        policy.reset()
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5),
            "新 loadAndPlay reset 解除 stopPlayback cancel，新窗口可 schedule")
    }

    /// "最多一次"仅针对一次连续失败窗口：同窗口内第二次 giveUp，但 reset 后新窗口重置额度。
    func testMaxOncePerContinuousFailureWindow() {
        let policy = PlaybackRecoveryPolicy()
        let clock = FixedTestClock(0)
        let k = key(1)
        // 窗口1：首次 schedule，二次 giveUp。
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5))
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .giveUp)
        // reset 开新窗口（pause/seek/换轨触发）。
        policy.reset()
        XCTAssertEqual(
            policy.evaluate(trackKey: k, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5))
    }
}

// MARK: - 测试辅助

/// 可手动推进且由锁保护的时钟，用于确定性验证恢复预算。
private final class FixedTestClock: PlaybackRecoveryClock, @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval
    init(_ start: TimeInterval) { value = start }
    func now() -> TimeInterval { lock.lock(); defer { lock.unlock() }; return value }
    func advance(by delta: TimeInterval) { lock.lock(); value += delta; lock.unlock() }
}

/// 运行生产服务的事件/命令/延迟任务链；AVQueuePlayer 替身不打开网络或播放音频。
@MainActor
final class AudioPlayerServiceLifecycleTests: XCTestCase {
    private let track = AudioTrack(id: "1-100/200", title: "Fixture", streamUrl: "https://example.invalid/audio.mp3",
                                   duration: 180, workId: 1, hash: "100/200", mediaRoute: .asmrOne)

    private func makeService(player: ControlledQueuePlayer,
                             itemFactory: ((AudioTrack) -> AVPlayerItem?)? = nil,
                             recoverySleep: @escaping @Sendable (UInt64) async throws -> Void = {
                                 try await Task.sleep(nanoseconds: $0)
                             },
                             interruptionSessionReclaimer: (@MainActor () -> Bool)? = nil,
                             stallWatchdogDelayNanoseconds: UInt64 = 8_000_000_000) -> AudioPlayerService {
        AudioPlayerService(player: player, systemIntegrationEnabled: false,
                           itemFactory: itemFactory ?? { _ in SeekableTestPlayerItem(asset: AVMutableComposition()) },
                           effectTrackLoader: { _ in .unsupported("命令链测试不渲染音频") },
                           recoverySleep: recoverySleep,
                           interruptionSessionReclaimer: interruptionSessionReclaimer,
                           stallWatchdogDelayNanoseconds: stallWatchdogDelayNanoseconds)
    }

    private func finishPreparation(_ service: AudioPlayerService) async {
        await service.itemPreparationTask?.value
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func failCurrentItem(_ service: AudioPlayerService, player: ControlledQueuePlayer) throws {
        service.playerItemFailed(try XCTUnwrap(player.currentItem), generation: service.playbackGeneration,
                                 error: URLError(.timedOut))
    }

    func testQueuedRecoveryCannotResumeAfterHeadphonesDisconnect() async throws {
        let player = ControlledQueuePlayer()
        let sleeper = ControlledRecoverySleep()
        let service = makeService(player: player,
                                         recoverySleep: { _ in await sleeper.sleep() })
        service.playQueue([track])
        try failCurrentItem(service, player: player)
        let scheduled = try XCTUnwrap(service.recoveryTask)
        await fulfillment(of: [sleeper.entered], timeout: 2)
        let generation = service.playbackGeneration
        let playCalls = player.playCalls
        let coordinator = SystemMediaCoordinator(playerAdapter: service)
        coordinator.applyRouteChange(.headphonesDisconnected)
        await sleeper.release()
        await scheduled.value
        XCTAssertEqual(service.playbackGeneration, generation)
        XCTAssertEqual(player.playCalls, playCalls)
        XCTAssertFalse(service.wantsToPlay)
        XCTAssertNil(service.recoveryTask)
    }

    func testQueuedRecoveryAndExplicitPlayWaitForInterruptionEnd() async throws {
        let player = ControlledQueuePlayer()
        let sleeper = ControlledRecoverySleep()
        let service = makeService(player: player,
                                         recoverySleep: { _ in await sleeper.sleep() })
        service.playQueue([track])
        try failCurrentItem(service, player: player)
        let scheduled = try XCTUnwrap(service.recoveryTask)
        await fulfillment(of: [sleeper.entered], timeout: 2)
        let coordinator = SystemMediaCoordinator(playerAdapter: service)
        coordinator.handleInterruption(Notification(name: AVAudioSession.interruptionNotification,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]))
        let generation = service.playbackGeneration
        let playCalls = player.playCalls
        service.play()
        await sleeper.release()
        await scheduled.value
        XCTAssertEqual(service.playbackGeneration, generation)
        XCTAssertEqual(player.playCalls, playCalls)
        XCTAssertTrue(service.wantsToPlay, "中断期间的 Play 只记意图")
        coordinator.handleInterruption(Notification(name: AVAudioSession.interruptionNotification,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                       AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue]))
        await finishPreparation(service)
        XCTAssertEqual(player.playCalls, playCalls + 1)
    }

    func testReadySeekAfterRecoveryDoesNotRestoreRetryBudget() async throws {
        let player = ControlledQueuePlayer()
        let sleeper = ControlledRecoverySleep()
        let service = makeService(player: player,
                                         recoverySleep: { _ in await sleeper.sleep() })
        service.playQueue([track])
        service.seek(to: 42)
        try failCurrentItem(service, player: player)
        let scheduled = try XCTUnwrap(service.recoveryTask)
        await fulfillment(of: [sleeper.entered], timeout: 2)
        let generation = service.playbackGeneration
        await sleeper.release()
        await scheduled.value
        XCTAssertEqual(service.playbackGeneration, generation + 1, "真实恢复任务必须完成 item 重建")
        await finishPreparation(service)
        service.applyPendingSeek(for: try XCTUnwrap(player.currentItem), generation: service.playbackGeneration)
        XCTAssertEqual(player.seekTargets.last, 42)
        try failCurrentItem(service, player: player)
        XCTAssertNil(service.recoveryTask, "内部 ready seek 不能为同一失败窗口重开预算")
    }

    func testStopThenPlayDuringInterruptionCreatesNewSessionWhenInterruptionEnds() async throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: PlaybackCheckpoint.self, WorkPlaybackHistory.self, ListeningSession.self, PrivacyTombstone.self,
            configurations: configuration)
        let store = PlaybackPersistenceStore(container: container)
        let persistence = PlaybackPersistenceCoordinator(store: store)
        let player = ControlledQueuePlayer()
        let service = makeService(player: player)
        service.persistenceCoordinator = persistence
        service.playQueue([track])
        await service.waitForPendingPersistence()
        let initialID = await persistence.currentSessionID
        XCTAssertNotNil(initialID)

        let system = SystemMediaCoordinator(playerAdapter: service)
        system.handleInterruption(Notification(name: AVAudioSession.interruptionNotification,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]))
        service.stop()
        service.play()
        system.handleInterruption(Notification(name: AVAudioSession.interruptionNotification,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                       AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue]))
        await service.waitForPendingPersistence()
        let resumedID = await persistence.currentSessionID
        XCTAssertNotNil(resumedID)
        XCTAssertNotEqual(initialID, resumedID, "Stop 已结束旧会话，ended 必须采用正常 Play 的 started 语义")

        let tick = PlaybackPlayerSnapshot(
            generation: service.playbackGeneration, workID: 1, trackID: track.id, trackHash: track.hash,
            trackTitle: track.title, isActuallyPlaying: true, position: 5, duration: 180,
            monotonicUptimeMs: Int64(ProcessInfo.processInfo.systemUptime * 1000) + 5_000,
            wallDate: Date().addingTimeInterval(5), queueIndex: 0, queueCount: 1)
        let tickResult = await persistence.apply(.tick(tick))
        let storedHistory = await store.fetchHistory(workID: 1)
        let history = try XCTUnwrap(storedHistory)
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertTrue(tickResult.isAllStoresSuccessful)
        XCTAssertEqual(history.playCount, 2)
        XCTAssertGreaterThan(history.totalListenSeconds, 0)
        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(sessions.filter { !$0.isClosed }.count, 1)
        XCTAssertEqual(history.totalListenSeconds, sessions.reduce(0) { $0 + $1.listenSeconds }, accuracy: 0.001)
    }

    func testNewSeekSupersedesPendingRestorationAndOldItemReady() async throws {
        let player = ControlledQueuePlayer()
        let service = makeService(player: player)
        service.playQueue([track], seekTo: 90)
        let oldItem = try XCTUnwrap(player.currentItem)
        let oldGeneration = service.playbackGeneration
        service.seek(to: 25)
        await finishPreparation(service)
        service.applyPendingSeek(for: oldItem, generation: oldGeneration)
        XCTAssertEqual(service.position, 25)
        XCTAssertEqual(player.seekTargets.last, 25)
        service.playQueue([track], seekTo: 60)
        let calls = player.seekTargets.count
        service.applyPendingSeek(for: oldItem, generation: oldGeneration)
        XCTAssertEqual(player.seekTargets.count, calls, "旧 item 的 ready 不得消费新 item 的 pending seek")
        await finishPreparation(service)
        service.applyPendingSeek(for: try XCTUnwrap(player.currentItem), generation: service.playbackGeneration)
        XCTAssertEqual(player.seekTargets.last, 60)
    }

    func testStopBeforeReadyDiscardsPendingRestoration() throws {
        let player = ControlledQueuePlayer()
        let service = makeService(player: player)
        service.playQueue([track], seekTo: 90)
        service.stop()
        service.applyPendingSeek(for: try XCTUnwrap(player.currentItem), generation: service.playbackGeneration)
        XCTAssertEqual(service.position, 0)
        XCTAssertTrue(player.seekTargets.isEmpty, "准备期间停止不提交物理 seek，之后从零重建")
        XCTAssertFalse(service.wantsToPlay)
    }

    func testNewSeekAfterMediaResetSupersedesSavedPosition() async throws {
        let player = ControlledQueuePlayer()
        let service = makeService(player: player)
        service.playQueue([track], seekTo: 90)
        service.rebuildCurrentItemAfterMediaReset(allowResume: false)
        service.seek(to: 25)
        await finishPreparation(service)
        service.applyPendingSeek(for: try XCTUnwrap(player.currentItem), generation: service.playbackGeneration)
        XCTAssertEqual(player.seekTargets.last, 25)
        XCTAssertEqual(service.position, 25)
    }

    func testLoopSeekCompletionRecalibratesEndpointsChangedWhileSeekWasInFlight() async {
        let player = ControlledQueuePlayer()
        player.automaticallyCompletesSeeks = false
        let item = SeekableTestPlayerItem(asset: AVMutableComposition())
        let service = makeService(player: player, itemFactory: { _ in item })
        service.playQueue([track])
        await finishPreparation(service)
        XCTAssertTrue(service.setABLoop(slice: Slice(startMs: 2_000, endMs: 8_000)))
        player.playheadSeconds = 8
        service.commitABLoopEndpointDrag()
        XCTAssertEqual(player.seekTargets, [2], "旧 B 的校准已经发出回旧 A 的异步 seek")

        XCTAssertTrue(service.setABLoop(slice: Slice(startMs: 4_000, endMs: 10_000)))
        service.commitABLoopEndpointDrag()
        XCTAssertEqual(player.seekTargets, [2], "旧 seek 未完成时应先去重")
        XCTAssertTrue(player.completeNextSeek())
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(player.seekTargets, [2, 4], "旧 seek 完成后必须按最新 A=4 重新校准")
        XCTAssertEqual(service.position, 4)
        XCTAssertTrue(player.completeNextSeek())
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(player.seekTargets, [2, 4], "同一区间的正常完成不能递归发起 seek")
    }

    func testSystemPlaybackProjectionCanBeReadOffMainAndTracksAuthoritativeChanges() async {
        let player = ControlledQueuePlayer()
        let service = makeService(player: player)
        service.playQueue([track])
        await finishPreparation(service)
        player.publishTimeControlStatus(.playing)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
        let playing = await Task.detached { service.systemPlaybackSnapshot }.value
        XCTAssertEqual(playing.duration, 180)
        XCTAssertTrue(playing.isPlaying)
        service.stopPlayback()
        let stopped = await Task.detached { service.systemPlaybackSnapshot }.value
        XCTAssertEqual(stopped.duration, 0)
        XCTAssertFalse(stopped.isPlaying)
    }

    func testNonFiniteSeekDoesNotReplaceValidPendingRestoration() async throws {
        let player = ControlledQueuePlayer()
        let service = makeService(player: player)
        service.playQueue([track], seekTo: 90)
        service.seek(to: .nan)
        service.seek(to: .infinity)
        service.seek(to: 1e100)
        await finishPreparation(service)
        service.applyPendingSeek(for: try XCTUnwrap(player.currentItem), generation: service.playbackGeneration)
        XCTAssertEqual(player.seekTargets.last, 90)
        XCTAssertEqual(service.position, 90)
    }

    func testPersistenceFailureIsRetainedAfterProductionEventQueueDrains() async {
        let player = ControlledQueuePlayer()
        let service = makeService(player: player)
        service.persistenceCoordinator = PlaybackPersistenceCoordinator(store: PlaybackPersistenceStore(container: nil))
        service.playQueue([track])
        await service.waitForPendingPersistence()
        XCTAssertEqual(service.persistenceFailureCount, 1)
        XCTAssertNotNil(service.lastPersistenceFailure?.diagnostics)
        XCTAssertEqual(service.lastPersistenceFailure?.sessionApplied, false)
        service.pause()
        await service.waitForPendingPersistence()
        XCTAssertEqual(service.persistenceFailureCount, 1, "普通成功/no-op 不能清除最近失败或增加失败计数")
        XCTAssertNotNil(service.lastPersistenceFailure)
    }

    func testStaleInterruptionReclaimedOnManualPlayWhenSessionActivationSucceeds() async {
        let player = ControlledQueuePlayer()
        var allowReclaim = false
        let service = makeService(player: player, interruptionSessionReclaimer: { allowReclaim })
        service.playQueue([track])
        await finishPreparation(service)

        let system = SystemMediaCoordinator(playerAdapter: service)
        service.attachSystemMediaCoordinator(system)
        system.handleInterruption(Notification(name: AVAudioSession.interruptionNotification,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]))
        let beforePlayCalls = player.playCalls

        // 会话仍被占线时，只保留播放意图，不抢占通话。
        service.play()
        XCTAssertEqual(player.playCalls, beforePlayCalls)
        XCTAssertTrue(service.wantsToPlay)

        // 系统未补发 .ended 但会话已空闲时，主动点击 Play 自动解除滞留中断并续播。
        allowReclaim = true
        service.play()
        XCTAssertEqual(player.playCalls, beforePlayCalls + 1)
        XCTAssertEqual(system.currentInterruptionState, .none)
    }

    func testPlayRebuildsWhenCurrentItemIsMissingEvenIfEffectsReady() async throws {
        let player = ControlledQueuePlayer()
        let service = makeService(player: player)
        service.playQueue([track])
        await finishPreparation(service)
        let oldGen = service.playbackGeneration
        let oldPlays = player.playCalls

        service.pause()
        player.removeAllItems()
        XCTAssertNil(player.currentItem)

        service.play()
        await finishPreparation(service)
        XCTAssertEqual(service.playbackGeneration, oldGen + 1)
        XCTAssertNotNil(player.currentItem)
        XCTAssertEqual(player.playCalls, oldPlays + 1)
    }

    func testRemoteStallNotificationRebuildsAtSavedPositionWithRetryBudget() async throws {
        let player = ControlledQueuePlayer()
        let service = makeService(player: player)
        service.playQueue([track])
        await finishPreparation(service)
        service.seek(to: 47)
        await finishPreparation(service)
        let gen1 = service.playbackGeneration
        let item1 = try XCTUnwrap(player.currentItem)

        NotificationCenter.default.post(name: .AVPlayerItemPlaybackStalled, object: item1)
        await finishPreparation(service)
        XCTAssertEqual(service.playbackGeneration, gen1 + 1)
        XCTAssertEqual(player.seekTargets.last, 47)

        let item2 = try XCTUnwrap(player.currentItem)
        NotificationCenter.default.post(name: .AVPlayerItemPlaybackStalled, object: item2)
        await finishPreparation(service)
        XCTAssertEqual(service.playbackGeneration, gen1 + 2)

        // 超出单次卡顿重建预算后不再无限循环重建，直到重新出声或用户操作。
        let item3 = try XCTUnwrap(player.currentItem)
        NotificationCenter.default.post(name: .AVPlayerItemPlaybackStalled, object: item3)
        await finishPreparation(service)
        XCTAssertEqual(service.playbackGeneration, gen1 + 2)
    }
}

/// 所有访问由测试/服务的 MainActor 串行执行，父类的系统播放实现不参与命令测试。
private final class ControlledQueuePlayer: AVQueuePlayer {
    private var heldItem: AVPlayerItem?
    var playCalls = 0
    var seekTargets: [Double] = []
    var playheadSeconds: Double = 0
    var automaticallyCompletesSeeks = true
    private var pendingSeekCompletions: [@Sendable (Bool) -> Void] = []
    private var simulatedTimeControlStatus: AVPlayer.TimeControlStatus = .paused
    private var requestedRate: Float = 0

    override var currentItem: AVPlayerItem? { heldItem }
    override var timeControlStatus: AVPlayer.TimeControlStatus { simulatedTimeControlStatus }
    override var rate: Float {
        get { requestedRate }
        set { requestedRate = newValue }
    }
    override func insert(_ item: AVPlayerItem, after afterItem: AVPlayerItem?) { heldItem = item }
    override func removeAllItems() { heldItem = nil }
    override func play() { playCalls += 1 }
    override func pause() { requestedRate = 0 }
    override func currentTime() -> CMTime { CMTime(seconds: playheadSeconds, preferredTimescale: 600) }
    override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime) {
        seekTargets.append(time.seconds)
        playheadSeconds = time.seconds
    }
    override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime,
                       completionHandler: @escaping @Sendable (Bool) -> Void) {
        seekTargets.append(time.seconds)
        playheadSeconds = time.seconds
        if automaticallyCompletesSeeks {
            completionHandler(true)
        } else {
            pendingSeekCompletions.append(completionHandler)
        }
    }
    func completeNextSeek() -> Bool {
        guard !pendingSeekCompletions.isEmpty else { return false }
        pendingSeekCompletions.removeFirst()(true)
        return true
    }
    func publishTimeControlStatus(_ status: AVPlayer.TimeControlStatus) {
        willChangeValue(forKey: "timeControlStatus")
        simulatedTimeControlStatus = status
        didChangeValue(forKey: "timeControlStatus")
    }
}

private final class SeekableTestPlayerItem: AVPlayerItem {
    override var status: AVPlayerItem.Status { .readyToPlay }
    override var duration: CMTime { CMTime(seconds: 180, preferredTimescale: 600) }
    override var seekableTimeRanges: [NSValue] {
        [NSValue(timeRange: CMTimeRange(start: .zero, duration: CMTime(seconds: 180, preferredTimescale: 600)))]
    }
}

/// 故意不响应 Task.cancel，证明恢复入口还有 token/取消守卫，而非只依赖 sleep 抛错。
private actor ControlledRecoverySleep {
    nonisolated let entered = XCTestExpectation(description: "recovery delay entered")
    private var continuation: CheckedContinuation<Void, Never>?
    func sleep() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            entered.fulfill()
        }
    }
    func release() {
        continuation?.resume()
        continuation = nil
    }
}
