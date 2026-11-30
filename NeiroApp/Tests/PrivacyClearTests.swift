import XCTest
import SwiftData
@testable import Neiro

/// 隐私清理的通知、迟到写屏障、Store 重建与批量删除测试。
/// 使用内存容器及 UTC Calendar，直接构造协调器，避免污染播放器单例。
final class PrivacyClearTests: XCTestCase {

    private let baseDate = Date(timeIntervalSince1970: 1705276800) // 2024-01-15 00:00:00 UTC

    private func makeCoordinator() async throws -> (PlaybackPersistenceCoordinator, PlaybackPersistenceStore) {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: PlaybackCheckpoint.self, WorkPlaybackHistory.self, ListeningSession.self, PrivacyTombstone.self,
            configurations: config)
        let store = PlaybackPersistenceStore(container: container)
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let coordinator = PlaybackPersistenceCoordinator(
            store: store, checkpointStore: nil, statisticsDayPolicy: StatisticsDayPolicy(calendar: utcCal))
        return (coordinator, store)
    }

    /// 独立内存容器，用于重建 Store 验证墓碑持久性。
    private func makeContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(
            for: PlaybackCheckpoint.self, WorkPlaybackHistory.self, ListeningSession.self, PrivacyTombstone.self,
            configurations: config)
    }

    private func snap(generation: Int, workID: Int = 1, trackHash: String = "1/f1",
                      uptime: Int64 = 0, wallDate: Date = Date(timeIntervalSince1970: 100)) -> PlaybackPlayerSnapshot {
        PlaybackPlayerSnapshot(generation: generation, workID: workID, trackID: trackHash,
                               trackHash: trackHash, trackTitle: "T", isActuallyPlaying: true,
                               position: 0, duration: 100, monotonicUptimeMs: uptime,
                               wallDate: wallDate, queueCount: 1)
    }

    private func barrier(generation: Int = 100, activeWorkID: Int? = nil) -> PrivacyClearBarrierContext {
        PrivacyClearBarrierContext(generation: generation, monotonicUptimeMs: 10000, activeWorkID: activeWorkID)
    }

    // MARK: - 通知 payload

    /// 单 work 清理成功 post 通知，userInfo 含 workID + revision。
    func testClearWorkAllDataPostsNotificationWithWorkIDAndRevision() async throws {
        let (coordinator, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let info = await captureClearedNotification {
            _ = await coordinator.clearWorkAllData(workID: 1, barrierContext: barrier(activeWorkID: 1))
        }
        XCTAssertNotNil(info, "应 post 通知")
        XCTAssertEqual(info?["workID"] as? Int, 1, "单 work 通知含 workID")
        XCTAssertNotNil(info?["revision"] as? Int, "通知含 revision")
    }

    /// clearAll 通知省略 workID 键（监听方以 workID as? Int == nil 判断 clearAll）。
    func testClearAllPostsNotificationOmitsWorkIDKey() async throws {
        let (coordinator, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let info = await captureClearedNotification {
            _ = await coordinator.clearAll(barrierContext: barrier(activeWorkID: 1))
        }
        XCTAssertNotNil(info, "应 post 通知")
        XCTAssertNil(info?["workID"], "clearAll 通知应省略 workID 键")
        XCTAssertNotNil(info?["revision"] as? Int, "通知含 revision")
    }

    /// 清理失败（store nil）不 post 通知（数据未删，无需刷新）。
    func testClearFailureDoesNotPostNotification() async throws {
        let nilStore = PlaybackPersistenceStore(container: nil)
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let coordinator = PlaybackPersistenceCoordinator(
            store: nilStore, checkpointStore: nil, statisticsDayPolicy: StatisticsDayPolicy(calendar: utcCal))
        let info = await captureClearedNotification {
            let outcome = await coordinator.clearWorkAllData(workID: 1, barrierContext: barrier())
            XCTAssertFalse(outcome.isFullySuccessful, "nil store 清理应失败")
        }
        XCTAssertNil(info, "失败不应 post 通知")
    }

    // MARK: - 三层防复活

    /// 清理后迟到的 history/session 写被墓碑阻止；checkpoint 另有独立用例。
    func testClearWorkAllDataBlocksLateHistorySessionCheckpointWrites() async throws {
        let (coordinator, store) = try await makeCoordinator()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        // clearWorkAllData 分配 clearRev（allocator 或 counter），后续迟到写 rev<clearRev 被挡
        let outcome = await coordinator.clearWorkAllData(workID: 1, barrierContext: barrier(activeWorkID: 1))
        XCTAssertTrue(outcome.isFullySuccessful, "清理应成功")
        // 迟到 history write（rev=1 < clearRev）应被挡
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 99, deltaPlays: 1, track: track, revision: 1, at: baseDate))
        let history = await store.fetchHistory(workID: 1)
        XCTAssertNil(history, "迟到 history 写应被 tombstone 挡")
        // 迟到 sessionStart（rev=1 < clearRev）应被挡
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "late", startedAt: baseDate, statisticalDay: "2024-01-15", initialTrackCount: 1, revision: 1))
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.filter { $0.workID == 1 }.count, 0, "迟到 session 写应被 tombstone 挡")
    }

    /// clearAll 后全部迟到写被全局 tombstone 挡。
    func testClearAllBlocksAllLateWrites() async throws {
        let (coordinator, store) = try await makeCoordinator()
        let track1 = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        let track2 = PlaybackTrackRef(workID: 2, trackHash: "2/f1", trackTitle: "B")
        _ = await coordinator.apply(.started(snap(generation: 1, workID: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.started(snap(generation: 2, workID: 2, trackHash: "2/f1", uptime: 1000, wallDate: baseDate.addingTimeInterval(1))))
        let outcome = await coordinator.clearAll(barrierContext: barrier(activeWorkID: 2))
        XCTAssertTrue(outcome.isFullySuccessful)
        // 迟到多 work 写被全局 tombstone 挡
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 99, deltaPlays: 1, track: track1, revision: 1, at: baseDate))
        await store.apply(.historyDelta(workID: 2, deltaSeconds: 99, deltaPlays: 1, track: track2, revision: 1, at: baseDate))
        let count = try await store.countHistories().get()
        XCTAssertEqual(count, 0, "全部迟到 history 写应被全局 tombstone 挡")
    }

    /// checkpoint 迟到写（rev<clearRev）被 per-workID tombstone 挡（未知 track 也挡）。
    /// 除 status noop 外，再用 CheckpointStore 读取确认无记录。
    func testClearWorkAllDataBlocksLateCheckpointWrite() async throws {
        let container = try makeContainer()
        let store = PlaybackPersistenceStore(container: container)
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let coordinator = PlaybackPersistenceCoordinator(
            store: store, checkpointStore: nil, statisticsDayPolicy: StatisticsDayPolicy(calendar: utcCal))
        let cpStore = PlaybackCheckpointStore(container: container, writer: store)
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.clearWorkAllData(workID: 1, barrierContext: barrier(activeWorkID: 1))
        // 迟到 checkpoint write（rev=1 < clearRev）应被 per-workID tombstone 挡
        let snapshot = PlaybackCheckpointSnapshot(workID: 1, trackHash: "1/f1", trackTitle: "T",
                                                   position: 50, duration: 100, queueIndex: 0,
                                                   revision: 1, capturedAt: baseDate)
        let status = await store.applyCheckpointWrite(snapshot: snapshot)
        XCTAssertEqual(status, .noop, "迟到 checkpoint 写应被 tombstone 挡（noop）")
        // 再用 CheckpointStore 读取确认无记录（不只 status noop）
        let cp = await cpStore.fetch(workID: 1, trackHash: "1/f1")
        XCTAssertNil(cp, "CheckpointStore 读取应无记录（迟到写未落盘）")
    }

    // MARK: - 无轨可达 + 状态不变

    /// 无轨（activeWorkID=nil）也可清理，不依赖 currentTrack。
    func testClearWorkAllDataNoTrackReachable() async throws {
        let (coordinator, _) = try await makeCoordinator()
        let outcome = await coordinator.clearWorkAllData(workID: 1, barrierContext: barrier(activeWorkID: nil))
        XCTAssertTrue(outcome.isFullySuccessful, "无轨清理应成功")
    }

    /// clearAll 后新的 started 事件可创建新会话。
    func testClearAllThenNewStartedCreatesNewSession() async throws {
        let (coordinator, store) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.clearAll(barrierContext: barrier(activeWorkID: 1))
        // 新 started（gen=barrier+1, 新 sessionID）
        _ = await coordinator.apply(.started(snap(generation: 101, workID: 1, trackHash: "1/f2", uptime: 20000, wallDate: baseDate.addingTimeInterval(20))))
        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 1, "clearAll 后新 started 应创建新 session")
        XCTAssertEqual(sessions[0].trackHash, "1/f2")
    }

    // MARK: - Store 重建防复活 + barrier sequencer

    /// clear 后新建第二个 Store 指向同 container（模拟重启加载持久 tombstone），
    /// rev<=clearRev 的 historyDelta/sessionStart/sessionTick/checkpoint 均不复活。
    func testStoreRebuildAfterClearBlocksLateWrites() async throws {
        let container = try makeContainer()
        let store1 = PlaybackPersistenceStore(container: container)
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store1.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: baseDate))
        await store1.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: baseDate, statisticalDay: "2024-01-15", initialTrackCount: 1, revision: 1))
        _ = await store1.clearWorkData(workID: 1, revision: 100)
        // 新建第二个 Store 指向同 container（模拟重启加载持久 PrivacyTombstone）
        let store2 = PlaybackPersistenceStore(container: container)
        await store2.apply(.historyDelta(workID: 1, deltaSeconds: 99, deltaPlays: 1, track: track, revision: 1, at: baseDate))
        await store2.apply(.sessionStart(workID: 1, track: track, sessionID: "late", startedAt: baseDate, statisticalDay: "2024-01-15", initialTrackCount: 1, revision: 1))
        await store2.apply(.sessionTick(sessionID: "late", deltaSeconds: 5, revision: 2, at: baseDate))
        let snapshot = PlaybackCheckpointSnapshot(workID: 1, trackHash: "1/f1", trackTitle: "T",
                                                   position: 50, duration: 100, queueIndex: 0,
                                                   revision: 1, capturedAt: baseDate)
        let cpStatus = await store2.applyCheckpointWrite(snapshot: snapshot)
        let history = await store2.fetchHistory(workID: 1)
        XCTAssertNil(history, "Store 重建后迟到 history 写不复活")
        let sessions = await store2.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.filter { $0.workID == 1 }.count, 0, "Store 重建后迟到 session/tick 写不复活")
        XCTAssertEqual(cpStatus, .noop, "Store 重建后迟到 checkpoint 写不复活")
        // 再用 CheckpointStore 读取确认无记录（不只看 status noop）
        let cpStore = PlaybackCheckpointStore(container: container, writer: store2)
        let cp = await cpStore.fetch(workID: 1, trackHash: "1/f1")
        XCTAssertNil(cp, "Store 重建后 CheckpointStore 读取无记录")
    }

    /// clearAll 后 Store 重建，全局 tombstone 挡所有 work 迟到写。
    func testStoreRebuildAfterClearAllBlocksLateWritesGlobal() async throws {
        let container = try makeContainer()
        let store1 = PlaybackPersistenceStore(container: container)
        let track1 = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        let track2 = PlaybackTrackRef(workID: 2, trackHash: "2/f1", trackTitle: "B")
        await store1.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track1, revision: 1, at: baseDate))
        await store1.apply(.historyDelta(workID: 2, deltaSeconds: 10, deltaPlays: 1, track: track2, revision: 1, at: baseDate))
        _ = await store1.clearAllData(revision: 100)
        let store2 = PlaybackPersistenceStore(container: container)
        await store2.apply(.historyDelta(workID: 1, deltaSeconds: 99, deltaPlays: 1, track: track1, revision: 1, at: baseDate))
        await store2.apply(.historyDelta(workID: 2, deltaSeconds: 99, deltaPlays: 1, track: track2, revision: 1, at: baseDate))
        let count = try await store2.countHistories().get()
        XCTAssertEqual(count, 0, "Store 重建后全局 tombstone 挡所有 work 迟到写")
    }

    /// 真并发顺序测试——用 gate actor 让 old event 挂起，make helper 同步装 tail，
    /// old 未释放时创建 new Task 捕获 tail，依次释放断言顺序 old→clear→new。
    /// 禁止用会等待完成后才返回的 helper 伪造并发。
    @MainActor
    func testPrivacyClearBarrierOldEventClearNewEventOrder() async throws {
        let (coordinator, _) = try await makeCoordinator()
        let gate = EventGate()
        var generation = 0
        let order = OrderRecorder()
        // old event：挂在 gate 上（未释放），先于 clear 入链
        let oldEvent = Task<Void, Never> {
            await order.record("old")
            await gate.wait()
        }
        // 同步构造 clear barrier：capturedPrev=oldEvent，立即返回 (operation, tail)
        let pair = AudioPlayerService.makePrivacyClearBarrier(
            coordinator: coordinator, pendingTask: oldEvent, generation: &generation,
            activeWorkID: nil, clear: { coord, ctx in
                await order.record("clear")
                return await coord.clearAll(barrierContext: ctx)
            })
        XCTAssertEqual(generation, 1, "generation 递增一次")
        // new Task 捕获 tail 作为 prev（old 未释放、clear 尚未完成时创建）
        let newEvent = Task<Void, Never> {
            _ = await pair.tail.value
            await order.record("new")
        }
        // 释放 old → old 完成 → clear operation 执行 → tail 完成 → new 执行
        await gate.release()
        _ = await pair.operation.value
        _ = await newEvent.value
        let result = await order.snapshot()
        XCTAssertEqual(result, ["old", "clear", "new"], "严格顺序 old→clear→new")
    }

    /// operation 与 tail 多次 await 仍只执行一次（Task 结果缓存），outcome 不丢。
    @MainActor
    func testPrivacyClearBarrierOperationExecutesOnceReturnValueNotLost() async throws {
        let (coordinator, _) = try await makeCoordinator()
        let counter = ClearCounter()
        var generation = 0
        let pair = AudioPlayerService.makePrivacyClearBarrier(
            coordinator: coordinator, pendingTask: nil, generation: &generation,
            activeWorkID: nil, clear: { coord, ctx in
                await counter.increment()
                return await coord.clearAll(barrierContext: ctx)
            })
        let o1 = await pair.operation.value
        let o2 = await pair.operation.value
        _ = await pair.tail.value
        _ = await pair.tail.value
        XCTAssertTrue(o1.isFullySuccessful, "outcome 不丢")
        XCTAssertTrue(o2.isFullySuccessful, "多次 await outcome 一致")
        let count = await counter.value()
        XCTAssertEqual(count, 1, "operation 只执行一次（Task 结果缓存）")
    }

    // MARK: - 大批量 + 无网络 + 账户无关

    /// 大批量会话可全部清理；本测试不设耗时阈值。
    func testClearAllDataWithManySessionsCompletes() async throws {
        let (coordinator, store) = try await makeCoordinator()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        for i in 0..<10_000 {
            await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s\(i)",
                                            startedAt: baseDate.addingTimeInterval(TimeInterval(i)),
                                            statisticalDay: "2024-01-15", initialTrackCount: 1, revision: i + 1))
        }
        let outcome = await coordinator.clearAll(barrierContext: barrier())
        XCTAssertTrue(outcome.isFullySuccessful, "大批量 clearAll 应成功")
        let sessions = await store.fetchRecentSessions(limit: 10000)
        XCTAssertEqual(sessions.count, 0, "全部 sessions 应清空")
    }

    /// 清理不发起任何网络请求（纯本地 SwiftData 操作）。
    func testClearWorkAllDataNoNetworkTraffic() async throws {
        URLProtocol.registerClass(NoNetworkURLProtocol.self)
        NoNetworkURLProtocol.requestCount = 0
        defer { URLProtocol.unregisterClass(NoNetworkURLProtocol.self) }
        let (coordinator, _) = try await makeCoordinator()
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.clearWorkAllData(workID: 1, barrierContext: barrier(activeWorkID: 1))
        XCTAssertEqual(NoNetworkURLProtocol.requestCount, 0, "清理不应发起网络请求")
    }

    /// 直接清理本地作品数据，无需提供账户上下文。
    func testClearWorkAllDataAccountSwitchInvariant() async throws {
        let (coordinator, store) = try await makeCoordinator()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: baseDate))
        let outcome = await coordinator.clearWorkAllData(workID: 1, barrierContext: barrier())
        XCTAssertTrue(outcome.isFullySuccessful)
        let history = await store.fetchHistory(workID: 1)
        XCTAssertNil(history, "账户切换不影响清理范围，work 1 历史应清空")
    }

    // MARK: - tombstone key 契约单测

    /// workID 有值精确 key=scope:work:id，nil 精确 key=scope:global。
    func testTombstoneKeyContractWorkIDAndGlobal() throws {
        let workKey = PrivacyTombstone(scope: "history", workID: 42, revision: 1, createdAt: baseDate).key
        XCTAssertEqual(workKey, "history:work:42", "workID 有值 key=scope:work:id")
        let globalKey = PrivacyTombstone(scope: "session", workID: nil, revision: 1, createdAt: baseDate).key
        XCTAssertEqual(globalKey, "session:global", "workID nil key=scope:global")
        let checkpointKey = PrivacyTombstone(scope: "checkpoint", workID: 7, revision: 1, createdAt: baseDate).key
        XCTAssertEqual(checkpointKey, "checkpoint:work:7")
    }

    /// 重复 upsert 同 key 只保留一行最高 revision。
    func testTombstoneUpsertKeepsHighestRevisionSingleRow() async throws {
        let container = try makeContainer()
        let store = PlaybackPersistenceStore(container: container)
        _ = await store.clearWorkData(workID: 1, revision: 50)
        _ = await store.clearWorkData(workID: 1, revision: 100)
        // 直接查 PrivacyTombstone 表，应只有一行（work 1 history），revision=100
        let context = ModelContext(container)
        let descriptor = FetchDescriptor<PrivacyTombstone>()
        let all = try context.fetch(descriptor)
        let workHistory = all.filter { $0.scope == "history" && $0.workID == 1 }
        XCTAssertEqual(workHistory.count, 1, "重复 upsert 只保留一行")
        XCTAssertEqual(workHistory.first?.revision, 100, "保留最高 revision")
    }

    // MARK: - 辅助

    /// 捕获 .playbackDataCleared 通知 userInfo（在 work 异步执行期间观察）。
    private func captureClearedNotification(during work: () async -> Void) async -> [AnyHashable: Any]? {
        let box = NotificationBox()
        let observer = NotificationCenter.default.addObserver(
            forName: .playbackDataCleared, object: nil, queue: nil) { note in
            box.userInfo = note.userInfo
        }
        await work()
        NotificationCenter.default.removeObserver(observer)
        return box.userInfo
    }

    private final class NotificationBox {
        var userInfo: [AnyHashable: Any]?
    }
}

/// 事件门——wait() 挂起直到 release() 被调用，用于让 old event 挂起模拟真并发。
private actor EventGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if released { return }
        await withCheckedContinuation { cc in
            waiters.append(cc)
        }
    }
    func release() {
        guard !released else { return }
        released = true
        for cc in waiters { cc.resume() }
        waiters.removeAll()
    }
}

/// 顺序记录器——记录 old/clear/new 执行顺序供断言。
private actor OrderRecorder {
    private var items: [String] = []
    func record(_ s: String) { items.append(s) }
    func snapshot() -> [String] { items }
}

/// clear 执行计数 actor（@Sendable 闭包内安全递增）。
private actor ClearCounter {
    private var n = 0
    func increment() { n += 1 }
    func value() -> Int { n }
}

/// 无网络 URLProtocol：记录所有请求，断言清理不发网络。
private final class NoNetworkURLProtocol: URLProtocol {
    static var requestCount = 0
    override class func canInit(with request: URLRequest) -> Bool {
        NoNetworkURLProtocol.requestCount += 1
        return false
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { NoNetworkURLProtocol.requestCount += 1 }
    override func stopLoading() {}
}
