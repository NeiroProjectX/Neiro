import AVFoundation
import Observation
import SwiftData
import XCTest
@testable import Neiro

@MainActor
final class SleepTimerIntegrationTests: XCTestCase {
    func testCancelClearsEveryModeWithoutStoppingPlaybackAndAllowsReset() async throws {
        for mode in 0..<3 {
            let harness = Harness()
            defer { harness.service.stopPlayback() }
            harness.service.playQueue(harness.tracks)
            await harness.ready()
            if mode == 1 {
                harness.service.setStopAfterCurrentTrack()
            } else {
                harness.service.setSleepTimer(minutes: 15, finishCurrentTrack: mode == 2)
                if mode == 2 {
                    harness.now = try XCTUnwrap(harness.service.sleepDeadline)
                    XCTAssertFalse(harness.service.checkSleepDeadline())
                    XCTAssertTrue(harness.service.sleepTimerState.isWaitingForTrackEnd)
                }
            }
            harness.service.cancelSleepTimer()
            XCTAssertEqual(harness.service.sleepTimerState, .inactive)
            XCTAssertNil(harness.service.sleepDeadline)
            XCTAssertFalse(harness.service.stopAfterCurrentTrack)
            XCTAssertTrue(harness.service.wantsToPlay)
            harness.now = harness.now.addingTimeInterval(2 * 3600)
            XCTAssertFalse(harness.service.checkSleepDeadline(), "取消后旧截止时间不能再次触发停止")
            harness.endCurrentItem()
            await harness.ready()
            XCTAssertEqual(harness.service.currentTrack?.id, "second", "取消曲末停止后应正常续播")
            harness.service.setSleepTimer(minutes: 20)
            XCTAssertNotNil(harness.service.sleepDeadline)
        }
    }

    func testImmediateDeadlineAtNaturalEndRecordsOneCompletionAndClearsCheckpoint() async throws {
        let harness = Harness()
        defer { harness.service.stopPlayback() }
        let persistence = try harness.attachPersistence()
        await harness.startWithCheckpoint()
        let before = await persistence.checkpoints.fetch(workID: 1, trackHash: "100/0")
        XCTAssertNotNil(before)
        harness.service.setSleepTimer(minutes: 15)
        harness.now = try XCTUnwrap(harness.service.sleepDeadline)
        let playCalls = harness.player.playCalls

        harness.endCurrentItem()
        await harness.service.waitForPendingPersistence()

        XCTAssertEqual(harness.player.playCalls, playCalls)
        try await assertOneCompletedTrack(harness, persistence: persistence)
    }

    func testDeadlineCrossedAfterCompletionBeforeAutoAdvanceDoesNotRecordStoppedOrPlayNext() async throws {
        let harness = Harness()
        defer { harness.service.stopPlayback() }
        let persistence = try harness.attachPersistence()
        await harness.startWithCheckpoint()
        harness.service.setSleepTimer(minutes: 15)
        let deadline = try XCTUnwrap(harness.service.sleepDeadline)
        harness.now = deadline.addingTimeInterval(-1)
        harness.onPersistenceEvent = { [weak harness] event in
            if case .trackEnded = event { harness?.now = deadline }
        }
        let playCalls = harness.player.playCalls

        harness.endCurrentItem()
        await harness.service.waitForPendingPersistence()

        XCTAssertEqual(harness.player.playCalls, playCalls)
        try await assertOneCompletedTrack(harness, persistence: persistence)
    }

    func testOrdinaryTimerExpiryRemainsIncompleteAndPreservesCheckpoint() async throws {
        let harness = Harness()
        defer { harness.service.stopPlayback() }
        let persistence = try harness.attachPersistence()
        await harness.startWithCheckpoint()
        harness.service.setSleepTimer(minutes: 15)
        harness.now = try XCTUnwrap(harness.service.sleepDeadline)

        XCTAssertTrue(harness.service.checkSleepDeadline())
        await harness.service.waitForPendingPersistence()

        XCTAssertEqual(harness.terminalEvents, ["stopped"])
        let history = await persistence.store.fetchHistory(workID: 1)
        XCTAssertEqual(history?.completed, false)
        let sessions = await persistence.store.fetchRecentSessions()
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.isClosed, true)
        XCTAssertEqual(sessions.first?.completed, false)
        let checkpoint = await persistence.checkpoints.fetch(workID: 1, trackHash: "100/0")
        XCTAssertNotNil(checkpoint)
    }

    func testABRestartBeforeDeadlineDoesNotPrematurelyCompleteSession() async throws {
        let harness = Harness()
        defer { harness.service.stopPlayback() }
        let persistence = try harness.attachPersistence()
        await harness.startWithCheckpoint()
        harness.service.setSleepTimer(minutes: 15)
        let slice = try XCTUnwrap(Slice.validated(a: 10_000, b: 20_000, durationMs: 180_000))
        XCTAssertTrue(harness.service.setABLoop(slice: slice))

        harness.endCurrentItem()
        await harness.ready()
        await harness.service.waitForPendingPersistence()

        XCTAssertTrue(harness.terminalEvents.isEmpty)
        XCTAssertEqual(harness.service.currentTrack?.id, "first")
        XCTAssertTrue(harness.service.abLoopActive)
        let sessions = await persistence.store.fetchRecentSessions()
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.isClosed, false)
        XCTAssertEqual(sessions.first?.completed, false)
        let checkpoint = await persistence.checkpoints.fetch(workID: 1, trackHash: "100/0")
        XCTAssertNotNil(checkpoint)
    }

    private func assertOneCompletedTrack(_ harness: Harness, persistence: SleepPersistenceFixture) async throws {
        XCTAssertEqual(harness.terminalEvents, ["trackEnded"])
        XCTAssertNil(harness.service.currentTrack)
        XCTAssertFalse(harness.service.wantsToPlay)
        XCTAssertEqual(harness.service.persistenceFailureCount, 0)
        let history = await persistence.store.fetchHistory(workID: 1)
        XCTAssertEqual(history?.completed, true)
        XCTAssertEqual(history?.playCount, 1)
        let sessions = await persistence.store.fetchRecentSessions()
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.isClosed, true)
        XCTAssertEqual(sessions.first?.completed, true)
        let checkpoint = await persistence.checkpoints.fetch(workID: 1, trackHash: "100/0")
        XCTAssertNil(checkpoint)
    }

    func test45MinuteCountdownFinishesTrackStartedAt40MinutesWithoutPlayingNext() async throws {
        let harness = Harness()
        defer { harness.service.stopPlayback() }
        harness.service.playQueue(harness.tracks)
        await harness.ready()
        let startedAt = harness.now
        harness.service.setSleepTimer(minutes: 45, finishCurrentTrack: true)
        harness.now = startedAt.addingTimeInterval(40 * 60)
        harness.endCurrentItem()
        await harness.ready()
        XCTAssertEqual(harness.service.currentTrack?.id, "second")
        XCTAssertNotNil(harness.service.sleepDeadline)

        harness.now = startedAt.addingTimeInterval(45 * 60)
        XCTAssertFalse(harness.service.checkSleepDeadline())
        XCTAssertEqual(harness.service.sleepTimerState, .waitingForTrackEnd(trackID: "second", deadlineElapsed: true))
        XCTAssertTrue(harness.service.wantsToPlay)
        harness.service.setLoopMode(.single)
        let playCalls = harness.player.playCalls
        harness.now = startedAt.addingTimeInterval(60 * 60)
        harness.endCurrentItem()
        XCTAssertEqual(harness.player.playCalls, playCalls)
        XCTAssertNil(harness.service.currentTrack)
        XCTAssertFalse(harness.service.wantsToPlay)
        XCTAssertEqual(harness.service.sleepTimerState, .inactive)
    }

    func testNaturalEndRechecksDeadlineBeforeAdvancingQueue() async {
        let harness = Harness()
        defer { harness.service.stopPlayback() }
        harness.service.playQueue(harness.tracks)
        await harness.ready()
        harness.service.setSleepTimer(minutes: 15, finishCurrentTrack: true)
        harness.now = harness.now.addingTimeInterval(15 * 60)
        harness.endCurrentItem()
        XCTAssertNil(harness.service.currentTrack)
        XCTAssertEqual(harness.service.sleepTimerState, .inactive)
    }

    func testEditingFinishOptionPreservesImminentDeadlineAndCanRemoveGraceAfterExpiry() async throws {
        let harness = Harness()
        defer { harness.service.stopPlayback() }
        _ = try harness.attachPersistence()
        harness.service.playQueue(harness.tracks)
        await harness.ready()
        harness.service.setSleepTimer(minutes: 15)
        let original = try XCTUnwrap(harness.service.sleepDeadline)
        harness.now = original.addingTimeInterval(-1)
        harness.service.setSleepTimerFinishCurrentTrack(true)
        XCTAssertEqual(harness.service.sleepDeadline, original)
        harness.now = original
        harness.service.checkSleepDeadline()
        XCTAssertTrue(harness.service.sleepTimerState.isWaitingForTrackEnd)
        harness.service.setSleepTimerFinishCurrentTrack(false)
        // 取消曲末宽限与普通到点同语义：结算这一段收听并暂停，但不拆掉播放器。
        // 旧实现走 `stopPlayback()`，队列与曲目被清空，与 9839ba4 声称的行为自相矛盾。
        XCTAssertEqual(harness.service.currentTrack?.id, "first")
        XCTAssertEqual(harness.service.queue.map(\.id), ["first", "second", "third"])
        XCTAssertEqual(harness.service.sleepTimerState, .inactive)
        XCTAssertFalse(harness.service.wantsToPlay)
        XCTAssertFalse(harness.service.isPlaying)
        XCTAssertEqual(harness.terminalEvents, ["stopped"])
        // 只是暂停：再点一次继续必须真的能恢复播放意图。
        harness.service.play()
        XCTAssertTrue(harness.service.wantsToPlay)
        XCTAssertEqual(harness.service.currentTrack?.id, "first")
    }

    func testWallClockTimerExpiresWithoutAnAudioProgressCallback() async {
        let harness = Harness()
        defer { harness.service.stopPlayback() }
        harness.now = Date().addingTimeInterval(-59.8)
        harness.service.setSleepTimer(minutes: 1)
        harness.now = harness.now.addingTimeInterval(61)
        let expired = expectation(description: "wall clock expiry")
        withObservationTracking {
            _ = harness.service.sleepTimerState
        } onChange: {
            expired.fulfill()
        }
        await fulfillment(of: [expired], timeout: 2)
        XCTAssertEqual(harness.service.sleepTimerState, .inactive)
    }

    func testStandaloneFinishAndExpiredCountdownLeaveABLoopOnlyWhenWaiting() async throws {
        let harness = Harness()
        defer { harness.service.stopPlayback() }
        harness.service.playQueue(harness.tracks)
        await harness.ready()
        let slice = try XCTUnwrap(Slice.validated(a: 10_000, b: 20_000, durationMs: 180_000))
        XCTAssertTrue(harness.service.setABLoop(slice: slice))
        harness.service.setSleepTimer(minutes: 15, finishCurrentTrack: true)
        XCTAssertTrue(harness.service.abLoopActive)
        harness.now = harness.now.addingTimeInterval(15 * 60)
        harness.service.checkSleepDeadline()
        XCTAssertFalse(harness.service.abLoopActive)
        XCTAssertFalse(harness.service.setABLoop(slice: slice))
        harness.service.cancelSleepTimer()
        XCTAssertTrue(harness.service.setABLoop(slice: slice))
        harness.service.setStopAfterCurrentTrack()
        XCTAssertFalse(harness.service.abLoopActive)
        harness.service.setLoopMode(.single)
        harness.endCurrentItem()
        XCTAssertNil(harness.service.currentTrack)
    }

    func testManualNextCancelsWaitingAndIgnoresLateOldItemEnd() async throws {
        let harness = Harness()
        defer { harness.service.stopPlayback() }
        harness.service.playQueue(harness.tracks)
        await harness.ready()
        let oldItem = try XCTUnwrap(harness.player.currentItem)
        harness.service.setStopAfterCurrentTrack()
        harness.service.playNext()
        await harness.ready()
        XCTAssertEqual(harness.service.sleepTimerState, .inactive)
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: oldItem)
        XCTAssertEqual(harness.service.currentTrack?.id, "second")
        harness.endCurrentItem()
        await harness.ready()
        XCTAssertEqual(harness.service.currentTrack?.id, "third")
        XCTAssertTrue(harness.service.wantsToPlay)
    }

    func testRemovingCurrentTrackCancelsWaitingButReorderingDoesNot() async {
        let harness = Harness()
        defer { harness.service.stopPlayback() }
        harness.service.playQueue(harness.tracks)
        await harness.ready()
        harness.service.setStopAfterCurrentTrack()
        harness.service.moveQueue(from: IndexSet(integer: 0), to: 2)
        XCTAssertEqual(harness.service.sleepTimerState, .waitingForTrackEnd(trackID: "first", deadlineElapsed: false))
        harness.service.removeFromQueue(at: harness.service.currentIndex)
        await harness.ready()
        XCTAssertEqual(harness.service.sleepTimerState, .inactive)
        XCTAssertEqual(harness.service.currentTrack?.id, "third")
    }

    func testPauseResumeAndFailedItemRebuildPreserveWaiting() async throws {
        let harness = Harness()
        defer { harness.service.stopPlayback() }
        harness.service.playQueue(harness.tracks)
        await harness.ready()
        harness.service.setStopAfterCurrentTrack()
        harness.service.pause()
        harness.service.play()
        XCTAssertTrue(harness.service.sleepTimerState.isWaitingForTrackEnd)
        let generation = harness.service.playbackGeneration
        harness.service.audioEffectsFailed(try XCTUnwrap(harness.player.currentItem), message: "测试失败")
        harness.service.play()
        await harness.ready()
        XCTAssertGreaterThan(harness.service.playbackGeneration, generation)
        XCTAssertTrue(harness.service.sleepTimerState.isWaitingForTrackEnd)
        harness.endCurrentItem()
        XCTAssertNil(harness.service.currentTrack)
    }

    func testMediaResetPreservesWaitingAndReplacementEndStops() async {
        let harness = Harness()
        defer { harness.service.stopPlayback() }
        harness.service.playQueue(harness.tracks)
        await harness.ready()
        harness.service.setStopAfterCurrentTrack()
        harness.service.rebuildCurrentItemAfterMediaReset(allowResume: true)
        await harness.ready()
        XCTAssertTrue(harness.service.sleepTimerState.isWaitingForTrackEnd)
        harness.endCurrentItem()
        XCTAssertNil(harness.service.currentTrack)
    }

    /// 到期这一刻的 `play()` 被到期处理吞掉（不能出声），但**播放器不被拆掉**：
    /// 定时睡眠的语义只是"停在这里"，曲目与位置要留给人接着听。
    /// 旧实现走整场停止，会清空队列与曲目（迷你播放器随之消失），用户想接着听只能
    /// 从头再找一遍——那不是定时睡眠该有的样子。
    func testExpiredImmediateTimerStopsSoundButKeepsPlayerResumable() async {
        let harness = Harness()
        defer { harness.service.stopPlayback() }
        harness.service.playQueue(harness.tracks)
        await harness.ready()
        harness.service.setSleepTimer(minutes: 15)
        harness.service.pause()
        let playCalls = harness.player.playCalls
        harness.now = harness.now.addingTimeInterval(15 * 60)
        harness.service.play()
        XCTAssertEqual(harness.player.playCalls, playCalls)
        XCTAssertEqual(harness.service.sleepTimerState, .inactive)
        // 关键差别：曲目还在，播放意图是"暂停"而不是被清空。
        XCTAssertEqual(harness.service.currentTrack?.id, "first")
        XCTAssertFalse(harness.service.wantsToPlay)
        // 再点一次继续：定时器已失效，这次必须真的能恢复播放意图。
        harness.service.play()
        XCTAssertTrue(harness.service.wantsToPlay)
    }

    func testCancelPreventsExpiryAndStopClearsPlan() async {
        let harness = Harness()
        defer { harness.service.stopPlayback() }
        harness.service.playQueue(harness.tracks)
        await harness.ready()
        harness.service.setSleepTimer(minutes: 15, finishCurrentTrack: true)
        harness.service.cancelSleepTimer()
        harness.now = harness.now.addingTimeInterval(15 * 60)
        XCTAssertFalse(harness.service.checkSleepDeadline())
        XCTAssertTrue(harness.service.wantsToPlay)
        harness.service.setStopAfterCurrentTrack()
        harness.service.stop()
        XCTAssertEqual(harness.service.sleepTimerState, .inactive)
    }

    func testExtendingOrSwitchingTimerDuringFadeoutRestoresVolumeImmediately() async throws {
        let harness = Harness()
        defer { harness.service.stopPlayback() }
        harness.service.playQueue(harness.tracks)
        await harness.ready()
        harness.service.setVolume(0.8)

        harness.service.setSleepTimer(minutes: 15)
        var deadline = try XCTUnwrap(harness.service.sleepDeadline)
        harness.now = deadline.addingTimeInterval(-10)
        XCTAssertFalse(harness.service.checkSleepDeadline())
        XCTAssertLessThan(harness.player.volume, 0.05)

        harness.service.setSleepTimer(minutes: 15)
        XCTAssertEqual(harness.player.volume, 0.8, accuracy: 0.001)

        deadline = try XCTUnwrap(harness.service.sleepDeadline)
        harness.now = deadline.addingTimeInterval(-10)
        XCTAssertFalse(harness.service.checkSleepDeadline())
        XCTAssertLessThan(harness.player.volume, 0.05)

        harness.service.setSleepTimer(date: harness.now.addingTimeInterval(30 * 60))
        XCTAssertEqual(harness.player.volume, 0.8, accuracy: 0.001)

        deadline = try XCTUnwrap(harness.service.sleepDeadline)
        harness.now = deadline.addingTimeInterval(-10)
        XCTAssertFalse(harness.service.checkSleepDeadline())
        XCTAssertLessThan(harness.player.volume, 0.05)

        harness.service.setStopAfterCurrentTrack()
        XCTAssertEqual(harness.player.volume, 0.8, accuracy: 0.001)
    }

    func testSleepTimerExpiryPausesBeforeRestoringVolume() async throws {
        let harness = Harness()
        defer { harness.service.stopPlayback() }
        harness.service.playQueue(harness.tracks)
        await harness.ready()
        harness.service.setVolume(0.8)
        harness.service.setSleepTimer(minutes: 15)

        let deadline = try XCTUnwrap(harness.service.sleepDeadline)
        harness.now = deadline.addingTimeInterval(-5)
        XCTAssertFalse(harness.service.checkSleepDeadline())
        let fadedVolume = harness.player.volume
        XCTAssertLessThan(fadedVolume, 0.05)

        harness.player.clearRecordedCommands()
        harness.now = deadline
        XCTAssertTrue(harness.service.checkSleepDeadline())

        let volumeAtPause = try XCTUnwrap(harness.player.volumeAtFirstPause)
        XCTAssertEqual(volumeAtPause, fadedVolume, accuracy: 0.001)
        XCTAssertLessThan(Double(volumeAtPause), 0.1)
        let pauseIndex = try XCTUnwrap(harness.player.commands.firstIndex {
            if case .pause = $0 { return true }
            return false
        })
        let restoreIndex = try XCTUnwrap(harness.player.commands.firstIndex {
            if case .setVolume(let value) = $0 { return abs(value - 0.8) < 0.001 }
            return false
        })
        XCTAssertLessThan(pauseIndex, restoreIndex)
        XCTAssertEqual(harness.player.volume, 0.8, accuracy: 0.001)
        XCTAssertEqual(harness.service.sleepTimerState, .inactive)
        XCTAssertFalse(harness.service.isPlaying)
        XCTAssertFalse(harness.service.wantsToPlay)
        XCTAssertEqual(harness.service.currentTrack?.id, "first")
    }

    func testStopAndStopPlaybackDuringFadeoutPauseBeforeRestoringVolume() async throws {
        for clearQueue in [false, true] {
            let harness = Harness()
            defer { harness.service.stopPlayback() }
            harness.service.playQueue(harness.tracks)
            await harness.ready()
            harness.service.setVolume(0.8)
            harness.service.setSleepTimer(minutes: 15)

            let deadline = try XCTUnwrap(harness.service.sleepDeadline)
            harness.now = deadline.addingTimeInterval(-5)
            XCTAssertFalse(harness.service.checkSleepDeadline())
            let fadedVolume = harness.player.volume
            XCTAssertLessThan(fadedVolume, 0.05)

            harness.player.clearRecordedCommands()
            if clearQueue {
                harness.service.stopPlayback()
            } else {
                harness.service.stop()
            }

            let volumeAtPause = try XCTUnwrap(harness.player.volumeAtFirstPause)
            XCTAssertEqual(volumeAtPause, fadedVolume, accuracy: 0.001)
            XCTAssertLessThan(Double(volumeAtPause), 0.1)
            let pauseIndex = try XCTUnwrap(harness.player.commands.firstIndex {
                if case .pause = $0 { return true }
                return false
            })
            let restoreIndex = try XCTUnwrap(harness.player.commands.firstIndex {
                if case .setVolume(let value) = $0 { return abs(value - 0.8) < 0.001 }
                return false
            })
            XCTAssertLessThan(pauseIndex, restoreIndex)
            XCTAssertEqual(harness.player.volume, 0.8, accuracy: 0.001)
            XCTAssertEqual(harness.service.sleepTimerState, .inactive)
        }
    }

    func testTrackTransitionDuringFadeoutPreservesFadedVolume() async throws {
        let harness = Harness()
        defer { harness.service.stopPlayback() }
        harness.service.playQueue(harness.tracks)
        await harness.ready()
        harness.service.setVolume(0.8)
        harness.service.setSleepTimer(minutes: 15)

        let deadline = try XCTUnwrap(harness.service.sleepDeadline)
        harness.now = deadline.addingTimeInterval(-15)
        XCTAssertFalse(harness.service.checkSleepDeadline())
        let fadedVolume = harness.player.volume
        XCTAssertLessThan(fadedVolume, 0.1)

        harness.player.clearRecordedCommands()
        harness.endCurrentItem()
        await harness.ready()

        XCTAssertEqual(harness.service.currentTrack?.id, "second")
        XCTAssertEqual(harness.player.volume, fadedVolume, accuracy: 0.001)
        for command in harness.player.commands {
            if case .setVolume(let value) = command {
                XCTAssertLessThanOrEqual(value, fadedVolume + 0.001)
            }
        }
    }
}

@MainActor
private final class Harness {
    private let clock = SleepTestClock()
    var now: Date {
        get { clock.now }
        set { clock.now = newValue }
    }
    let player = SleepQueuePlayer()
    var persistenceEvents: [PlaybackCoordinatorEvent] = []
    var onPersistenceEvent: ((PlaybackCoordinatorEvent) -> Void)?
    lazy var service = AudioPlayerService(
        player: player, systemIntegrationEnabled: false,
        itemFactory: { _ in SleepPlayerItem(asset: AVMutableComposition()) },
        effectTrackLoader: { _ in .unsupported("测试仅记录播放命令") },
        sleepNow: { [clock] in clock.now })
    let tracks = ["first", "second", "third"].enumerated().map { index, id in
        AudioTrack(id: id, title: id, streamUrl: "https://example.invalid/audio", duration: 180,
                   workId: index + 1, hash: "100/\(index)",
                   mediaRoute: .asmrOne)
    }

    var terminalEvents: [String] {
        persistenceEvents.compactMap { event in
            switch event {
            case .trackEnded: return "trackEnded"
            case .stopped: return "stopped"
            default: return nil
            }
        }
    }

    func attachPersistence() throws -> SleepPersistenceFixture {
        let container = try ModelContainer(
            for: PlaybackCheckpoint.self, WorkPlaybackHistory.self, ListeningSession.self, PrivacyTombstone.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let store = PlaybackPersistenceStore(container: container)
        let checkpoints = PlaybackCheckpointStore(container: container, writer: store)
        service.persistenceCoordinator = PlaybackPersistenceCoordinator(store: store, checkpointStore: checkpoints)
        service.persistenceEventObserver = { [weak self] event in
            self?.persistenceEvents.append(event)
            self?.onPersistenceEvent?(event)
        }
        return SleepPersistenceFixture(store: store, checkpoints: checkpoints)
    }

    func startWithCheckpoint() async {
        service.playQueue(tracks)
        await ready()
        service.seek(to: 42)
        await ready()
        await service.waitForPendingPersistence()
    }

    func ready() async {
        await service.itemPreparationTask?.value
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func endCurrentItem() {
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: player.currentItem)
    }
}

private struct SleepPersistenceFixture {
    let store: PlaybackPersistenceStore
    let checkpoints: PlaybackCheckpointStore
}

@MainActor
private final class SleepTestClock {
    var now = Date()
}

private final class SleepPlayerItem: AVPlayerItem {
    override var status: AVPlayerItem.Status { .readyToPlay }
    override var duration: CMTime { CMTime(seconds: 180, preferredTimescale: 600) }
    override var seekableTimeRanges: [NSValue] {
        [NSValue(timeRange: CMTimeRange(start: .zero, duration: duration))]
    }
}

private final class SleepQueuePlayer: AVQueuePlayer {
    enum Command: Equatable {
        case pause(volume: Float)
        case setVolume(Float)
    }
    private var heldItem: AVPlayerItem?
    private var requestedRate: Float = 0
    private(set) var playCalls = 0
    private(set) var volumesAtPause: [Float] = []
    var volumeAtFirstPause: Float? { volumesAtPause.first }
    private(set) var commands: [Command] = []
    override var currentItem: AVPlayerItem? { heldItem }
    override var rate: Float {
        get { requestedRate }
        set { requestedRate = newValue }
    }
    override var volume: Float {
        get { super.volume }
        set {
            super.volume = newValue
            commands.append(.setVolume(newValue))
        }
    }
    override func insert(_ item: AVPlayerItem, after afterItem: AVPlayerItem?) { heldItem = item }
    override func removeAllItems() { heldItem = nil }
    override func play() { playCalls += 1 }
    override func pause() {
        volumesAtPause.append(super.volume)
        commands.append(.pause(volume: super.volume))
        requestedRate = 0
    }
    override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime,
                       completionHandler: @escaping @Sendable (Bool) -> Void) {
        completionHandler(true)
    }
    func clearRecordedCommands() {
        commands.removeAll()
        volumesAtPause.removeAll()
    }
}
