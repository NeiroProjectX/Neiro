import XCTest
import AVFoundation
import SwiftData
@testable import Neiro

/// 验证持久化协调器的状态转换、计时、会话切分、恢复与 checkpoint。
/// 使用内存容器、UTC 日历和快照单调时钟，确保时间断言可重复。
final class PlaybackPersistenceCoordinatorTests: XCTestCase {

    /// 为协调器注入内存数据库和 UTC 统计日策略，隔离数据与时区差异。
    private func makeCoordinator() async throws -> (PlaybackPersistenceCoordinator, PlaybackPersistenceStore, PlaybackCheckpointStore) {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: PlaybackCheckpoint.self, WorkPlaybackHistory.self, ListeningSession.self, PrivacyTombstone.self,
            configurations: config
        )
        let store = PlaybackPersistenceStore(container: container)
        let cpStore = PlaybackCheckpointStore(container: container, writer: store)
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let statPolicy = StatisticsDayPolicy(calendar: utcCal)
        let coordinator = PlaybackPersistenceCoordinator(
            store: store,
            checkpointStore: cpStore,
            statisticsDayPolicy: statPolicy)
        return (coordinator, store, cpStore)
    }

    /// 创建内存持久化组件和 UTC 统计日策略。
    private func makeStoreCal() async throws -> (PlaybackPersistenceStore, PlaybackCheckpointStore, StatisticsDayPolicy) {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: PlaybackCheckpoint.self, WorkPlaybackHistory.self, ListeningSession.self, PrivacyTombstone.self,
            configurations: config
        )
        let store = PlaybackPersistenceStore(container: container)
        let cpStore = PlaybackCheckpointStore(container: container, writer: store)
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        return (store, cpStore, StatisticsDayPolicy(calendar: utcCal))
    }

    /// 唯一 suite 名（allocator 测试隔离，避免交叉污染）。
    private func uniqueSuite() -> String {
        "test.p4b0.allocator.\(UUID().uuidString)"
    }

    private func cleanup(_ suite: String) {
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    private func snap(generation: Int,
                      workID: Int = 1,
                      trackID: String = "1/f1",
                      trackHash: String = "1/f1",
                      trackTitle: String = "T",
                      workTitle: String = "W",
                      isActuallyPlaying: Bool = true,
                      position: Double = 0,
                      duration: Double = 300,
                      uptime: Int64 = 0,
                      wallDate: Date = Date(timeIntervalSince1970: 1000),
                      speed: Float = 1) -> PlaybackPlayerSnapshot {
        PlaybackPlayerSnapshot(generation: generation,
                               workID: workID,
                               trackID: trackID,
                               trackHash: trackHash,
                               trackTitle: trackTitle,
                               workTitle: workTitle,
                               isActuallyPlaying: isActuallyPlaying,
                               position: position,
                               duration: duration,
                               monotonicUptimeMs: uptime,
                               wallDate: wallDate,
                               speed: speed)
    }

    private let baseDate = Date(timeIntervalSince1970: 1705276800)

    /// 读取作品的 history tombstone revision，验证重复清理会推进 revision。
    private func fetchHistoryTombstoneRevision(container: ModelContainer, workID: Int) -> Int? {
        let context = ModelContext(container)
        let key = "history:work:\(workID)"
        let desc = FetchDescriptor<PrivacyTombstone>(predicate: #Predicate { $0.key == key })
        return try? context.fetch(desc).first?.revision
    }

    // MARK: - 状态机

    /// started 创建 active session，写 history(plays=1)，固化统计日。
    func testStartedCreatesActiveSession() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let active = await coordinator.isActive
        XCTAssertTrue(active)
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions[0].workID, 1)
        XCTAssertEqual(sessions[0].isClosed, false)
        XCTAssertEqual(sessions[0].trackCount, 1)
        XCTAssertEqual(sessions[0].statisticalDay, "2024-01-15", "统计日创建时固化")
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h?.playCount, 1, "started 标记 playCount+1")
        XCTAssertEqual(h?.totalListenSeconds, 0, "started 不累加时长")
    }

    /// prepared 不写持久化，state 保持 idle。
    func testPreparedDoesNotPersist() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.prepared(snap(generation: 1, wallDate: baseDate)))
        let active = await coordinator.isActive
        XCTAssertFalse(active, "prepared 不创建 session")
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 0, "prepared 不写 session")
        let h = await store.fetchHistory(workID: 1)
        XCTAssertNil(h, "prepared 不写 history")
    }

    /// stopped 关闭 session，state → idle。
    func testStoppedClosesSession() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.stopped(snap(generation: 2, isActuallyPlaying: false, uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        let active = await coordinator.isActive
        XCTAssertFalse(active, "stopped 关闭会话")
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions[0].isClosed, true)
    }

    /// paused 不关闭 session，state 保持 active。
    func testPausedDoesNotCloseSession() async throws {
        let (coordinator, _, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.paused(snap(generation: 2, isActuallyPlaying: false, uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        let active = await coordinator.isActive
        XCTAssertTrue(active, "paused 不关闭会话")
    }

    /// trackWillChange 关闭旧 session，state → idle。
    func testTrackWillChangeClosesSession() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.trackWillChange(snap(generation: 2, uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        let active = await coordinator.isActive
        XCTAssertFalse(active, "trackWillChange 关闭旧会话")
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions[0].isClosed, true)
    }

    /// trackEnded 关闭 session(completed=true) + 清 checkpoint。
    func testTrackEndedClosesSessionCompletedAndClearsCheckpoint() async throws {
        let (coordinator, store, cpStore) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, position: 0, uptime: 0, wallDate: baseDate)))
        let cp = await cpStore.fetch(workID: 1, trackHash: "1/f1")
        XCTAssertNotNil(cp, "started 应写 checkpoint")
        _ = await coordinator.apply(.trackEnded(snap(generation: 2, position: 300, duration: 300, uptime: 30000, wallDate: baseDate.addingTimeInterval(30))))
        let active = await coordinator.isActive
        XCTAssertFalse(active)
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions[0].isClosed, true)
        XCTAssertEqual(sessions[0].completed, true, "trackEnded completed=true")
        let cpAfter = await cpStore.fetch(workID: 1, trackHash: "1/f1")
        XCTAssertNil(cpAfter, "trackEnded 应清 checkpoint")
    }

    // MARK: - 计时口径

    /// tick 按单调时钟差累计实际收听时长。
    func testTickAccumulatesMonotonicDelta() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.tick(snap(generation: 2, uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(try XCTUnwrap(h?.totalListenSeconds), 1.0, accuracy: 0.01, "1 秒墙钟 delta 累计")
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions[0].listenSeconds, 1.0, accuracy: 0.01)
    }

    /// delta 按 monotonic uptime 计算，不按 wallDate（wallDate 跳变大但 uptime 小步前进）。
    func testMonotonicDeltaNotWallDateDelta() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        // uptime 前进 500ms，wallDate 前进 100s（若用 Date 推 elapsed 会错算 100s）
        _ = await coordinator.apply(.tick(snap(generation: 2, uptime: 500, wallDate: baseDate.addingTimeInterval(100))))
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(try XCTUnwrap(h?.totalListenSeconds), 0.5, accuracy: 0.01, "delta 按 monotonic uptime 计算，不按 wallDate")
    }

    /// seek 不累加跳过时长（重置 baseline）。
    func testSeekDoesNotAccumulateDelta() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.tick(snap(generation: 2, uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        _ = await coordinator.apply(.seekCommitted(snap(generation: 3, position: 50, uptime: 1500, wallDate: baseDate.addingTimeInterval(1.5))))
        _ = await coordinator.apply(.tick(snap(generation: 4, position: 50.5, uptime: 2000, wallDate: baseDate.addingTimeInterval(2))))
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(try XCTUnwrap(h?.totalListenSeconds), 1.5, accuracy: 0.01, "seek 不累计跳过时长，仅累计前后实际播放")
    }

    /// speed=2x 墙钟 1 秒 = 收听 1 秒，不乘 speed。
    func testSpeedNotMultiplied() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let s = PlaybackPlayerSnapshot(generation: 2, workID: 1, trackID: "1/f1",
                                       trackHash: "1/f1", trackTitle: "T", workTitle: "W",
                                       isActuallyPlaying: true, position: 2, duration: 300,
                                       monotonicUptimeMs: 1000, wallDate: baseDate.addingTimeInterval(1),
                                       speed: 2)
        _ = await coordinator.apply(.tick(s))
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(try XCTUnwrap(h?.totalListenSeconds), 1.0, accuracy: 0.01, "speed=2x 墙钟 1s = 收听 1s，不乘 2")
    }

    /// 暂停期间不累计（pause 重置 baseline，恢复后从新 baseline 算）。
    func testPauseDurationNotAccumulated() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.tick(snap(generation: 2, uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        _ = await coordinator.apply(.paused(snap(generation: 3, isActuallyPlaying: false, uptime: 2000, wallDate: baseDate.addingTimeInterval(2))))
        _ = await coordinator.apply(.tick(snap(generation: 4, uptime: 2500, wallDate: baseDate.addingTimeInterval(3))))
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(try XCTUnwrap(h?.totalListenSeconds), 1.5, accuracy: 0.01, "暂停期间不累计")
    }

    /// background flush 重置 baseline，恢复后不跨后台累计。
    func testBackgroundFlushResetsBaseline() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.tick(snap(generation: 2, uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        _ = await coordinator.apply(.background(snap(generation: 3, isActuallyPlaying: false, uptime: 2000, wallDate: baseDate.addingTimeInterval(2))))
        _ = await coordinator.apply(.tick(snap(generation: 4, uptime: 2500, wallDate: baseDate.addingTimeInterval(3))))
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(try XCTUnwrap(h?.totalListenSeconds), 1.5, accuracy: 0.01, "background 后不跨后台累计")
    }

    /// isActuallyPlaying=false 的 tick 不累计（缓冲/暂停期间）。
    func testTickNotPlayingDoesNotAccumulate() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.tick(snap(generation: 2, isActuallyPlaying: false, uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h?.totalListenSeconds, 0, "isActuallyPlaying=false 不累计")
    }

    // MARK: - 会话切分

    /// 切 work：close 旧 session + start 新 session。
    func testSplitOnWorkChange() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, workID: 1, trackHash: "1/f1", uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.started(snap(generation: 2, workID: 2, trackID: "2/f1", trackHash: "2/f1", uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 2, "切 work 应创建新 session")
        let closed = sessions.first { $0.workID == 1 }
        let active = sessions.first { $0.workID == 2 }
        XCTAssertEqual(closed?.isClosed, true, "旧 session 关闭")
        XCTAssertEqual(active?.isClosed, false, "新 session active")
    }

    /// 跨统计日切分（静默 < 1800 但跨自然日边界）。
    func testSplitOnCrossStatisticalDay() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        let day1 = Date(timeIntervalSince1970: 1705362600)
        let day2 = Date(timeIntervalSince1970: 1705363500)
        _ = await coordinator.apply(.started(snap(generation: 1, workID: 1, uptime: 0, wallDate: day1)))
        _ = await coordinator.apply(.started(snap(generation: 2, workID: 1, uptime: 900000, wallDate: day2)))
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 2, "跨统计日应切分（即使静默 < 1800）")
        let day1Session = sessions.first { $0.statisticalDay == "2024-01-15" }
        let day2Session = sessions.first { $0.statisticalDay == "2024-01-16" }
        XCTAssertNotNil(day1Session)
        XCTAssertNotNil(day2Session)
        XCTAssertEqual(day1Session?.isClosed, true)
    }

    /// 静默 > 1800 切分（同 work 同统计日）。
    func testSplitOnSilence() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        let date1 = baseDate
        let date2 = baseDate.addingTimeInterval(2000) // 静默 2000s > 1800
        _ = await coordinator.apply(.started(snap(generation: 1, workID: 1, uptime: 0, wallDate: date1)))
        _ = await coordinator.apply(.started(snap(generation: 2, workID: 1, uptime: 2000000, wallDate: date2)))
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 2, "静默>1800 应切分")
    }

    /// 同 work 连续短间隔 started 不切分（保持当前 session）。
    func testSameWorkContinuousStartedDoesNotSplit() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, workID: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.started(snap(generation: 2, workID: 1, uptime: 100, wallDate: baseDate.addingTimeInterval(0.1))))
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 1, "同 work 连续短间隔不切分")
    }

    // MARK: - generation 迟到丢弃

    /// generation < currentGeneration 的事件被丢弃。
    func testLateEventDropped() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 5, uptime: 0, wallDate: baseDate)))
        let outcome = await coordinator.apply(.tick(snap(generation: 3, uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        XCTAssertTrue(outcome.dropped, "迟到事件应被丢弃")
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h?.totalListenSeconds, 0, "迟到 tick 不应累计")
    }

    // MARK: - checkpoint

    /// started 写 checkpoint（初始位置）。
    func testCheckpointWrittenOnStarted() async throws {
        let (coordinator, _, cpStore) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, position: 10, uptime: 0, wallDate: baseDate)))
        let cp = await cpStore.fetch(workID: 1, trackHash: "1/f1")
        XCTAssertNotNil(cp, "started 应写 checkpoint")
        XCTAssertEqual(cp?.position, 10)
    }

    /// trackHash 为空时不写 checkpoint（与现有 forceSave 语义一致）。
    func testNoCheckpointWhenTrackHashNil() async throws {
        let (coordinator, _, cpStore) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, trackID: "", trackHash: "", position: 10, uptime: 0, wallDate: baseDate)))
        let cp = await cpStore.fetchLatest(workID: 1)
        XCTAssertNil(cp, "trackHash 为空不写 checkpoint")
    }

    // MARK: - 会话恢复

    /// recoverActiveSessions 关闭超时（>1800）的 active session。
    func testRecoverActiveSessionsClosesStale() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let now = baseDate.addingTimeInterval(2000) // 2000s 后 > 1800
        let closed = await coordinator.recoverActiveSessions(now: now)
        XCTAssertEqual(closed.count, 1, "超时 active session 应被关闭")
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions[0].isClosed, true)
    }

    /// recoverActiveSessions 保留未超时的 active session（续写）。
    func testRecoverActiveSessionsKeepsRecent() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let now = baseDate.addingTimeInterval(100) // 100s < 1800
        let closed = await coordinator.recoverActiveSessions(now: now)
        XCTAssertEqual(closed.count, 0, "未超时 session 应保留")
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions[0].isClosed, false, "未超时 session 保持 active")
    }

    // MARK: - 部分持久化失败的结果

    /// started 成功返回 isFullySuccessful（history + session 无错误）。
    func testStartedOutcomeFullySuccessful() async throws {
        let (coordinator, _, _) = try await makeCoordinator()
        let outcome = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        XCTAssertTrue(outcome.isFullySuccessful, "started 应完全成功")
        XCTAssertFalse(outcome.dropped)
        XCTAssertNotNil(outcome.checkpointApplied, "有 checkpoint store 应返回非 nil")
    }

    /// 未注入 checkpoint store 时，断点仍通过统一持久化 store 写入并报告成功。
    func testNilCheckpointStoreOutcome() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: PlaybackCheckpoint.self, WorkPlaybackHistory.self, ListeningSession.self, PrivacyTombstone.self,
            configurations: config
        )
        let store = PlaybackPersistenceStore(container: container)
        let coordinator = PlaybackPersistenceCoordinator(store: store, checkpointStore: nil)
        let outcome = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        XCTAssertTrue(outcome.isFullySuccessful)
        XCTAssertEqual(outcome.checkpointApplied, true, "P4D checkpoint 经 store 写，应成功")
    }

    // MARK: - generation 与 revision 分离

    /// 同一 generation 内的连续 tick 均累计，revision 独立递增。
    func testSameGenerationConsecutiveTicksAccumulate() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.tick(snap(generation: 1, uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        _ = await coordinator.apply(.tick(snap(generation: 1, uptime: 2000, wallDate: baseDate.addingTimeInterval(2))))
        _ = await coordinator.apply(.tick(snap(generation: 1, uptime: 3000, wallDate: baseDate.addingTimeInterval(3))))
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(try XCTUnwrap(h?.totalListenSeconds), 3.0, accuracy: 0.01, "同 generation 3 个 tick 都应累计")
    }

    /// 同一 generation 内 pause 和 seek 快照仍可更新持久化状态。
    func testSameGenerationPauseAndSeekSnapshotsUpdate() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, position: 0, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.seekCommitted(snap(generation: 1, isActuallyPlaying: false, position: 50, uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        _ = await coordinator.apply(.paused(snap(generation: 1, isActuallyPlaying: false, position: 60, uptime: 2000, wallDate: baseDate.addingTimeInterval(2))))
        let h = await store.fetchHistory(workID: 1)
        XCTAssertNotNil(h)
        XCTAssertEqual(h?.lastPosition, 60, "pause 快照应覆盖 position（同 generation 也能更新）")
    }

    // MARK: - 结算末段播放时长

    /// 暂停事件会结算上次 tick 之后仍在播放的时长。
    func testFlushSettlesPendingDeltaOnPause() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.tick(snap(generation: 2, uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        // pause 前 isActuallyPlaying=true（默认），末段 delta = 1500-1000 = 500ms
        _ = await coordinator.apply(.paused(snap(generation: 3, uptime: 1500, wallDate: baseDate.addingTimeInterval(1.5))))
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(try XCTUnwrap(h?.totalListenSeconds), 1.5, accuracy: 0.01, "pause 应结算末段 0.5s（1s tick + 0.5s 末段）")
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions[0].listenSeconds, 1.5, accuracy: 0.01, "session 也应含末段 0.5s")
    }

    /// 停止事件会结算上次 tick 后的播放时长。
    func testFlushSettlesPendingDeltaOnStop() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.tick(snap(generation: 2, uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        _ = await coordinator.apply(.stopped(snap(generation: 3, uptime: 1500, wallDate: baseDate.addingTimeInterval(1.5))))
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(try XCTUnwrap(h?.totalListenSeconds), 1.5, accuracy: 0.01, "stop 应结算末段 0.5s")
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions[0].listenSeconds, 1.5, accuracy: 0.01)
    }

    /// 切轨事件会结算旧音轨末段的播放时长。
    func testFlushSettlesPendingDeltaOnTrackWillChange() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.tick(snap(generation: 2, uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        _ = await coordinator.apply(.trackWillChange(snap(generation: 3, uptime: 1500, wallDate: baseDate.addingTimeInterval(1.5))))
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(try XCTUnwrap(h?.totalListenSeconds), 1.5, accuracy: 0.01, "trackWillChange 应结算末段 0.5s")
    }

    /// 进入后台时会结算上次 tick 后的播放时长。
    func testFlushSettlesPendingDeltaOnBackground() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.tick(snap(generation: 2, uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        _ = await coordinator.apply(.background(snap(generation: 3, uptime: 1500, wallDate: baseDate.addingTimeInterval(1.5))))
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(try XCTUnwrap(h?.totalListenSeconds), 1.5, accuracy: 0.01, "background 应结算末段 0.5s")
    }

    /// 若事件前未实际播放，flush 不应结算末段时长。
    func testFlushNotPlayingDoesNotSettle() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.tick(snap(generation: 2, uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        // 事件前未播放，不结算末段时长。
        _ = await coordinator.apply(.paused(snap(generation: 3, isActuallyPlaying: false, uptime: 1500, wallDate: baseDate.addingTimeInterval(1.5))))
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(try XCTUnwrap(h?.totalListenSeconds), 1.0, accuracy: 0.01, "notPlaying 不应结算末段")
    }

    /// 单调时钟回拨时不累计负时长。
    func testFlushUptimeRollbackDoesNotAccumulate() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.tick(snap(generation: 2, uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        // 回拨后的 uptime 低于基线，不应产生负时长。
        _ = await coordinator.apply(.paused(snap(generation: 3, uptime: 800, wallDate: baseDate.addingTimeInterval(1.5))))
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(try XCTUnwrap(h?.totalListenSeconds), 1.0, accuracy: 0.01, "uptime 回拨不累计负 delta")
    }

    // MARK: - 仅在持久化成功后推进状态

    /// 持久化失败时 started 不应将协调器状态推进到 active。
    func testStartFailureDoesNotAdvanceState() async throws {
        let store = PlaybackPersistenceStore(container: nil)
        let coordinator = PlaybackPersistenceCoordinator(store: store, checkpointStore: nil)
        let outcome = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        XCTAssertFalse(outcome.sessionApplied, "nil store start 失败应 sessionApplied=false")
        let active = await coordinator.isActive
        XCTAssertFalse(active, "start 失败不应推进 state 到 active")
    }

    // MARK: - checkpoint 写入与清理结果

    /// 有效 store 的 checkpoint 写入报告成功。
    func testCheckpointSaveReturnsTrueOnValidStore() async throws {
        let (coordinator, _, _) = try await makeCoordinator()
        let outcome = await coordinator.apply(.started(snap(generation: 1, trackHash: "1/f1", uptime: 0, wallDate: baseDate)))
        XCTAssertEqual(outcome.checkpointApplied, true, "有效 store checkpoint save 应 true")
    }

    /// 存储容器不可用时，checkpoint 写入报告失败。
    func testCheckpointWriteFailsOnNilStore() async throws {
        let store = PlaybackPersistenceStore(container: nil)
        let status = await store.applyCheckpointWrite(snapshot: PlaybackCheckpointSnapshot(
            workID: 1, trackHash: "1/f1", trackTitle: "T", position: 0, duration: 0,
            queueIndex: 0, revision: 1, capturedAt: baseDate))
        XCTAssertEqual(status, .failed, "store nil container checkpoint write 应 failed")
    }

    /// 音轨结束后，有效 store 会成功清除 checkpoint。
    func testCheckpointClearReturnsTrueOnValidStore() async throws {
        let (coordinator, _, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, trackHash: "1/f1", uptime: 0, wallDate: baseDate)))
        let outcome = await coordinator.apply(.trackEnded(snap(generation: 2, trackHash: "1/f1", uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        XCTAssertEqual(outcome.checkpointApplied, true, "trackEnded clear 应 true")
    }

    /// 存储容器不可用时，checkpoint 清除报告失败。
    func testCheckpointClearFailsOnNilStore() async throws {
        let store = PlaybackPersistenceStore(container: nil)
        let status = await store.applyCheckpointClear(workID: 1, trackHash: "1/f1", revision: 1)
        XCTAssertEqual(status, .failed, "store nil container checkpoint clear 应 failed")
    }

    /// 缺少 writer 时 checkpoint 保存失败关闭，不绕过 writer 独立写入。
    func testCheckpointStoreWriterNilFailClosedSave() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: PlaybackCheckpoint.self, WorkPlaybackHistory.self, ListeningSession.self, PrivacyTombstone.self, configurations: config)
        let cpStore = PlaybackCheckpointStore(container: container, writer: nil)
        let snap = PlaybackCheckpointSnapshot(workID: 1, trackHash: "1/f1", trackTitle: "T",
                                             position: 0, duration: 0, queueIndex: 0,
                                             revision: 1, capturedAt: baseDate)
        let ok = await cpStore.saveCheckpoint(snapshot: snap)
        XCTAssertFalse(ok, "writer nil 时 saveCheckpoint 应 fail-closed false")
    }

    /// 缺少 writer 时 checkpoint 清除失败关闭。
    func testCheckpointStoreWriterNilFailClosedClear() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: PlaybackCheckpoint.self, WorkPlaybackHistory.self, ListeningSession.self, PrivacyTombstone.self, configurations: config)
        let cpStore = PlaybackCheckpointStore(container: container, writer: nil)
        let ok = await cpStore.clearCheckpoint(workID: 1, trackHash: "1/f1", revision: 1)
        XCTAssertFalse(ok, "writer nil 时 clearCheckpoint 应 fail-closed false")
    }

    // MARK: - 恢复时续接 revision

    /// 恢复时从已有 session revision 继续递增，再关闭过期会话。
    func testRecoverRevisionContinuation() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        // 直接插入 revision=20 的 active session
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "pre-existing",
                                        startedAt: baseDate, statisticalDay: "2024-01-15",
                                        initialTrackCount: 1, revision: 20))
        // 恢复时应从已有 revision 继续递增，再成功关闭会话。
        let closed = await coordinator.recoverActiveSessions(now: baseDate.addingTimeInterval(2000))
        XCTAssertEqual(closed, ["pre-existing"], "超时 session 应被关闭")
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions[0].revision, 21, "close revision 应为 21（续接 20）")
        XCTAssertEqual(sessions[0].isClosed, true)
    }

    /// 无存储记录时恢复操作不报告已关闭的会话。
    func testRecoverCloseFailureNotReturnedOnNilStore() async {
        let store = PlaybackPersistenceStore(container: nil)
        let coordinator = PlaybackPersistenceCoordinator(store: store, checkpointStore: nil)
        let closed = await coordinator.recoverActiveSessions(now: Date(timeIntervalSince1970: 1000))
        XCTAssertEqual(closed, [], "nil store 无 active session，closed 应空")
    }

    // MARK: - 无 trackHash 时使用 trackID 识别音轨

    /// 同一作品没有 trackHash 时，trackID 仍能识别切轨并避免累计旧轨时长。
    func testNilHashSwitchTrackDoesNotAccumulate() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        let s1 = PlaybackPlayerSnapshot(generation: 1, workID: 1, trackID: "t1", trackHash: nil,
                                        trackTitle: "T", isActuallyPlaying: true, monotonicUptimeMs: 0, wallDate: baseDate)
        _ = await coordinator.apply(.started(s1))
        let s2 = PlaybackPlayerSnapshot(generation: 2, workID: 1, trackID: "t1", trackHash: nil,
                                        trackTitle: "T", isActuallyPlaying: true, monotonicUptimeMs: 1000, wallDate: baseDate.addingTimeInterval(1))
        _ = await coordinator.apply(.tick(s2))
        // trackID 改变时应识别为切轨，不累计旧轨末段。
        let s3 = PlaybackPlayerSnapshot(generation: 3, workID: 1, trackID: "t2", trackHash: nil,
                                        trackTitle: "T", isActuallyPlaying: true, monotonicUptimeMs: 2000, wallDate: baseDate.addingTimeInterval(2))
        _ = await coordinator.apply(.trackWillChange(s3))
        let h = await store.fetchHistory(workID: 1)
        // 旧轨 tick 累计 1s；切轨时 identity 不同（trackID t1 vs t2）→ 末段不累计
        XCTAssertEqual(try XCTUnwrap(h?.totalListenSeconds), 1.0, accuracy: 0.01, "nil hash 切轨不应累计旧轨末段")
    }

    // MARK: - 仅在 close 成功时转为 idle

    /// close 时间早于最近活动时保持 active，以便后续重试。
    func testCloseTimeRollbackDoesNotTransitionToIdle() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        // 结束时间早于最近活动时间时，关闭操作应无效。
        let r = await coordinator.apply(.stopped(snap(generation: 2, isActuallyPlaying: true, uptime: 1000, wallDate: baseDate.addingTimeInterval(-1))))
        let active = await coordinator.isActive
        XCTAssertTrue(active, "close noop 保持 active 供重试")
        XCTAssertFalse(r.sessionApplied, "close noop → sessionApplied=false")
        // close 未生效时，末段时长也应回滚。
        let sessions = await store.fetchActiveSessions()
        XCTAssertEqual(sessions.first?.listenSeconds, 0, "delta 因 close noop 回滚")
        XCTAssertEqual(sessions.first?.isClosed, false, "closed 不变")
    }

    /// 旧会话关闭未生效时不创建新会话，避免同时存在两个 active session。
    func testSplitOldCloseNoopDoesNotStartNew() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, workID: 1, uptime: 0, wallDate: baseDate)))
        // 结束时间回拨导致旧会话关闭失败，不应启动新会话。
        let r = await coordinator.apply(.started(snap(generation: 2, workID: 2, uptime: 1000, wallDate: baseDate.addingTimeInterval(-1))))
        let active = await coordinator.isActive
        XCTAssertTrue(active, "保持 active（旧 session 未关闭）")
        XCTAssertFalse(r.sessionApplied, "旧 close noop → 不 start 新 session")
        let sessions = await store.fetchActiveSessions()
        XCTAssertEqual(sessions.count, 1, "不 start 新 session（避免双 active）")
    }

    // MARK: - 重复 started 幂等

    /// 同一 active 音轨重复 started 不重置计时基线，后续 tick 累计完整时长。
    func testDuplicateStartedIdempotentDoesNotResetBaseline() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.started(snap(generation: 2, uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        _ = await coordinator.apply(.tick(snap(generation: 3, uptime: 2000, wallDate: baseDate.addingTimeInterval(2))))
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(try XCTUnwrap(h?.totalListenSeconds), 2.0, accuracy: 0.01, "重复 started 不重置 baseline，tick 累计 2s 非 1s")
    }

    // MARK: - 重启时注入 revision

    /// 重启后从已有 revision 继续递增，避免低 revision 覆盖已有数据。
    func testInitialRevisionInjectionPreventsOverwriteFromZero() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: PlaybackCheckpoint.self, WorkPlaybackHistory.self, ListeningSession.self, PrivacyTombstone.self,
            configurations: config)
        let store = PlaybackPersistenceStore(container: container)
        let cpStore = PlaybackCheckpointStore(container: container, writer: store)
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let coordinator = PlaybackPersistenceCoordinator(
            store: store,
            checkpointStore: cpStore,
            statisticsDayPolicy: StatisticsDayPolicy(calendar: utcCal),
            initialHistoryRevision: 1000,
            initialSessionRevision: 100)
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let sessions = await store.fetchActiveSessions()
        XCTAssertEqual(sessions.first?.revision, 101, "session revision 从 initialSessionRevision+1 开始")
        let maxRev = await store.maxKnownSessionRevision()
        XCTAssertEqual(maxRev, 101, "maxKnownSessionRevision 返回 DB 最大 session revision")
        let cp = await cpStore.fetch(workID: 1, trackHash: "1/f1")
        XCTAssertNotNil(cp, "started 写 checkpoint")
    }

    // MARK: - 汇总各存储层结果

    /// checkpoint 失败不影响 history 与 session 的成功结果，但会反映在全存储结果中。
    func testIsAllStoresSuccessfulIncludesCheckpointFailure() async throws {
        let (coordinator, _, _) = try await makeCoordinator()
        // 缺少 trackHash 时 checkpoint 写入失败。
        let s = PlaybackPlayerSnapshot(generation: 1, workID: 1, trackID: "1/f1", trackHash: nil,
                                      trackTitle: "T", isActuallyPlaying: true, monotonicUptimeMs: 0, wallDate: baseDate)
        let r = await coordinator.apply(.started(s))
        XCTAssertTrue(r.isFullySuccessful, "history+session 成功，isFullySuccessful=true")
        XCTAssertFalse(r.isAllStoresSuccessful, "checkpoint 失败（trackHash 空）→ isAllStoresSuccessful=false")
        XCTAssertEqual(r.checkpointApplied, false, "trackHash 空 → checkpointApplied=false")
    }

    /// checkpoint 成功时，所有存储层均报告成功。
    func testIsAllStoresSuccessfulTrueOnFullSuccess() async throws {
        let (coordinator, _, _) = try await makeCoordinator()
        let r = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        XCTAssertTrue(r.isFullySuccessful)
        XCTAssertTrue(r.isAllStoresSuccessful, "checkpoint 成功 → isAllStoresSuccessful=true")
    }

    // MARK: - 持久化 revision allocator

    /// 跨两个 Coordinator 实例共享同一 allocator（同 suite）→ revision 严格递增。
    func testAllocatorSharedAcrossTwoCoordinatorsStrictlyIncreasing() async throws {
        let suite = uniqueSuite()
        defer { cleanup(suite) }
        let allocator = PersistentRevisionAllocator(suiteName: suite)
        let (store1, cp1, cal) = try await makeStoreCal()
        let c1 = PlaybackPersistenceCoordinator(
            store: store1, checkpointStore: cp1, statisticsDayPolicy: cal,
            revisionAllocator: allocator, initialSessionRevision: 0)
        _ = await c1.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let lastAfterC1 = allocator.currentLastIssued
        XCTAssertGreaterThan(lastAfterC1, 0, "allocator 分配了 revision")
        // 第二个协调器使用同一 allocator，验证 revision 连续递增。
        let (store2, cp2, _) = try await makeStoreCal()
        let c2 = PlaybackPersistenceCoordinator(
            store: store2, checkpointStore: cp2, statisticsDayPolicy: cal,
            revisionAllocator: allocator, initialSessionRevision: 0)
        _ = await c2.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let lastAfterC2 = allocator.currentLastIssued
        XCTAssertGreaterThan(lastAfterC2, lastAfterC1, "跨 coordinator 实例共享 allocator：revision 严格递增")
    }

    /// 模拟时钟回拨：lastIssued 很高时，nextRevision 仍 last+1（不被 wall clock 拉低）。
    func testAllocatorClockRollbackStillIncreases() {
        let suite = uniqueSuite()
        defer { cleanup(suite) }
        let key = "p4b0.lastIssuedRevision"
        // 预置一个远高于当前 epoch ms 的 lastIssued（模拟未来时间写入后时钟回拨到当前）
        let futureEpoch = Int(Date().timeIntervalSince1970 * 1000) + 10_000_000
        if let defaults = UserDefaults(suiteName: suite) {
            defaults.set(futureEpoch, forKey: key)
            // 同步写入，确保随后创建的 allocator 能读取预置值。
            defaults.synchronize()
        }
        let allocator = PersistentRevisionAllocator(suiteName: suite)
        let next = allocator.nextRevision()
        XCTAssertGreaterThan(next, futureEpoch, "时钟回拨仍 last+1 递增（不被 wall clock 拉低）")
    }

    /// 失败后跳号可接受：nil-store coordinator 持续失败，但 allocator revision 单调递增（跳号可接受）。
    func testAllocatorFailureLeavesGapButStaysMonotonic() async throws {
        let suite = uniqueSuite()
        defer { cleanup(suite) }
        let allocator = PersistentRevisionAllocator(suiteName: suite)
        let (_, _, cal) = try await makeStoreCal()
        // 存储失败时 revision 仍会被消费，因此允许出现间隔。
        let nilStore = PlaybackPersistenceStore(container: nil)
        let c = PlaybackPersistenceCoordinator(
            store: nilStore, checkpointStore: nil, statisticsDayPolicy: cal,
            revisionAllocator: allocator, initialSessionRevision: 0)
        let r1 = await c.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        XCTAssertFalse(r1.sessionApplied, "nil store started 失败")
        let lastAfterFailure = allocator.currentLastIssued
        XCTAssertGreaterThan(lastAfterFailure, 0, "失败也消费了 revision（跳号）")
        // 后续失败仍应继续分配更高的 revision。
        _ = await c.apply(.started(snap(generation: 2, uptime: 1000, wallDate: baseDate)))
        let lastAfterSecond = allocator.currentLastIssued
        XCTAssertGreaterThan(lastAfterSecond, lastAfterFailure, "失败后跳号，下次 revision 更高（单调，跳号可接受）")
    }

    /// 隔离 suite 不污染 UserDefaults.standard。
    func testAllocatorIsolatedSuiteDoesNotPolluteStandardDefaults() {
        let suite = uniqueSuite()
        defer { cleanup(suite) }
        let key = "p4b0.lastIssuedRevision"
        UserDefaults.standard.removeObject(forKey: key)
        let allocator = PersistentRevisionAllocator(suiteName: suite, key: key)
        _ = allocator.nextRevision()
        XCTAssertNil(UserDefaults.standard.object(forKey: key), "隔离 suite 不污染 UserDefaults.standard")
    }

    /// 持久化 revision allocator 为 history 写入分配有效 revision。
    func testProductionInitUsesAllocatorForHistoryRevision() async throws {
        let suite = uniqueSuite()
        defer { cleanup(suite) }
        let (store, cp, cal) = try await makeStoreCal()
        let allocator = PersistentRevisionAllocator(suiteName: suite)
        let coordinator = PlaybackPersistenceCoordinator(
            store: store, checkpointStore: cp, statisticsDayPolicy: cal,
            revisionAllocator: allocator, initialSessionRevision: 0)
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let h = await store.fetchHistory(workID: 1)
        XCTAssertNotNil(h, "history 已写入")
        XCTAssertGreaterThan(allocator.currentLastIssued, 0, "allocator 分配了 revision")
        _ = await coordinator.apply(.tick(snap(generation: 2, uptime: 1000, wallDate: baseDate)))
        XCTAssertGreaterThan(allocator.currentLastIssued, 0)
    }

    // MARK: - 生产接线集成

    /// 新协调器从存储中的最大 session revision 继续分配，避免版本倒退。
    func testSeedFromMaxKnownSessionRevisionContinues() async throws {
        let (store, cp, cal) = try await makeStoreCal()
        let suite = uniqueSuite()
        defer { cleanup(suite) }
        // 预置较高 revision 的 session，模拟已有持久化记录。
        let seedCoordinator = PlaybackPersistenceCoordinator(
            store: store, checkpointStore: cp, statisticsDayPolicy: cal,
            initialHistoryRevision: 100, initialSessionRevision: 50)
        _ = await seedCoordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions[0].revision, 51, "旧 session revision=51（seed 50 + 1）")
        let maxRev = await store.maxKnownSessionRevision()
        XCTAssertEqual(maxRev, 51, "maxKnownSessionRevision 返回 DB 最大 revision")
        let allocator = PersistentRevisionAllocator(suiteName: suite)
        let coordinator = PlaybackPersistenceCoordinator(
            store: store, checkpointStore: cp, statisticsDayPolicy: cal,
            revisionAllocator: allocator, initialSessionRevision: maxRev)
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let sessions2 = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions2.count, 2, "新 session 已创建")
        let newSession = sessions2.first { $0.revision > 51 }
        XCTAssertNotNil(newSession, "新 session revision > 51（seed 续接）")
        XCTAssertGreaterThan(newSession!.revision, 51)
    }

    /// 启动恢复会关闭已超时的 active session。
    func testRecoverActiveSessionsOnStartupClosesStale() async throws {
        let (store, cp, cal) = try await makeStoreCal()
        let suite = uniqueSuite()
        defer { cleanup(suite) }
        let allocator = PersistentRevisionAllocator(suiteName: suite)
        // 预置一个未关闭的 session。
        let seedCoordinator = PlaybackPersistenceCoordinator(
            store: store, checkpointStore: cp, statisticsDayPolicy: cal,
            initialSessionRevision: 0)
        _ = await seedCoordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let active = await store.fetchActiveSessions()
        XCTAssertEqual(active.count, 1, "存在 1 个 active session")
        // 启动恢复时使用超过超时阈值的时间点，应关闭该 session。
        let maxRev = await store.maxKnownSessionRevision()
        let coordinator = PlaybackPersistenceCoordinator(
            store: store, checkpointStore: cp, statisticsDayPolicy: cal,
            revisionAllocator: allocator, initialSessionRevision: maxRev)
        let farFuture = baseDate.addingTimeInterval(3600)
        let closed = await coordinator.recoverActiveSessions(now: farFuture)
        XCTAssertEqual(closed.count, 1, "超时 session 被关闭")
        let active2 = await store.fetchActiveSessions()
        XCTAssertEqual(active2.count, 0, "恢复后无遗留 active session")
    }

    /// 会话身份独立；初始化种子使新会话版本继续高于已有版本。
    func testProductionInitSeedAdvancesRevisionWithoutSharingSessionGate() async throws {
        let (store, cp, cal) = try await makeStoreCal()
        let suite = uniqueSuite()
        defer { cleanup(suite) }
        // 预置已有 session revision=10。
        let old = PlaybackPersistenceCoordinator(
            store: store, checkpointStore: cp, statisticsDayPolicy: cal,
            initialSessionRevision: 9)
        _ = await old.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let oldID = await old.currentSessionID
        let oldRecord = await store.fetchSession(sessionID: try XCTUnwrap(oldID))
        XCTAssertEqual(oldRecord?.revision, 10)
        // 新会话 ID 不复用其他会话的版本门槛。
        let unseededCoordinator = PlaybackPersistenceCoordinator(
            store: store, checkpointStore: cp, statisticsDayPolicy: cal,
            initialHistoryRevision: 200, initialSessionRevision: 0)
        _ = await unseededCoordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let unseededID = await unseededCoordinator.currentSessionID
        let unseededRecord = await store.fetchSession(sessionID: try XCTUnwrap(unseededID))
        XCTAssertNotEqual(unseededID, oldID)
        XCTAssertEqual(unseededRecord?.revision, 1)
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 2, "不同会话 ID 可以持有独立版本")
        let maxRev = await store.maxKnownSessionRevision()
        XCTAssertEqual(maxRev, 10)
        let allocator = PersistentRevisionAllocator(suiteName: suite)
        let coordinator = PlaybackPersistenceCoordinator(
            store: store, checkpointStore: cp, statisticsDayPolicy: cal,
            revisionAllocator: allocator, initialSessionRevision: maxRev)
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let seededID = await coordinator.currentSessionID
        let seededRecord = await store.fetchSession(sessionID: try XCTUnwrap(seededID))
        XCTAssertGreaterThan(try XCTUnwrap(seededRecord).revision, maxRev)
        let sessions2 = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions2.count, 3, "使用种子后的新会话不覆盖已有会话")
    }

    // MARK: - 恢复播放与停止后重播

    /// 从暂停恢复时重置计时基线，不把暂停期间的时间计入收听时长。
    func testPauseResumeViaSeekCommittedDoesNotAccumulatePausedDuration() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.tick(snap(generation: 1, uptime: 5000, wallDate: baseDate.addingTimeInterval(5))))
        _ = await coordinator.apply(.paused(snap(generation: 1, isActuallyPlaying: true, uptime: 5000, wallDate: baseDate.addingTimeInterval(5))))
        // 模拟暂停 1 小时后 resume：seekCommitted 重置 baseline，不结算 delta。
        _ = await coordinator.apply(.seekCommitted(snap(generation: 1, uptime: 3_605_000, wallDate: baseDate.addingTimeInterval(3605))))
        _ = await coordinator.apply(.tick(snap(generation: 1, uptime: 3_610_000, wallDate: baseDate.addingTimeInterval(3610))))
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 1)
        // 5s（首段 tick）+ 0s（paused 结算）+ 0s（seekCommitted 不结算）+ 5s（resume 后 tick）= 10s
        XCTAssertEqual(sessions[0].listenSeconds, 10.0, accuracy: 0.5, "resume 后只累计 resume 后的 5s，不是 3610s")
        XCTAssertFalse(sessions[0].isClosed, "paused 不关闭 session")
    }

    /// 停止后重新播放会创建新会话，暂停时长不会计入新会话。
    func testStopPlayViaStartedCreatesNewSession() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let firstID = await coordinator.currentSessionID
        _ = await coordinator.apply(.stopped(snap(generation: 1, isActuallyPlaying: true, uptime: 5000, wallDate: baseDate.addingTimeInterval(5))))
        let active0 = await coordinator.isActive
        XCTAssertFalse(active0, "stopped 后协调器 idle")
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 3_600_000, wallDate: baseDate.addingTimeInterval(3600))))
        let secondID = await coordinator.currentSessionID
        let active1 = await coordinator.isActive
        XCTAssertTrue(active1, "started 后协调器 active")
        _ = await coordinator.apply(.tick(snap(generation: 1, uptime: 3_605_000, wallDate: baseDate.addingTimeInterval(3605))))
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 2, "stop→play 创建 2 个 session")
        let first = try XCTUnwrap(sessions.first { $0.sessionID == firstID })
        let second = try XCTUnwrap(sessions.first { $0.sessionID == secondID })
        XCTAssertNotEqual(first.sessionID, second.sessionID)
        XCTAssertTrue(first.isClosed, "第一个 session 已关闭")
        XCTAssertFalse(second.isClosed, "第二个 session active")
        XCTAssertEqual(second.listenSeconds, 5.0, accuracy: 0.5, "重播后 tick 只累计 5s")
    }

    /// 停止当前音轨会标记完成并清除 checkpoint，后续 stop 不会重开会话。
    func testStopAfterCurrentTrackTrackEndedMarksCompleted() async throws {
        let (coordinator, store, cpStore) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let cpBefore = await cpStore.fetch(workID: 1, trackHash: "1/f1")
        XCTAssertNotNil(cpBefore, "started 写 checkpoint")
        _ = await coordinator.apply(.trackEnded(snap(generation: 1, position: 300, duration: 300, uptime: 30000, wallDate: baseDate.addingTimeInterval(30))))
        _ = await coordinator.apply(.stopped(snap(generation: 1, isActuallyPlaying: true, uptime: 30000, wallDate: baseDate.addingTimeInterval(30))))
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 1, "trackEnded 后 stopped(idle) 不重开 session")
        XCTAssertTrue(sessions[0].isClosed, "session 已关闭")
        XCTAssertTrue(sessions[0].completed, "trackEnded completed=true 标记作品完成")
        let cpAfter = await cpStore.fetch(workID: 1, trackHash: "1/f1")
        XCTAssertNil(cpAfter, "trackEnded 清 checkpoint")
    }

    // MARK: - 播放恢复决策与测试边界

    /// 停止后重播或恢复引导时，未播放且已停止的状态会创建新会话。
    func testPersistenceResumeActionStartedAfterStopOrBootstrapPausedTrack() {
        XCTAssertEqual(
            AudioPlayerService.PersistenceResumeAction.resolve(isPlaying: false, wasStopped: true),
            .started,
            "stop 后重播 / bootstrap 暂停轨发 .started 新 session")
    }

    /// 普通暂停恢复时只重置计时基线，不创建新会话。
    func testPersistenceResumeActionBaselineResetOnNormalActivePause() {
        XCTAssertEqual(
            AudioPlayerService.PersistenceResumeAction.resolve(isPlaying: false, wasStopped: false),
            .baselineReset,
            "正常 active pause 后恢复发 .seekCommitted 仅重置 baseline")
    }

    /// 已在播放时重复 play 不应发送额外事件或丢失计时增量。
    func testPersistenceResumeActionNoneWhenAlreadyPlaying() {
        XCTAssertEqual(
            AudioPlayerService.PersistenceResumeAction.resolve(isPlaying: true, wasStopped: false),
            .none,
            "已在播不发额外 resume 事件")
        XCTAssertEqual(
            AudioPlayerService.PersistenceResumeAction.resolve(isPlaying: true, wasStopped: true),
            .none,
            "已在播时 wasStopped 不影响决策（isPlaying 优先）")
    }

    /// 启用停止当前音轨时，结束操作按终止路径处理。
    func testPersistenceTrackEndActionStopAfterTerminal() {
        XCTAssertEqual(
            AudioPlayerService.PersistenceTrackEndAction.resolve(stopAfterCurrentTrack: true),
            .stopAfterTerminal,
            "stopAfter 分支发 trackEnded + stopPlayback(sentTerminal:true)")
    }

    /// 未启用停止当前音轨时，结束操作继续遵循循环模式。
    func testPersistenceTrackEndActionContinueLoop() {
        XCTAssertEqual(
            AudioPlayerService.PersistenceTrackEndAction.resolve(stopAfterCurrentTrack: false),
            .continueLoop,
            "非 stopAfter 分支发 trackEnded 后按 loopMode 继续")
    }

    /// seekCommitted 仅重置协调器计时基线；重复 play 的服务层决策由独立测试覆盖。
    func testCoordinatorSeekCommittedBaselineResetDoesNotAccumulate() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.paused(snap(generation: 1, isActuallyPlaying: true, uptime: 5000, wallDate: baseDate.addingTimeInterval(5))))
        _ = await coordinator.apply(.seekCommitted(snap(generation: 1, uptime: 5000, wallDate: baseDate.addingTimeInterval(5))))
        _ = await coordinator.apply(.tick(snap(generation: 1, uptime: 10000, wallDate: baseDate.addingTimeInterval(10))))
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 1)
        // 暂停前结算 5 秒，恢复后 tick 再累计 5 秒；seekCommitted 不额外计时。
        XCTAssertEqual(sessions[0].listenSeconds, 10.0, accuracy: 0.5, "seekCommitted baseline reset 不累计 delta")
    }

    // MARK: - 隐私数据清理

    /// 清理指定作品的所有数据后，会话进入 idle 且该作品数据被删除。
    func testClearWorkAllDataSuccessTransitionsToIdle() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, trackHash: "1/f1", uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.tick(snap(generation: 1, trackHash: "1/f1", uptime: 5000, wallDate: baseDate.addingTimeInterval(5))))
        let ctx = PrivacyClearBarrierContext(generation: 100, monotonicUptimeMs: 10000, activeWorkID: 1)
        let outcome = await coordinator.clearWorkAllData(workID: 1, barrierContext: ctx)
        XCTAssertTrue(outcome.isFullySuccessful, "清理应成功")
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.filter { $0.workID == 1 }.count, 0, "work 1 sessions 应清空")
    }

    /// 清理全部播放数据后不保留 session。
    func testClearAllSuccessTransitionsToIdle() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, workID: 1, trackHash: "1/f1", uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.started(snap(generation: 2, workID: 2, trackID: "2/f1", trackHash: "2/f1", uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        let ctx = PrivacyClearBarrierContext(generation: 100, monotonicUptimeMs: 10000, activeWorkID: 2)
        let outcome = await coordinator.clearAll(barrierContext: ctx)
        XCTAssertTrue(outcome.isFullySuccessful, "clearAll 应成功")
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 0, "全部 sessions 应清空")
    }

    /// 清理其他作品的数据不会中断当前播放会话。
    func testClearWorkAllDataNonTargetWorkKeepsActive() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, workID: 1, trackHash: "1/f1", uptime: 0, wallDate: baseDate)))
        let ctx = PrivacyClearBarrierContext(generation: 100, monotonicUptimeMs: 5000, activeWorkID: 1)
        let outcome = await coordinator.clearWorkAllData(workID: 2, barrierContext: ctx)
        XCTAssertTrue(outcome.isFullySuccessful, "清理 work 2 应成功（无数据也是 success）")
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.filter { $0.workID == 1 }.count, 1, "work 1 session 应保留")
    }

    /// 清理后 idle 状态下的 seekCommitted 不创建或修改会话。
    func testIdleSeekCommittedNoopAfterClear() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, trackHash: "1/f1", uptime: 0, wallDate: baseDate)))
        let ctx = PrivacyClearBarrierContext(generation: 100, monotonicUptimeMs: 5000, activeWorkID: 1)
        _ = await coordinator.clearWorkAllData(workID: 1, barrierContext: ctx)
        let outcome = await coordinator.apply(.seekCommitted(snap(generation: 100, trackHash: "1/f1", uptime: 6000, wallDate: baseDate.addingTimeInterval(6))))
        XCTAssertTrue(outcome.dropped || outcome.historyApplied, "idle seekCommitted noop")
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.filter { $0.workID == 1 }.count, 0, "seekCommitted noop 不应写 session")
    }

    /// 清理后 idle 状态下的 paused 不创建或修改会话。
    func testIdlePausedNoopAfterClear() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, trackHash: "1/f1", uptime: 0, wallDate: baseDate)))
        let ctx = PrivacyClearBarrierContext(generation: 100, monotonicUptimeMs: 5000, activeWorkID: 1)
        _ = await coordinator.clearWorkAllData(workID: 1, barrierContext: ctx)
        let outcome = await coordinator.apply(.paused(snap(generation: 100, trackHash: "1/f1", uptime: 6000, wallDate: baseDate.addingTimeInterval(6))))
        XCTAssertTrue(outcome.historyApplied, "idle paused noop")
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.filter { $0.workID == 1 }.count, 0, "paused noop 不应写 session")
    }

    /// 清理会推进 generation，较旧事件在 apply 入口被丢弃。
    func testClearWorkAllDataAdvancesGenerationDropsOldEvent() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, trackHash: "1/f1", uptime: 0, wallDate: baseDate)))
        let ctx = PrivacyClearBarrierContext(generation: 100, monotonicUptimeMs: 5000, activeWorkID: 1)
        _ = await coordinator.clearWorkAllData(workID: 1, barrierContext: ctx)
        // 旧 gen started（gen=50 < 100）应 dropped，不创建 session
        let outcome = await coordinator.apply(.started(snap(generation: 50, trackHash: "1/f1", uptime: 7000, wallDate: baseDate.addingTimeInterval(7))))
        XCTAssertTrue(outcome.dropped, "旧 gen event 应 dropped")
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 0, "旧 gen started 不应创建 session")
    }

    /// 没有当前音轨时也可执行作品数据清理。
    func testClearWorkAllDataNoTrackReachable() async throws {
        let (coordinator, _, _) = try await makeCoordinator()
        let ctx = PrivacyClearBarrierContext(generation: 100, monotonicUptimeMs: 5000, activeWorkID: nil)
        let outcome = await coordinator.clearWorkAllData(workID: 1, barrierContext: ctx)
        XCTAssertTrue(outcome.isFullySuccessful, "无轨清理应可执行成功")
    }

    /// 存储不可用时清理结果报告各层失败，不伪称成功。
    func testClearWorkAllDataFailsOnNilStore() async throws {
        let nilStore = PlaybackPersistenceStore(container: nil)
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let coordinator = PlaybackPersistenceCoordinator(
            store: nilStore, checkpointStore: nil, statisticsDayPolicy: StatisticsDayPolicy(calendar: utcCal))
        let ctx = PrivacyClearBarrierContext(generation: 100, monotonicUptimeMs: 5000, activeWorkID: nil)
        let outcome = await coordinator.clearWorkAllData(workID: 1, barrierContext: ctx)
        XCTAssertFalse(outcome.isFullySuccessful, "nil store 清理应失败")
        XCTAssertEqual(outcome.historyStatus, .failed)
        XCTAssertEqual(outcome.sessionStatus, .failed)
        XCTAssertEqual(outcome.checkpointStatus, .failed)
    }

    // MARK: - 清理后继续写入

    /// 清理全部数据后，后续 started 可以创建新的 session。
    func testClearAllThenNewStartedSucceedsTestingPath() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let ctx = PrivacyClearBarrierContext(generation: 100, monotonicUptimeMs: 10000, activeWorkID: 1)
        _ = await coordinator.clearAll(barrierContext: ctx)
        // 清理后以较新的事件开始播放，应创建新 session。
        _ = await coordinator.apply(.started(snap(generation: 101, trackHash: "1/f2", uptime: 20000, wallDate: baseDate.addingTimeInterval(20))))
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 1, "clearAll 后新 started 应创建新 session（testing 路径 counter 提升 > clearRev）")
        XCTAssertEqual(sessions[0].trackHash, "1/f2")
    }

    /// 清理后重建协调器时，持久化 revision 仍允许新 session 写入。
    func testAllocatorClearThenNewCoordinatorStartedExceedsPersistentTombstone() async throws {
        let suite = uniqueSuite()
        defer { cleanup(suite) }
        let (store, cpStore, statPolicy) = try await makeStoreCal()
        let allocator = PersistentRevisionAllocator(suiteName: suite)
        let coord1 = PlaybackPersistenceCoordinator(
            store: store, checkpointStore: cpStore, statisticsDayPolicy: statPolicy,
            revisionAllocator: allocator, initialSessionRevision: 0)
        _ = await coord1.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let clearCtx = PrivacyClearBarrierContext(generation: 100, monotonicUptimeMs: 10000, activeWorkID: 1)
        let clearOutcome = await coord1.clearWorkAllData(workID: 1, barrierContext: clearCtx)
        XCTAssertTrue(clearOutcome.isFullySuccessful, "生产 allocator clear 应成功")
        // 用相同存储和 revision allocator 创建新协调器，模拟重启。
        let coord2 = PlaybackPersistenceCoordinator(
            store: store, checkpointStore: cpStore, statisticsDayPolicy: statPolicy,
            revisionAllocator: allocator, initialSessionRevision: 0)
        // 清理后以更高 generation 开始播放，应创建新 session。
        _ = await coord2.apply(.started(snap(generation: 101, trackHash: "1/f2", uptime: 20000, wallDate: baseDate.addingTimeInterval(20))))
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 1, "新 Coordinator started 应创建 session（revision > 持久 tombstone）")
        XCTAssertEqual(sessions[0].trackHash, "1/f2")
    }

    /// 墙钟回拨时 revision allocator 仍以已持久化的最大值为基准递增。
    func testAllocatorClockRollbackStillMonotonicForSessionRevision() async throws {
        let suite = uniqueSuite()
        defer { cleanup(suite) }
        // 预置远高于当前墙钟的 persisted revision（模拟时钟回拨：wall clock 低于 last）
        let defaults = UserDefaults(suiteName: suite)!
        let futureEpoch = Int(Date().timeIntervalSince1970 * 1000) + 10_000_000
        defaults.set(futureEpoch, forKey: "p4b0.lastIssuedRevision")
        defaults.synchronize()
        let allocator = PersistentRevisionAllocator(suiteName: suite)
        let r1 = allocator.nextRevision()
        XCTAssertEqual(r1, futureEpoch + 1, "时钟回拨（epochMs<last）时 next=last+1，不依赖墙钟前进")
        // 连续分配仍严格递增
        let r2 = allocator.nextRevision()
        XCTAssertEqual(r2, futureEpoch + 2, "连续分配 last+1 严格递增")
    }

    /// 重复清理无数据时仍成功推进 tombstone revision，并阻止旧写入复活数据。
    func testRepeatClearWorkDataThreeStates() async throws {
        // 使用内存容器读取 tombstone，验证每次清理都会推进 revision。
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: PlaybackCheckpoint.self, WorkPlaybackHistory.self, ListeningSession.self, PrivacyTombstone.self,
            configurations: config)
        let store = PlaybackPersistenceStore(container: container)
        let cpStore = PlaybackCheckpointStore(container: container, writer: store)
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let coordinator = PlaybackPersistenceCoordinator(
            store: store, checkpointStore: cpStore, statisticsDayPolicy: StatisticsDayPolicy(calendar: utcCal))
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let ctx = PrivacyClearBarrierContext(generation: 100, monotonicUptimeMs: 10000, activeWorkID: 1)
        // 第一次：有数据 → 三层 applied
        let o1 = await coordinator.clearWorkAllData(workID: 1, barrierContext: ctx)
        XCTAssertTrue(o1.isFullySuccessful, "第一次清理应成功")
        XCTAssertEqual(o1.historyStatus, .applied, "有 history 数据应 applied")
        XCTAssertEqual(o1.sessionStatus, .applied, "有 session 数据应 applied")
        let rev1 = fetchHistoryTombstoneRevision(container: container, workID: 1)
        XCTAssertNotNil(rev1, "第一次 clear 应写入 history tombstone")
        // 第二次：无数据 → 三层 noop，isFullySuccessful=true，tombstone 仍 upsert 更高 revision
        let ctx2 = PrivacyClearBarrierContext(generation: 200, monotonicUptimeMs: 20000, activeWorkID: 1)
        let o2 = await coordinator.clearWorkAllData(workID: 1, barrierContext: ctx2)
        XCTAssertTrue(o2.isFullySuccessful, "无数据 noop 也是 success")
        XCTAssertEqual(o2.historyStatus, .noop, "无 history 数据应 noop")
        XCTAssertEqual(o2.sessionStatus, .noop, "无 session 数据应 noop")
        XCTAssertEqual(o2.checkpointStatus, .noop, "无 checkpoint 数据应 noop")
        // 重复清理后 tombstone revision 仍应高于首次清理。
        let rev2 = fetchHistoryTombstoneRevision(container: container, workID: 1)
        XCTAssertNotNil(rev2, "第二次 clear 应保留 history tombstone")
        XCTAssertGreaterThan(rev2!, rev1!, "第二次 clear tombstone revision 应高于第一次")
        // 旧写（rev=1）仍被挡（tombstone 提高不降）
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 99, deltaPlays: 1, track: track, revision: 1, at: baseDate))
        let history = await store.fetchHistory(workID: 1)
        XCTAssertNil(history, "重复 clear 后旧写仍被 tombstone 挡")
    }

    /// 清理全部数据后，新 session、history 和 checkpoint 均可正常重建。
    func testClearAllThenNewWritesRebuildNormally() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let ctx = PrivacyClearBarrierContext(generation: 100, monotonicUptimeMs: 10000, activeWorkID: 1)
        _ = await coordinator.clearAll(barrierContext: ctx)
        // 新 started（gen=101）应创建新 session
        _ = await coordinator.apply(.started(snap(generation: 101, trackHash: "1/f2", uptime: 20000, wallDate: baseDate.addingTimeInterval(20))))
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 1, "clearAll 后新 started 应重建 session")
        // 使用高于清理 tombstone 的 revision，验证清理后 history 可以重建。
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f2", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 30, deltaPlays: 1, track: track, revision: 10_000, at: baseDate))
        let history = await store.fetchHistory(workID: 1)
        XCTAssertNotNil(history, "clearAll 后新 history 应重建")
        let cpSnap = PlaybackCheckpointSnapshot(workID: 1, trackHash: "1/f2", trackTitle: "T",
                                                 position: 50, duration: 100, queueIndex: 0,
                                                 revision: 10_001, capturedAt: baseDate)
        let cpStatus = await store.applyCheckpointWrite(snapshot: cpSnap)
        XCTAssertNotEqual(cpStatus, .failed, "clearAll 后新 checkpoint 应重建")
    }

    // MARK: - 清理后的 checkpoint 键处理

    /// 清理作品后，同一及不同音轨的 checkpoint 均可重建，且不影响其他作品。
    /// 同时验证清理键与实际 checkpoint 键一致，避免残留的键状态阻止新记录写入。
    func testClearWorkCheckpointMapKeyPrefixCorrect() async throws {
        let (coordinator, store, cpStore) = try await makeCoordinator()
        let cp1 = PlaybackCheckpointSnapshot(workID: 1, trackHash: "1/f1", trackTitle: "T1",
                                              position: 10, duration: 300, queueIndex: 0,
                                              revision: 1, capturedAt: baseDate)
        let s1 = await store.applyCheckpointWrite(snapshot: cp1)
        XCTAssertEqual(s1, .applied, "原始 checkpoint 应写入")
        let fetched1 = await cpStore.fetch(workID: 1, trackHash: "1/f1")
        XCTAssertNotNil(fetched1, "CheckpointStore 应读到原始 checkpoint")
        // work 2 checkpoint（应不受 work 1 清理影响）
        let cp2 = PlaybackCheckpointSnapshot(workID: 2, trackHash: "2/f1", trackTitle: "T2",
                                              position: 20, duration: 200, queueIndex: 0,
                                              revision: 1, capturedAt: baseDate)
        _ = await store.applyCheckpointWrite(snapshot: cp2)
        _ = await coordinator.clearWorkAllData(workID: 1, barrierContext: PrivacyClearBarrierContext(generation: 100, monotonicUptimeMs: 10000, activeWorkID: nil))
        // 使用高于清理 tombstone 的 revision 重写同一音轨，验证 checkpoint 可以重新保存。
        let cp1Again = PlaybackCheckpointSnapshot(workID: 1, trackHash: "1/f1", trackTitle: "T1-new",
                                                    position: 99, duration: 300, queueIndex: 0,
                                                    revision: 10_000, capturedAt: baseDate)
        let s1Again = await store.applyCheckpointWrite(snapshot: cp1Again)
        XCTAssertEqual(s1Again, .applied, "clearWork 后同 trackHash 高 revision 应重新写入（前缀正确时 latest map 已清）")
        let fetched1Again = await cpStore.fetch(workID: 1, trackHash: "1/f1")
        XCTAssertNotNil(fetched1Again, "CheckpointStore 应读到重新写入的 checkpoint")
        XCTAssertEqual(fetched1Again?.position, 99, "应为新写入的 position 值")
        // 新 trackHash 也应正常写入
        let cp1New = PlaybackCheckpointSnapshot(workID: 1, trackHash: "1/f2", trackTitle: "T1-new-track",
                                                 position: 77, duration: 300, queueIndex: 0,
                                                 revision: 10_001, capturedAt: baseDate)
        let s1New = await store.applyCheckpointWrite(snapshot: cp1New)
        XCTAssertEqual(s1New, .applied, "clearWork 后新 trackHash 应写入")
        let fetched1New = await cpStore.fetch(workID: 1, trackHash: "1/f2")
        XCTAssertNotNil(fetched1New, "CheckpointStore 应读到新 trackHash checkpoint")
        // work 2 checkpoint 保持不变
        let fetched2 = await cpStore.fetch(workID: 2, trackHash: "2/f1")
        XCTAssertNotNil(fetched2, "work 2 checkpoint 不受 work 1 清理影响")
        XCTAssertEqual(fetched2?.position, 20, "work 2 checkpoint 原值不变")
    }

    /// 本地作品（无论无 RJ 编号或已关联 RJ）仅保留断点续听与继续收听，不写入收听统计会话。
    func testLocalPlaybackPersistsCheckpointAndContinueListeningWithoutSessions() async throws {
        let (coordinator, store, cpStore) = try await makeCoordinator()
        let localNegID = -512345678
        let hash = "local/uuid/track01.mp3"
        let start = PlaybackPlayerSnapshot(
            generation: 1, workID: localNegID, trackID: "\(localNegID)-\(hash)",
            trackHash: hash, trackTitle: "01.mp3", workTitle: "纯本地测试",
            isActuallyPlaying: true, position: 0, duration: 300,
            monotonicUptimeMs: 1000, wallDate: baseDate, speed: 1, persistsSession: false
        )
        let rStart = await coordinator.apply(.started(start))
        XCTAssertTrue(rStart.isAllStoresSuccessful)
        let activeSessionsAfterStart = await store.fetchRecentSessions(limit: 20)
        XCTAssertTrue(activeSessionsAfterStart.isEmpty, "本地作品不应产生收听统计会话")

        let tick = PlaybackPlayerSnapshot(
            generation: 1, workID: localNegID, trackID: "\(localNegID)-\(hash)",
            trackHash: hash, trackTitle: "01.mp3", workTitle: "纯本地测试",
            isActuallyPlaying: true, position: 42, duration: 300,
            monotonicUptimeMs: 43_000, wallDate: baseDate.addingTimeInterval(42),
            speed: 1, persistsSession: false
        )
        let rTick = await coordinator.apply(.tick(tick))
        XCTAssertTrue(rTick.isAllStoresSuccessful)
        let sessionsAfterTick = await store.fetchRecentSessions(limit: 20)
        XCTAssertTrue(sessionsAfterTick.isEmpty, "本地作品 tick 后仍不应写入收听统计/日历会话")

        let paused = PlaybackPlayerSnapshot(
            generation: 1, workID: localNegID, trackID: "\(localNegID)-\(hash)",
            trackHash: hash, trackTitle: "01.mp3", workTitle: "纯本地测试",
            isActuallyPlaying: false, position: 42, duration: 300,
            monotonicUptimeMs: 43_000, wallDate: baseDate.addingTimeInterval(42),
            speed: 1, persistsSession: false
        )
        _ = await coordinator.apply(.paused(paused))

        let cp = await cpStore.fetch(workID: localNegID, trackHash: hash)
        XCTAssertEqual(cp?.position, 42, "无编号负 ID 本地作品应正常保存断点")
        let continueList = try await store.fetchContinueListening(limit: 4).get()
        XCTAssertTrue(continueList.contains(where: { $0.workID == localNegID && $0.lastPosition == 42 }),
                      "无编号负 ID 本地作品应进入继续收听")

        let ended = PlaybackPlayerSnapshot(
            generation: 1, workID: localNegID, trackID: "\(localNegID)-\(hash)",
            trackHash: hash, trackTitle: "01.mp3", workTitle: "纯本地测试",
            isActuallyPlaying: false, position: 300, duration: 300,
            monotonicUptimeMs: 300_000, wallDate: baseDate.addingTimeInterval(300),
            speed: 1, persistsSession: false
        )
        _ = await coordinator.apply(.trackEnded(ended))
        let cpAfterEnd = await cpStore.fetch(workID: localNegID, trackHash: hash)
        XCTAssertNil(cpAfterEnd, "曲末结束应正常清除本地断点")
    }

    /// 多次切站/切服后同步代次基准，首曲与重播种子事件不得被 coordinator 误判迟到丢弃。
    @MainActor
    func testAccountSwitchSyncsGenerationWithAudioPlayerService() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        let service = AudioPlayerService(
            systemIntegrationEnabled: false,
            itemFactory: { _ in
                AVPlayerItem(url: URL(string: "https://example.invalid/mock.mp3")!)
            }
        )
        service.blockSpeakerPlaybackOverride = false
        service.persistenceCoordinator = coordinator

        for _ in 0..<3 {
            let nextGen = service.advancePersistenceGenerationForStorageSwitch()
            let synced = await coordinator.resetForAccountSwitch(
                initialSessionRevision: 0,
                minimumGeneration: nextGen
            )
            service.alignPersistenceGeneration(atLeast: synced)
        }

        let track = AudioTrack(
            id: "3785-3785/84490",
            title: "#1_track.mp3",
            streamUrl: "https://example.invalid/api/media/stream/3785/84490",
            artist: "Circle",
            album: "Work",
            duration: 447,
            workId: 3785,
            sourceId: "RJ01781279",
            hash: "3785/84490",
            mediaRoute: .selfHosted(headers: [:]),
            hasFormalCatalogMetadata: true
        )
        service.play(track: track)
        service.handleTrackEnd()
        await service.waitForPendingPersistence()

        let listened = await store.fetchListenedTrackHashes(workID: 3785)
        XCTAssertTrue(listened.contains("3785/84490"), "切站同步代次后首轨完播应写入已听完")
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.completed, true)
    }

    /// 自建作品在切换浏览至主站或外源期间继续播放与完播时，收听记录与已听完应写回该自建服务器自己的存储作用域。
    @MainActor
    func testCrossSiteSelfHostedPlaybackRoutesToOriginStore() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("neiro-cross-site-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let urlProvider: (String?) -> URL? = { scopeKey in
            let folder = AudioPlayerService.normalizedScopeToken(scopeKey)
            let dir = tempRoot.appendingPathComponent(folder, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.appendingPathComponent("playback.sqlite", isDirectory: false)
        }

        let storeMgr = SelfHostedServerStore.shared
        let prevEnabled = storeMgr.isEnabled
        let prevActiveID = storeMgr.activeServerID
        let serverID = UUID()
        let profile = SelfHostedServerProfile(
            id: serverID,
            name: "TestRelay",
            baseURLString: "https://relay-\(serverID.uuidString.lowercased()).example.invalid",
            requiresAuth: false
        )
        storeMgr.setEnabled(true)
        storeMgr.upsertServer(profile, token: nil, cookie: nil, activateImmediately: false)
        defer {
            storeMgr.removeServer(id: serverID)
            storeMgr.selectServer(prevActiveID)
            storeMgr.setEnabled(prevEnabled)
        }

        let guestBootstrap = PlaybackContainerBootstrap.make(url: urlProvider(nil))
        let guestStore = PlaybackPersistenceStore(container: guestBootstrap.container)
        let guestCP = PlaybackCheckpointStore(container: guestBootstrap.container, writer: guestStore)
        let guestCoord = PlaybackPersistenceCoordinator(store: guestStore, checkpointStore: guestCP)

        let service = AudioPlayerService(
            systemIntegrationEnabled: false,
            itemFactory: { _ in
                AVPlayerItem(url: URL(string: "https://example.invalid/mock2.mp3")!)
            }
        )
        service.blockSpeakerPlaybackOverride = false
        service.scopeStoreURLProvider = urlProvider
        service.persistenceCoordinator = guestCoord
        service.updateMountedStorageScope(
            nil,
            officialAccountKey: nil,
            persistenceStore: guestStore,
            checkpointStore: guestCP
        )

        let shTrack = AudioTrack(
            id: "3785-3785/84490",
            title: "#1_track.mp3",
            streamUrl: "\(profile.baseURLString)/api/media/stream/3785/84490",
            artist: "桜色ピアノ",
            album: "水泳部見学部へようこそ！",
            duration: 447,
            workId: 3785,
            sourceId: "RJ01781279",
            hash: "3785/84490",
            mediaRoute: .selfHosted(headers: [:]),
            hasFormalCatalogMetadata: true
        )
        service.play(track: shTrack)
        service.handleTrackEnd()
        await service.waitForPendingPersistence()

        let guestSessions = await guestStore.fetchRecentSessions(limit: 10)
        XCTAssertTrue(guestSessions.isEmpty, "主站/访客数据库不得混入自建服务器的收听记录")

        let serverListened = await service.fetchListenedTrackHashes(
            workID: 3785,
            forScopeKey: profile.storageAccountKey
        )
        XCTAssertTrue(serverListened.contains("3785/84490"), "即使停留在主站，自建作品完播也应写回原自建服务器库")

        await service.prepareForStorageScopeSwitch(
            preservingActivePlayback: true,
            releasingTarget: .scope(profile.storageAccountKey)
        )
        service.resumePersistenceAfterScopeSwitchIfNeeded()
        XCTAssertFalse(service.hasOpenAuxiliaryPersistenceScope(profile.storageAccountKey),
                       "切回目标自建作用域前应已释放后台持久化句柄")

        // 验证反向切往「访客 (nil)」作用域时同样能释放后台 guest 句柄，且缓冲中的曲目重播种子不会被丢弃。
        let guestTrack = AudioTrack(
            id: "900001-900001/f1",
            title: "01_guest.mp3",
            streamUrl: "https://example.invalid/api/media/stream/900001/f1",
            artist: "Official",
            album: "Official Work",
            duration: 240,
            workId: 900001,
            sourceId: "RJ0900001",
            hash: "900001/f1",
            mediaRoute: .asmrOne,
            hasFormalCatalogMetadata: true
        )
        let shBootstrap = PlaybackContainerBootstrap.make(url: urlProvider(profile.storageAccountKey))
        let shStore = PlaybackPersistenceStore(container: shBootstrap.container)
        let shCP = PlaybackCheckpointStore(container: shBootstrap.container, writer: shStore)
        let shCoord = PlaybackPersistenceCoordinator(store: shStore, checkpointStore: shCP)
        service.persistenceCoordinator = shCoord
        service.updateMountedStorageScope(
            profile.storageAccountKey,
            officialAccountKey: nil,
            persistenceStore: shStore,
            checkpointStore: shCP
        )
        service.play(track: guestTrack) // 处于 wantsToPlay == true, isPlaying == false 的缓冲态
        service.seedPersistenceFromCurrentState()
        service.handleTrackEnd()
        await service.waitForPendingPersistence()

        let guestAfterSeed = await service.fetchListenedTrackHashes(workID: 900001, forScopeKey: nil)
        XCTAssertTrue(guestAfterSeed.contains("900001/f1"), "缓冲态跨站切服重播种子与完播应写回访客库")
        await service.prepareForStorageScopeSwitch(
            preservingActivePlayback: true,
            releasingTarget: .scope(nil)
        )
        service.resumePersistenceAfterScopeSwitchIfNeeded()
        XCTAssertFalse(service.hasOpenAuxiliaryPersistenceScope(nil),
                       "切回访客(nil)作用域前也应释放后台 guest 句柄")

        await shStore.switchContainer(nil, failureReason: nil)
        await shCP.switchContainer(nil)
        await guestStore.switchContainer(nil, failureReason: nil)
        await guestCP.switchContainer(nil)
    }

    /// 跨站浏览切换（即使处于连续播放中间态）必须无缝接力同一监听会话，不得拆成两段导致时长跌破 120 秒门槛或播放次数翻倍。
    @MainActor
    func testCrossSiteSessionHandoffPreservesSingleSessionWithoutSplit() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("neiro-handoff-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let dbURL = tempRoot.appendingPathComponent("selfhosted_a.sqlite", isDirectory: false)
        let boot1 = PlaybackContainerBootstrap.make(url: dbURL)
        let store1 = PlaybackPersistenceStore(container: boot1.container)
        let cp1 = PlaybackCheckpointStore(container: boot1.container, writer: store1)
        let coord1 = PlaybackPersistenceCoordinator(store: store1, checkpointStore: cp1)

        let baseWall = Date(timeIntervalSince1970: 1_700_000_000)
        let startSnap = PlaybackPlayerSnapshot(
            generation: 1,
            workID: 3785,
            trackID: "3785-3785/0",
            trackHash: "3785/0",
            trackTitle: "01.mp3",
            workTitle: "Work 3785",
            circleName: "Circle",
            sourceID: "TG-3785",
            isActuallyPlaying: true,
            position: 0,
            duration: 600,
            monotonicUptimeMs: 1_000,
            wallDate: baseWall,
            persistsSession: true,
            persistsHistory: true
        )
        let startOutcome = await coord1.apply(.started(startSnap))
        XCTAssertTrue(startOutcome.isAllStoresSuccessful)

        // 播放 90 秒后切站：结算出 90 秒但不关闭会话，导出交接状态
        let switchSnap = PlaybackPlayerSnapshot(
            generation: 1,
            workID: 3785,
            trackID: "3785-3785/0",
            trackHash: "3785/0",
            trackTitle: "01.mp3",
            workTitle: "Work 3785",
            circleName: "Circle",
            sourceID: "TG-3785",
            isActuallyPlaying: true,
            position: 90,
            duration: 600,
            monotonicUptimeMs: 91_000,
            wallDate: baseWall.addingTimeInterval(90),
            persistsSession: true,
            persistsHistory: true
        )
        let bgOutcome = await coord1.apply(.background(switchSnap))
        XCTAssertTrue(bgOutcome.isAllStoresSuccessful)
        let handoff = await coord1.exportActiveSessionHandoff()
        XCTAssertNotNil(handoff)

        // 切站后在新辅助协调器导入同一活跃会话并继续播满另外 90 秒后完播
        await coord1.resetForAccountSwitch(initialSessionRevision: 1, minimumGeneration: 2)
        let coord2 = PlaybackPersistenceCoordinator(
            store: store1,
            checkpointStore: cp1,
            initialHistoryRevision: 10,
            initialSessionRevision: 10
        )
        if let handoff {
            await coord2.importActiveSessionHandoff(handoff, minimumGeneration: 2)
        }
        let endSnap = PlaybackPlayerSnapshot(
            generation: 2,
            workID: 3785,
            trackID: "3785-3785/0",
            trackHash: "3785/0",
            trackTitle: "01.mp3",
            workTitle: "Work 3785",
            circleName: "Circle",
            sourceID: "TG-3785",
            isActuallyPlaying: true,
            position: 600,
            duration: 600,
            monotonicUptimeMs: 181_000,
            wallDate: baseWall.addingTimeInterval(180),
            persistsSession: true,
            persistsHistory: true
        )
        let endOutcome = await coord2.apply(.trackEnded(endSnap))
        XCTAssertTrue(endOutcome.isAllStoresSuccessful)

        let sessions = await store1.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 1, "切站后继续播放不得拆分为多条会话")
        XCTAssertEqual(sessions.first?.listenSeconds ?? 0, 180, accuracy: 0.1)
        XCTAssertEqual(sessions.first?.completed, true)
        let history = await store1.fetchHistory(workID: 3785)
        XCTAssertEqual(history?.playCount, 1, "连续收听跨站不得重复计次")
        await store1.switchContainer(nil, failureReason: nil)
        await cp1.switchContainer(nil)
    }

    /// 即使自建音轨媒体地址位于第三方 CDN 且无专属封面，绑定 `selfHostedServerID` 后切至另一自建站仍精确写回原站。
    @MainActor
    func testSelfHostedTrackWithExternalCDNAndNoArtworkStillRoutesByExplicitServerID() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("neiro-serverid-attr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let urlProvider: (String?) -> URL? = { scopeKey in
            let folder = AudioPlayerService.normalizedScopeToken(scopeKey)
            let dir = tempRoot.appendingPathComponent(folder, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.appendingPathComponent("playback.sqlite", isDirectory: false)
        }

        let storeMgr = SelfHostedServerStore.shared
        let prevEnabled = storeMgr.isEnabled
        let prevActiveID = storeMgr.activeServerID
        let idA = UUID()
        let idB = UUID()
        let serverA = SelfHostedServerProfile(id: idA, name: "RelayA", baseURLString: "https://relay-a.example.invalid", requiresAuth: false)
        let serverB = SelfHostedServerProfile(id: idB, name: "RelayB", baseURLString: "https://relay-b.example.invalid", requiresAuth: false)
        storeMgr.setEnabled(true)
        storeMgr.upsertServer(serverA, token: nil, cookie: nil, activateImmediately: false)
        storeMgr.upsertServer(serverB, token: nil, cookie: nil, activateImmediately: true)
        defer {
            storeMgr.removeServer(id: idA)
            storeMgr.removeServer(id: idB)
            storeMgr.selectServer(prevActiveID)
            storeMgr.setEnabled(prevEnabled)
        }

        let bootB = PlaybackContainerBootstrap.make(url: urlProvider(serverB.storageAccountKey))
        let storeB = PlaybackPersistenceStore(container: bootB.container)
        let cpB = PlaybackCheckpointStore(container: bootB.container, writer: storeB)
        let coordB = PlaybackPersistenceCoordinator(store: storeB, checkpointStore: cpB)

        let service = AudioPlayerService(
            systemIntegrationEnabled: false,
            itemFactory: { _ in
                AVPlayerItem(url: URL(string: "https://cdn.example.invalid/mock.mp3")!)
            }
        )
        service.blockSpeakerPlaybackOverride = false
        service.scopeStoreURLProvider = urlProvider
        service.persistenceCoordinator = coordB
        service.updateMountedStorageScope(
            serverB.storageAccountKey,
            officialAccountKey: nil,
            persistenceStore: storeB,
            checkpointStore: cpB
        )

        let cdnTrack = AudioTrack(
            id: "8801-8801/0",
            title: "track01.mp3",
            streamUrl: "https://cdn.example.invalid/media/8801/0.mp3",
            artist: "Circle",
            album: "Work 8801",
            artworkUrl: nil,
            duration: 320,
            workId: 8801,
            sourceId: "RJ0880100",
            hash: "8801/0",
            mediaRoute: .selfHosted(headers: [:]),
            hasFormalCatalogMetadata: true,
            selfHostedServerID: idA
        )
        let restored = StandbyTrackSnapshot(track: cdnTrack, position: 42).toAudioTrack()
        XCTAssertEqual(restored.selfHostedServerID, idA)

        service.play(track: cdnTrack)
        service.handleTrackEnd()
        await service.waitForPendingPersistence()

        let listB = await storeB.fetchListenedTrackHashes(workID: 8801)
        XCTAssertTrue(listB.isEmpty, "不得串写入当前浏览的 RelayB")
        let listA = await service.fetchListenedTrackHashes(workID: 8801, forScopeKey: serverA.storageAccountKey)
        XCTAssertTrue(listA.contains("8801/0"), "第三方 CDN 且无封面自建曲目须精确归属原 Server A")

        await service.prepareForAccountSwitch()
        await storeB.switchContainer(nil, failureReason: nil)
        await cpB.switchContainer(nil)
    }

    /// 直接视频画中画在切站期间必须同步新持久化代次，避免被协调器视作过期代次丢弃或断记。
    @MainActor
    func testDirectVideoPiPAcrossStorageSwitchUpdatesGenerationAndCompletes() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("neiro-pip-switch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let urlProvider: (String?) -> URL? = { scopeKey in
            let folder = AudioPlayerService.normalizedScopeToken(scopeKey)
            let dir = tempRoot.appendingPathComponent(folder, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.appendingPathComponent("playback.sqlite", isDirectory: false)
        }

        let storeMgr = SelfHostedServerStore.shared
        let prevEnabled = storeMgr.isEnabled
        let prevActiveID = storeMgr.activeServerID
        let serverID = UUID()
        let server = SelfHostedServerProfile(id: serverID, name: "PipRelay", baseURLString: "https://pip-\(serverID.uuidString.lowercased()).example.invalid", requiresAuth: false)
        storeMgr.setEnabled(true)
        storeMgr.upsertServer(server, token: nil, cookie: nil, activateImmediately: true)
        defer {
            storeMgr.removeServer(id: serverID)
            storeMgr.selectServer(prevActiveID)
            storeMgr.setEnabled(prevEnabled)
        }

        let bootSH = PlaybackContainerBootstrap.make(url: urlProvider(server.storageAccountKey))
        let storeSH = PlaybackPersistenceStore(container: bootSH.container)
        let cpSH = PlaybackCheckpointStore(container: bootSH.container, writer: storeSH)
        let coordSH = PlaybackPersistenceCoordinator(store: storeSH, checkpointStore: cpSH)

        let bootGuest = PlaybackContainerBootstrap.make(url: urlProvider(nil))
        let storeGuest = PlaybackPersistenceStore(container: bootGuest.container)
        let cpGuest = PlaybackCheckpointStore(container: bootGuest.container, writer: storeGuest)
        let coordGuest = PlaybackPersistenceCoordinator(store: storeGuest, checkpointStore: cpGuest)

        let service = AudioPlayerService(systemIntegrationEnabled: false)
        service.scopeStoreURLProvider = urlProvider
        service.persistenceCoordinator = coordSH
        service.updateMountedStorageScope(
            server.storageAccountKey,
            officialAccountKey: nil,
            persistenceStore: storeSH,
            checkpointStore: cpSH
        )

        let videoTrack = AudioTrack(
            id: "9102-9102/0",
            title: "clip.mp4",
            streamUrl: "\(server.baseURLString)/api/media/stream/9102/0",
            artist: "Circle",
            album: "Video 9102",
            duration: 300,
            workId: 9102,
            sourceId: "RJ0910200",
            hash: "9102/0",
            mediaRoute: .selfHosted(headers: [:]),
            isVideoAudioTrack: true,
            hasFormalCatalogMetadata: true,
            selfHostedServerID: serverID
        )

        service.beginDirectVideoPersistence(for: videoTrack, position: 10, duration: 300)
        await service.prepareForStorageScopeSwitch(preservingActivePlayback: true, releasingTarget: .none)

        service.persistenceCoordinator = coordGuest
        service.updateMountedStorageScope(
            nil,
            officialAccountKey: nil,
            persistenceStore: storeGuest,
            checkpointStore: cpGuest,
            keepsSwitchSuspensionUntilSeed: true
        )
        let syncGen = service.advancePersistenceGenerationForStorageSwitch()
        let actualGen = await coordGuest.resetForAccountSwitch(initialSessionRevision: 0, minimumGeneration: syncGen)
        service.alignPersistenceGeneration(atLeast: actualGen)
        service.seedPersistenceFromCurrentState()

        service.tickDirectVideoPersistence(for: videoTrack, position: 190, duration: 300)
        service.endDirectVideoPersistence(for: videoTrack, wasPlaying: true, completed: true, position: 300, duration: 300)
        await service.waitForPendingPersistence()

        let listGuest = await storeGuest.fetchListenedTrackHashes(workID: 9102)
        XCTAssertTrue(listGuest.isEmpty, "画中画切站后不应写入访客库")
        let listSH = await service.fetchListenedTrackHashes(workID: 9102, forScopeKey: server.storageAccountKey)
        XCTAssertTrue(listSH.contains("9102/0"), "画中画跨站切库后完播必须同步新代次并写回原自建服")

        await service.prepareForAccountSwitch()
        await storeSH.switchContainer(nil, failureReason: nil)
        await cpSH.switchContainer(nil)
        await storeGuest.switchContainer(nil, failureReason: nil)
        await cpGuest.switchContainer(nil)
    }

    /// 修改自建服务器端点（主机/端口/路径变化）必须判定为新端点并隔离服务器身份。
    func testSelfHostedServerEditorEndpointChangeDetection() {
        let same = SelfHostedServerEditorSheet.hasEndpointChanged(
            existingURL: URL(string: "https://Koe.Example.com:8443/sub/"),
            updatedURL: URL(string: "https://koe.example.com:8443/sub")!
        )
        XCTAssertFalse(same)

        let diffHost = SelfHostedServerEditorSheet.hasEndpointChanged(
            existingURL: URL(string: "https://a.example.com/"),
            updatedURL: URL(string: "https://b.example.com/")!
        )
        XCTAssertTrue(diffHost)
    }

    /// 跨站期间若已暂停旧会话，切站对其他辅助域发送 `.prepared` 不得覆写原会话的静默基准时间，且不匹配的 `trackEnded` 不得关闭新会话。
    func testPreparedPreservesPausedSplitThresholdAndMismatchedTrackEndedIsIgnored() async throws {
        let (coordinator, store, _) = try await makeCoordinator()
        let t0 = baseDate
        _ = await coordinator.apply(.started(snap(generation: 1, trackID: "t1", trackHash: "1/f1", uptime: 0, wallDate: t0)))
        _ = await coordinator.apply(.paused(snap(generation: 1, trackID: "t1", trackHash: "1/f1", uptime: 90_000, wallDate: t0.addingTimeInterval(90))))
        // 超过 30 分钟后收到重复 `.prepared` 不得刷新 `lastEventWallDate`
        _ = await coordinator.apply(.prepared(snap(generation: 1, trackID: "t1", trackHash: "1/f1", uptime: 2_000_000, wallDate: t0.addingTimeInterval(2_000))))
        // 收到迟到的旧曲目 `trackEnded` 不得关闭当前 t1 会话
        _ = await coordinator.apply(.trackEnded(snap(generation: 1, trackID: "other", trackHash: "1/other", uptime: 2_000_000, wallDate: t0.addingTimeInterval(2_000))))
        let activeSessions = await store.fetchActiveSessions()
        XCTAssertEqual(activeSessions.count, 1)

        // 超过静音阈值重新播放应拆出新会话而非合并回旧会话
        _ = await coordinator.apply(.started(snap(generation: 1, trackID: "t1", trackHash: "1/f1", uptime: 2_001_000, wallDate: t0.addingTimeInterval(2_001))))
        let sessionsAfterResume = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessionsAfterResume.count, 2)
    }

    func testSelfHostedServerEditorAccountChangeDetection() {
        XCTAssertFalse(SelfHostedServerEditorSheet.hasAccountChanged(
            existingUsername: "alice",
            existingRequiresAuth: true,
            updatedUsername: "alice",
            updatedRequiresAuth: true
        ))
        XCTAssertTrue(SelfHostedServerEditorSheet.hasAccountChanged(
            existingUsername: "alice",
            existingRequiresAuth: true,
            updatedUsername: "bob",
            updatedRequiresAuth: true
        ))
        XCTAssertFalse(SelfHostedServerEditorSheet.hasAccountChanged(
            existingUsername: "alice",
            existingRequiresAuth: false,
            updatedUsername: "bob",
            updatedRequiresAuth: true
        ))
    }

    @MainActor
    func testDeletingDifferentWorkDoesNotDropDirectVideoPiPGeneration() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeiroPipDeleteGen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("main.store")
        let boot = PlaybackContainerBootstrap.make(url: storeURL)
        let store = PlaybackPersistenceStore(container: boot.container)
        let cp = PlaybackCheckpointStore(container: boot.container, writer: store)
        let coord = PlaybackPersistenceCoordinator(store: store, checkpointStore: cp)

        let service = AudioPlayerService(systemIntegrationEnabled: false)
        service.persistenceCoordinator = coord
        service.updateMountedStorageScope(nil, officialAccountKey: nil, persistenceStore: store, checkpointStore: cp)

        let videoTrack = AudioTrack(
            id: "9201-9201/0",
            title: "clip.mp4",
            streamUrl: "https://main.example.test/api/media/stream/9201/0",
            artist: "Circle",
            album: "Video 9201",
            duration: 300,
            workId: 9201,
            sourceId: "RJ0920100",
            hash: "9201/0",
            mediaRoute: .asmrOne,
            isVideoAudioTrack: true,
            hasFormalCatalogMetadata: true
        )
        service.beginDirectVideoPersistence(for: videoTrack, position: 10, duration: 300)
        _ = await service.privacyClearWork(workID: 8888)
        service.tickDirectVideoPersistence(for: videoTrack, position: 190, duration: 300)
        service.endDirectVideoPersistence(for: videoTrack, wasPlaying: true, completed: true, position: 300, duration: 300)
        await service.waitForPendingPersistence()

        let hashes = await store.fetchListenedTrackHashes(workID: 9201)
        XCTAssertTrue(hashes.contains("9201/0"), "删除其他作品记录不得使正在播放的画中画视频世代失效")

        await service.prepareForAccountSwitch()
        await store.switchContainer(nil, failureReason: nil)
        await cp.switchContainer(nil)
    }
}
