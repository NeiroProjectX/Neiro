import XCTest
import SwiftData
@testable import Neiro

/// 使用内存数据库验证持久化状态、输入校验和查询语义。
final class PlaybackPersistenceStoreTests: XCTestCase {

    /// 每个测试创建独立内存容器，避免状态污染。
    private func makeStore() async throws -> PlaybackPersistenceStore {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: PlaybackCheckpoint.self, WorkPlaybackHistory.self, ListeningSession.self, PrivacyTombstone.self,
            configurations: config
        )
        return PlaybackPersistenceStore(container: container)
    }

    private let statDay = "2024-01-15"

    // MARK: - History delta 严格递增

    /// 同 work 多次 delta 累加只产生一行，totalListenSeconds/playCount 正确累加。
    func testHistoryDeltaDoesNotDuplicate() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "音轨A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 5, deltaPlays: 1, track: track, revision: 2, at: Date(timeIntervalSince1970: 200)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertNotNil(h)
        XCTAssertEqual(h?.totalListenSeconds, 15)
        XCTAssertEqual(h?.playCount, 2)
        XCTAssertEqual(h?.lastTrackHash, "1/f1")
        // lastPlayedAt 取 max
        XCTAssertEqual(h?.lastPlayedAt.timeIntervalSince1970, 200)
    }

    /// 重复 revision delta 不重复累计（可重放）。
    func testHistoryDeltaDuplicateRevisionDoesNotDoubleCount() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 5, at: Date(timeIntervalSince1970: 100)))
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 5, at: Date(timeIntervalSince1970: 100)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h?.totalListenSeconds, 10, "重复 revision delta 不应重复累计")
        XCTAssertEqual(h?.playCount, 1)
    }

    /// 旧 revision delta 丢弃。
    func testHistoryDeltaOldRevisionDropped() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 5, at: Date(timeIntervalSince1970: 200)))
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 99, deltaPlays: 1, track: track, revision: 3, at: Date(timeIntervalSince1970: 100)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h?.totalListenSeconds, 10, "旧 revision delta 应被丢弃")
        XCTAssertEqual(h?.playCount, 1)
    }

    // MARK: - History snapshot 独立 revision

    /// 备份还原携带权威累计值时必须原样落库；普通播放快照不得把累计值清零；
    /// 还原专用入口必须能覆盖本会话已累计的行（不受进程内 revision 门禁阻挡）。
    func testHistorySnapshotAppliesRestoredTotalsWithoutClearingOnPlainSnapshots() async throws {
        let store = try await makeStore()
        let restored = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A",
                                               position: 50, duration: 300,
                                               playedAt: Date(timeIntervalSince1970: 100),
                                               totalListenSeconds: 3600, playCount: 12)
        await store.apply(.historySnapshot(workID: 1, snapshot: restored, revision: 1,
                                           at: Date(timeIntervalSince1970: 100)))
        let created = await store.fetchHistory(workID: 1)
        XCTAssertEqual(created?.totalListenSeconds, 3600, "还原应保留备份中的累计时长")
        XCTAssertEqual(created?.playCount, 12, "还原应保留备份中的播放次数")

        let plain = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A",
                                            position: 60, duration: 300,
                                            playedAt: Date(timeIntervalSince1970: 200))
        await store.apply(.historySnapshot(workID: 1, snapshot: plain, revision: 2,
                                           at: Date(timeIntervalSince1970: 200)))
        let kept = await store.fetchHistory(workID: 1)
        XCTAssertEqual(kept?.totalListenSeconds, 3600, "普通快照不得清零累计时长")
        XCTAssertEqual(kept?.playCount, 12, "普通快照不得清零播放次数")
        XCTAssertEqual(kept?.lastPosition, 60, "普通快照仍覆盖位置")

        // 本会话已应用 revision 2 后，还原专用入口仍须写入备份的权威值。
        let authoritative = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A",
                                                    position: 70, duration: 300,
                                                    playedAt: Date(timeIntervalSince1970: 300),
                                                    totalListenSeconds: 7200, playCount: 20)
        let applied = await store.applyRestoredHistorySnapshot(
            workID: 1, snapshot: authoritative, at: Date(timeIntervalSince1970: 300))
        XCTAssertTrue(applied, "还原专用入口应写入成功")
        let restoredRow = await store.fetchHistory(workID: 1)
        XCTAssertEqual(restoredRow?.totalListenSeconds, 7200, "还原专用入口覆盖累计时长")
        XCTAssertEqual(restoredRow?.playCount, 20, "还原专用入口覆盖播放次数")
        XCTAssertEqual(restoredRow?.lastPosition, 70, "还原专用入口覆盖位置")
    }

    /// 同 work 多次 snapshot 覆盖只产生一行（upsert 不新增第二行）。
    func testHistorySnapshotUpsertDoesNotDuplicate() async throws {
        let store = try await makeStore()
        let snap1 = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A", position: 50, duration: 300, playedAt: Date(timeIntervalSince1970: 100))
        let snap2 = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f2", trackTitle: "B", position: 100, duration: 300, playedAt: Date(timeIntervalSince1970: 200))
        await store.apply(.historySnapshot(workID: 1, snapshot: snap1, revision: 1, at: Date(timeIntervalSince1970: 100)))
        await store.apply(.historySnapshot(workID: 1, snapshot: snap2, revision: 2, at: Date(timeIntervalSince1970: 200)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertNotNil(h)
        XCTAssertEqual(h?.lastTrackHash, "1/f2")
        XCTAssertEqual(h?.lastPosition, 100)
        XCTAssertEqual(h?.totalListenSeconds, 0)
        XCTAssertEqual(h?.playCount, 0)
    }

    /// 旧 revision 的 snapshot 不覆盖新 revision 已写入的快照字段。
    func testHistorySnapshotOldRevisionDoesNotOverwrite() async throws {
        let store = try await makeStore()
        let snapNew = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A", position: 100, duration: 300, playedAt: Date(timeIntervalSince1970: 200))
        let snapOld = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f2", trackTitle: "B", position: 50, duration: 300, playedAt: Date(timeIntervalSince1970: 100))
        await store.apply(.historySnapshot(workID: 1, snapshot: snapNew, revision: 5, at: Date(timeIntervalSince1970: 200)))
        await store.apply(.historySnapshot(workID: 1, snapshot: snapOld, revision: 3, at: Date(timeIntervalSince1970: 100)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h?.lastPosition, 100, "旧 revision snapshot 不应覆盖新值")
        XCTAssertEqual(h?.lastTrackHash, "1/f1")
    }

    /// delta 与 snapshot 使用独立 revision map，同 revision 不互相阻断。
    func testHistoryDeltaAndSnapshotIndependentRevisionMaps() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        let snap = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A", position: 80, duration: 300, playedAt: Date(timeIntervalSince1970: 150))
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 5, at: Date(timeIntervalSince1970: 100)))
        await store.apply(.historySnapshot(workID: 1, snapshot: snap, revision: 5, at: Date(timeIntervalSince1970: 150)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h?.totalListenSeconds, 10, "delta 累计保留")
        XCTAssertEqual(h?.lastPosition, 80, "snapshot 同 revision 应覆盖（独立 map）")
    }

    // MARK: - tombstone 后迟到 upsert 不复活

    func testHistoryTombstoneBlocksLateDelta() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))
        await store.apply(.clearHistory(workID: 1, revision: 2, at: Date(timeIntervalSince1970: 200)))
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 150)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertNil(h, "tombstone 后迟到 delta 不应复活历史")
    }

    func testHistoryTombstoneBlocksLateSnapshot() async throws {
        let store = try await makeStore()
        let snap = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A", position: 100, duration: 300, playedAt: Date(timeIntervalSince1970: 100))
        await store.apply(.clearHistory(workID: 1, revision: 2, at: Date(timeIntervalSince1970: 200)))
        await store.apply(.historySnapshot(workID: 1, snapshot: snap, revision: 1, at: Date(timeIntervalSince1970: 100)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertNil(h, "tombstone 后迟到 snapshot 不应复活历史")
    }

    // MARK: - 新 revision 可重新产生记录

    func testHistoryNewRevisionRevivesAfterTombstone() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))
        await store.apply(.clearHistory(workID: 1, revision: 2, at: Date(timeIntervalSince1970: 200)))
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 5, deltaPlays: 1, track: track, revision: 3, at: Date(timeIntervalSince1970: 300)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertNotNil(h, "更大 revision 应重新产生历史")
        XCTAssertEqual(h?.totalListenSeconds, 5, "重新产生后累计值应为新 delta（旧值已清除）")
    }

    // MARK: - 输入校验：delta/snapshot 数值

    func testNegativeDeltaSecondsRejected() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: -5, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertNil(h, "负数 deltaSeconds 不应写入")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))
        let h2 = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h2?.totalListenSeconds, 10)
    }

    func testNonFiniteDeltaSecondsRejected() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: .nan, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))
        await store.apply(.historyDelta(workID: 1, deltaSeconds: .infinity, deltaPlays: 1, track: track, revision: 2, at: Date(timeIntervalSince1970: 200)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertNil(h, "非有限 deltaSeconds 不应写入")
    }

    func testNegativeDeltaPlaysRejected() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: -1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertNil(h, "负数 deltaPlays 不应写入")
    }

    func testSnapshotInvalidPositionRejected() async throws {
        let store = try await makeStore()
        let snapNeg = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A", position: -10, duration: 300, playedAt: Date(timeIntervalSince1970: 100))
        let snapNaN = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A", position: 50, duration: .nan, playedAt: Date(timeIntervalSince1970: 100))
        await store.apply(.historySnapshot(workID: 1, snapshot: snapNeg, revision: 1, at: Date(timeIntervalSince1970: 100)))
        await store.apply(.historySnapshot(workID: 1, snapshot: snapNaN, revision: 2, at: Date(timeIntervalSince1970: 100)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertNil(h, "无效 position/duration 不应写入")
    }

    func testSessionTickNegativeDeltaRejected() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))
        await store.apply(.sessionTick(sessionID: "s1", deltaSeconds: -5, revision: 2, at: Date(timeIntervalSince1970: 110)))
        await store.apply(.sessionTick(sessionID: "s1", deltaSeconds: 10, revision: 2, at: Date(timeIntervalSince1970: 110)))

        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertEqual(s?.listenSeconds, 10, "负数 delta 不应累加，合法 delta revision=2 应写入")
    }

    // MARK: - active session revision 增量

    func testActiveSessionTickIncrements() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))
        await store.apply(.sessionTick(sessionID: "s1", deltaSeconds: 10, revision: 2, at: Date(timeIntervalSince1970: 110)))
        await store.apply(.sessionTick(sessionID: "s1", deltaSeconds: 10, revision: 3, at: Date(timeIntervalSince1970: 120)))

        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertNotNil(s)
        XCTAssertEqual(s?.listenSeconds, 20)
        XCTAssertEqual(s?.isClosed, false)
        XCTAssertEqual(s?.revision, 3)
        XCTAssertNil(s?.endedAt)
    }

    // MARK: - closed session 拒绝后续 tick

    func testClosedSessionRejectsTick() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))
        await store.apply(.sessionTick(sessionID: "s1", deltaSeconds: 10, revision: 2, at: Date(timeIntervalSince1970: 110)))
        await store.apply(.sessionClose(sessionID: "s1", endedAt: Date(timeIntervalSince1970: 120), revision: 3))
        await store.apply(.sessionTick(sessionID: "s1", deltaSeconds: 99, revision: 4, at: Date(timeIntervalSince1970: 130)))

        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertEqual(s?.listenSeconds, 10, "closed 后 tick 不应累加")
        XCTAssertEqual(s?.isClosed, true)
        XCTAssertEqual(s?.endedAt?.timeIntervalSince1970, 120)
    }

    func testSessionTickOldRevisionDropped() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))
        await store.apply(.sessionTick(sessionID: "s1", deltaSeconds: 10, revision: 3, at: Date(timeIntervalSince1970: 120)))
        await store.apply(.sessionTick(sessionID: "s1", deltaSeconds: 5, revision: 2, at: Date(timeIntervalSince1970: 110)))

        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertEqual(s?.listenSeconds, 10, "旧 revision tick 应被丢弃")
        XCTAssertEqual(s?.revision, 3)
    }

    // MARK: - closed session 不可重新打开

    func testClosedSessionDoesNotReopenWithHigherRevisionStart() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))
        await store.apply(.sessionTick(sessionID: "s1", deltaSeconds: 10, revision: 2, at: Date(timeIntervalSince1970: 110)))
        await store.apply(.sessionClose(sessionID: "s1", endedAt: Date(timeIntervalSince1970: 120), revision: 3))
        let track2 = PlaybackTrackRef(workID: 99, trackHash: "99/f1", trackTitle: "Z")
        await store.apply(.sessionStart(workID: 99, track: track2, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 200), statisticalDay: statDay, initialTrackCount: 1, revision: 99))

        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertEqual(s?.isClosed, true, "closed 不可 reopen")
        XCTAssertEqual(s?.workID, 1, "workID 不应被覆盖")
        XCTAssertEqual(s?.listenSeconds, 10, "listenSeconds 不应被清零")
        XCTAssertEqual(s?.endedAt?.timeIntervalSince1970, 120, "endedAt 不应被清空")
        XCTAssertEqual(s?.revision, 3, "revision 不应被推进")
    }

    func testActiveSessionDuplicateStartDoesNotReset() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))
        await store.apply(.sessionTick(sessionID: "s1", deltaSeconds: 10, revision: 2, at: Date(timeIntervalSince1970: 110)))
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 200), statisticalDay: statDay, initialTrackCount: 1, revision: 5))

        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertEqual(s?.listenSeconds, 10, "重复 start 不应清零累计")
        XCTAssertEqual(s?.isClosed, false)
        XCTAssertEqual(s?.revision, 2, "revision 不应被重复 start 推进")
        XCTAssertEqual(s?.startedAt.timeIntervalSince1970, 100, "startedAt 不应被覆盖")
    }

    // MARK: - apply(event) 分发

    func testApplyRoutesHistoryDelta() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 2, trackHash: "2/f1", trackTitle: "B")
        await store.apply(.historyDelta(workID: 2, deltaSeconds: 30, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))
        let h = await store.fetchHistory(workID: 2)
        XCTAssertEqual(h?.totalListenSeconds, 30)
    }

    func testApplyRoutesSessionClose() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 2, trackHash: "2/f1", trackTitle: "B")
        await store.apply(.sessionStart(workID: 2, track: track, sessionID: "s2", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))
        await store.apply(.sessionClose(sessionID: "s2", endedAt: Date(timeIntervalSince1970: 200), revision: 2))
        let s = await store.fetchSession(sessionID: "s2")
        XCTAssertEqual(s?.isClosed, true)
    }

    // MARK: - container nil 降级

    func testContainerNilDegradesNoop() async {
        let store = PlaybackPersistenceStore(container: nil)
        let available = await store.isAvailable
        XCTAssertFalse(available)
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))
        let h = await store.fetchHistory(workID: 1)
        XCTAssertNil(h)
    }

    // MARK: - 查询排序

    func testFetchRecentHistoriesOrdering() async throws {
        let store = try await makeStore()
        let t1 = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        let t2 = PlaybackTrackRef(workID: 2, trackHash: "2/f1", trackTitle: "B")
        let t3 = PlaybackTrackRef(workID: 3, trackHash: "3/f1", trackTitle: "C")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 1, deltaPlays: 1, track: t1, revision: 1, at: Date(timeIntervalSince1970: 300)))
        await store.apply(.historyDelta(workID: 2, deltaSeconds: 1, deltaPlays: 1, track: t2, revision: 1, at: Date(timeIntervalSince1970: 100)))
        await store.apply(.historyDelta(workID: 3, deltaSeconds: 1, deltaPlays: 1, track: t3, revision: 1, at: Date(timeIntervalSince1970: 200)))

        let recent = await store.fetchRecentHistories(limit: 10)
        XCTAssertEqual(recent.count, 3)
        XCTAssertEqual(recent[0].workID, 1, "最近播放在最前")
        XCTAssertEqual(recent[1].workID, 3)
        XCTAssertEqual(recent[2].workID, 2)
    }

    // MARK: - limit <= 0 返回空

    func testFetchRecentHistoriesLimitZeroReturnsEmpty() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 1, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))

        let recent = await store.fetchRecentHistories(limit: 0)
        XCTAssertTrue(recent.isEmpty, "limit=0 应返回空数组")
        let recentNeg = await store.fetchRecentHistories(limit: -5)
        XCTAssertTrue(recentNeg.isEmpty, "limit<0 应返回空数组")
    }

    func testFetchRecentSessionsLimitZeroReturnsEmpty() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))

        let recent = await store.fetchRecentSessions(limit: 0)
        XCTAssertTrue(recent.isEmpty, "limit=0 应返回空数组")
    }

    // MARK: - 查询返回值

    /// 验证历史查询返回完整的业务字段快照。
    func testFetchHistoryReturnsDTORecord() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "音轨A",
                                     workTitle: "作品A", circleName: "社团X",
                                     sourceID: "RJ01234567", queueIndex: 2,
                                     queueCount: 5, completed: false)
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertNotNil(h)
        XCTAssertEqual(h?.workID, 1)
        XCTAssertEqual(h?.totalListenSeconds, 10)
        XCTAssertEqual(h?.playCount, 1)
        XCTAssertEqual(h?.lastTrackHash, "1/f1")
        XCTAssertEqual(h?.lastTrackTitle, "音轨A")
        XCTAssertEqual(h?.workTitle, "作品A")
        XCTAssertEqual(h?.circleName, "社团X")
        XCTAssertEqual(h?.sourceID, "RJ01234567")
        XCTAssertEqual(h?.queueIndex, 2)
        XCTAssertEqual(h?.queueCount, 5)
        XCTAssertEqual(h?.completed, false)
    }

    /// 验证会话查询返回统计日与音轨数。
    func testFetchSessionReturnsDTORecord() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 3, revision: 1))

        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertNotNil(s)
        XCTAssertEqual(s?.sessionID, "s1")
        XCTAssertEqual(s?.workID, 1)
        XCTAssertEqual(s?.isClosed, false)
        XCTAssertEqual(s?.statisticalDay, statDay)
        XCTAssertEqual(s?.trackCount, 3)
    }

    /// 验证最近历史查询返回值数组。
    func testFetchRecentHistoriesReturnsDTOArray() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 1, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))
        let recent = await store.fetchRecentHistories(limit: 10)
        XCTAssertEqual(recent.count, 1)
        XCTAssertEqual(recent[0].workID, 1)
    }

    /// 验证活动会话查询返回值数组。
    func testFetchActiveSessionsReturnsDTOArray() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))
        let active = await store.fetchActiveSessions()
        XCTAssertEqual(active.count, 1)
        XCTAssertEqual(active[0].sessionID, "s1")
        XCTAssertEqual(active[0].isClosed, false)
    }

    // MARK: - 会话初始化时固化统计日与音轨数

    /// 空统计日不创建会话。
    func testSessionStartEmptyStatisticalDayRejected() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: "", initialTrackCount: 1, revision: 1))

        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertNil(s, "空 statisticalDay 不应创建会话")
    }

    /// 验证音轨数小于 1 时不会创建会话。
    func testSessionStartInitialTrackCountLessThanOneRejected() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 0, revision: 1))

        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertNil(s, "initialTrackCount < 1 不应创建会话")
    }

    /// 会话创建后统计日与初始音轨数保持不变。
    func testSessionStartPersistsStatisticalDayAndTrackCount() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: "2024-06-15", initialTrackCount: 2, revision: 1))
        await store.apply(.sessionTick(sessionID: "s1", deltaSeconds: 10, revision: 2, at: Date(timeIntervalSince1970: 110)))

        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertEqual(s?.statisticalDay, "2024-06-15", "statisticalDay 创建时固化")
        XCTAssertEqual(s?.trackCount, 2, "trackCount 创建时初始化为 initialTrackCount")
        XCTAssertEqual(s?.listenSeconds, 10)
    }

    // MARK: - 事件身份一致性

    /// 验证事件与音轨身份不一致时拒绝写入。
    func testHistoryDeltaIdentityMismatchRejected() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 999, trackHash: "999/f1", trackTitle: "Z")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))

        let h1 = await store.fetchHistory(workID: 1)
        let h999 = await store.fetchHistory(workID: 999)
        XCTAssertNil(h1, "身份不一致不应写入 workID=1")
        XCTAssertNil(h999, "身份不一致也不应写入 track.workID=999")
    }

    /// 验证事件与快照身份不一致时拒绝写入。
    func testHistorySnapshotIdentityMismatchRejected() async throws {
        let store = try await makeStore()
        let snap = PlaybackHistorySnapshot(workID: 999, trackHash: "999/f1", trackTitle: "Z", position: 50, duration: 300, playedAt: Date(timeIntervalSince1970: 100))
        await store.apply(.historySnapshot(workID: 1, snapshot: snap, revision: 1, at: Date(timeIntervalSince1970: 100)))

        let h1 = await store.fetchHistory(workID: 1)
        XCTAssertNil(h1, "身份不一致不应写入")
    }

    /// 验证会话与音轨身份不一致时拒绝创建。
    func testSessionStartIdentityMismatchRejected() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 999, trackHash: "999/f1", trackTitle: "Z")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))

        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertNil(s, "身份不一致不应创建会话")
    }

    /// 身份校验失败不推进 revision，后续合法事件仍可使用相同 revision。
    func testIdentityMismatchDoesNotAdvanceRevision() async throws {
        let store = try await makeStore()
        let badTrack = PlaybackTrackRef(workID: 999, trackHash: "999/f1", trackTitle: "Z")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: badTrack, revision: 1, at: Date(timeIntervalSince1970: 100)))
        // 合法 delta 同 revision=1 仍可写入（身份不一致未推进 revision）
        let goodTrack = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: goodTrack, revision: 1, at: Date(timeIntervalSince1970: 100)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h?.totalListenSeconds, 10, "身份不一致未推进 revision，合法同 revision 写入应成功")
    }

    // MARK: - revision 与队列校验

    /// 负数 revision 的历史增量拒绝写入。
    func testNegativeRevisionDeltaRejected() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: -1, at: Date(timeIntervalSince1970: 100)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertNil(h, "负数 revision 不应写入")
        // 拒绝非法输入后，合法 revision 仍可写入。
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))
        let h2 = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h2?.totalListenSeconds, 10)
    }

    /// 负数 revision 的会话创建请求被拒绝。
    func testNegativeRevisionSessionStartRejected() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: -1))

        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertNil(s, "负数 revision 不应创建会话")
    }

    /// 空会话标识不创建会话。
    func testEmptySessionIDRejected() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))

        let s = await store.fetchSession(sessionID: "")
        XCTAssertNil(s, "空 sessionID 不应创建会话")
    }

    /// queueCount 大于零时，超出队列范围的索引拒绝写入。
    func testDeltaInvalidQueueIndexRejected() async throws {
        let store = try await makeStore()
        // queueIndex=5, queueCount=3 → 5>=3 非法
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A", queueIndex: 5, queueCount: 3)
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertNil(h, "queueIndex>=queueCount 不应写入")
    }

    /// queueCount 为零表示队列未知，此时非负索引有效。
    func testDeltaZeroQueueCountAllowsAnyIndex() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A", queueIndex: 5, queueCount: 0)
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertNotNil(h, "queueCount=0 表示未知队列，queueIndex 任意 >=0 合法")
        XCTAssertEqual(h?.queueIndex, 5)
    }

    /// 负数队列索引拒绝写入快照。
    func testSnapshotNegativeQueueIndexRejected() async throws {
        let store = try await makeStore()
        let snap = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A", position: 50, duration: 300, playedAt: Date(timeIntervalSince1970: 100), queueIndex: -1, queueCount: 3)
        await store.apply(.historySnapshot(workID: 1, snapshot: snap, revision: 1, at: Date(timeIntervalSince1970: 100)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertNil(h, "负数 queueIndex 不应写入")
    }

    // MARK: - 迟到增量不回退最新展示快照

    /// 较新的快照先写入，随后迟到但 revision 有效的增量仍可累计。
    /// 展示字段仍保留最新快照信息。
    func testLateDeltaDoesNotRegressLatestSnapshotMetadata() async throws {
        let store = try await makeStore()
        // snapshot 先写：lastPosition=100, lastTrackHash="snap", playedAt=200
        let snap = PlaybackHistorySnapshot(workID: 1, trackHash: "1/snap", trackTitle: "快照轨", position: 100, duration: 300, playedAt: Date(timeIntervalSince1970: 200), workTitle: "快照作品", circleName: "快照社团", sourceID: "RJ0001", queueIndex: 1, queueCount: 5, completed: true)
        await store.apply(.historySnapshot(workID: 1, snapshot: snap, revision: 1, at: Date(timeIntervalSince1970: 200)))
        // 迟到 delta：at=100 < lastPlayedAt=200，revision=2 合法（> deltaLatestRevision=0）
        // 使用不同于快照的合法队列索引。
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/delta", trackTitle: "增量轨", workTitle: "增量作品", circleName: "增量社团", sourceID: "RJ0002", queueIndex: 4, queueCount: 9, completed: false)
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 2, at: Date(timeIntervalSince1970: 100)))

        let h = await store.fetchHistory(workID: 1)
        // 累计值应增加
        XCTAssertEqual(h?.totalListenSeconds, 10, "迟到 delta 应累计")
        XCTAssertEqual(h?.playCount, 1)
        // 展示字段应保持 snapshot（不被迟到 delta 回退）
        XCTAssertEqual(h?.lastTrackHash, "1/snap", "迟到 delta 不应回退 lastTrackHash")
        XCTAssertEqual(h?.lastTrackTitle, "快照轨")
        XCTAssertEqual(h?.lastPosition, 100)
        XCTAssertEqual(h?.workTitle, "快照作品")
        XCTAssertEqual(h?.circleName, "快照社团")
        XCTAssertEqual(h?.sourceID, "RJ0001")
        XCTAssertEqual(h?.queueIndex, 1)
        XCTAssertEqual(h?.queueCount, 5)
        XCTAssertEqual(h?.completed, true)
        XCTAssertEqual(h?.lastPlayedAt.timeIntervalSince1970, 200, "lastPlayedAt 保持 snapshot 时间")
        XCTAssertEqual(h?.updatedAt.timeIntervalSince1970, 200, "updatedAt 不应被迟到 delta 回退")
    }

    /// 较新的增量事件可以推进展示元数据。
    func testRecentDeltaAdvancesMetadata() async throws {
        let store = try await makeStore()
        let snap = PlaybackHistorySnapshot(workID: 1, trackHash: "1/snap", trackTitle: "快照轨", position: 100, duration: 300, playedAt: Date(timeIntervalSince1970: 200))
        await store.apply(.historySnapshot(workID: 1, snapshot: snap, revision: 1, at: Date(timeIntervalSince1970: 200)))
        // 更新 delta：at=300 > lastPlayedAt=200
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/delta", trackTitle: "增量轨", workTitle: "增量作品")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 2, at: Date(timeIntervalSince1970: 300)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h?.totalListenSeconds, 10)
        XCTAssertEqual(h?.lastTrackHash, "1/delta", "较新 delta 应推进 lastTrackHash")
        XCTAssertEqual(h?.lastTrackTitle, "增量轨")
        XCTAssertEqual(h?.workTitle, "增量作品")
        XCTAssertEqual(h?.lastPlayedAt.timeIntervalSince1970, 300)
        XCTAssertEqual(h?.updatedAt.timeIntervalSince1970, 300)
    }

    /// 新建记录直接写入事件数据。
    func testDeltaNewRecordWritesPayload() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A", workTitle: "W")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h?.totalListenSeconds, 10)
        XCTAssertEqual(h?.lastTrackHash, "1/f1")
        XCTAssertEqual(h?.workTitle, "W")
    }

    // MARK: - 两类事件的 revision 行为

    /// 相同 revision 的增量和快照均可应用，两类写入互不阻断。
    func testDeltaAndSnapshotSameGenerationBothApplied() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        let snap = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A", position: 80, duration: 300, playedAt: Date(timeIntervalSince1970: 150))
        // 同一逻辑采样的 delta 与 snapshot 使用相同 revision。
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 5, at: Date(timeIntervalSince1970: 150)))
        await store.apply(.historySnapshot(workID: 1, snapshot: snap, revision: 5, at: Date(timeIntervalSince1970: 150)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h?.totalListenSeconds, 10, "delta 同 generation 累计")
        XCTAssertEqual(h?.lastPosition, 80, "snapshot 同 generation 覆盖")
    }

    /// 清除标记阻止旧 revision 的增量与快照复活记录。
    func testClearHigherGenerationBlocksBothStreams() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 3, at: Date(timeIntervalSince1970: 100)))
        // 清理 revision 高于已有记录。
        await store.apply(.clearHistory(workID: 1, revision: 5, at: Date(timeIntervalSince1970: 200)))
        // 两类事件的 revision 均低于墓碑，应拒绝写入。
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 4, at: Date(timeIntervalSince1970: 150)))
        let snap = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f2", trackTitle: "B", position: 50, duration: 300, playedAt: Date(timeIntervalSince1970: 150))
        await store.apply(.historySnapshot(workID: 1, snapshot: snap, revision: 4, at: Date(timeIntervalSince1970: 150)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertNil(h, "clear 后两类迟到事件都应被 tombstone 阻止")
    }

    /// 清除后更新的增量与快照可重新创建或更新记录。
    func testAfterClearHigherGenerationBothStreamsRevive() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 3, at: Date(timeIntervalSince1970: 100)))
        await store.apply(.clearHistory(workID: 1, revision: 5, at: Date(timeIntervalSince1970: 200)))
        // 高于清理 revision 的增量和快照可重新创建记录。
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 5, deltaPlays: 1, track: track, revision: 6, at: Date(timeIntervalSince1970: 300)))
        let snap = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f2", trackTitle: "B", position: 70, duration: 300, playedAt: Date(timeIntervalSince1970: 300))
        await store.apply(.historySnapshot(workID: 1, snapshot: snap, revision: 7, at: Date(timeIntervalSince1970: 300)))

        let h = await store.fetchHistory(workID: 1)
        XCTAssertNotNil(h, "更高 generation 可重新产生历史")
        XCTAssertEqual(h?.totalListenSeconds, 5, "新 delta 重新累计")
        XCTAssertEqual(h?.lastPosition, 70, "新 snapshot 覆盖")
        XCTAssertEqual(h?.lastTrackHash, "1/f2")
    }

    // MARK: - 会话时间不得回拨

    /// 时间早于最后活动时间的 tick 被丢弃且不推进 revision。
    func testTickBeforeLastActiveAtDropped() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))
        await store.apply(.sessionTick(sessionID: "s1", deltaSeconds: 10, revision: 2, at: Date(timeIntervalSince1970: 120)))
        // 时间早于最后活动时间的 tick 应丢弃。
        await store.apply(.sessionTick(sessionID: "s1", deltaSeconds: 5, revision: 3, at: Date(timeIntervalSince1970: 110)))

        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertEqual(s?.listenSeconds, 10, "回拨 tick 不应累计")
        XCTAssertEqual(s?.revision, 2, "回拨 tick 不应推进 revision")
        XCTAssertEqual(s?.lastActiveAt.timeIntervalSince1970, 120, "lastActiveAt 不应被回拨")
        // 被拒绝的 tick 不推进 revision，后续合法 tick 仍可写入。
        await store.apply(.sessionTick(sessionID: "s1", deltaSeconds: 5, revision: 3, at: Date(timeIntervalSince1970: 130)))
        let s2 = await store.fetchSession(sessionID: "s1")
        XCTAssertEqual(s2?.listenSeconds, 15, "回拨 tick 后合法 tick 应写入")
        XCTAssertEqual(s2?.revision, 3)
    }

    /// 关闭时间早于最后活动时间时拒绝关闭，且后续合法时间可用相同 revision 成功关闭。
    func testCloseEndedAtBeforeLastActiveAtRejected() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))
        await store.apply(.sessionTick(sessionID: "s1", deltaSeconds: 10, revision: 2, at: Date(timeIntervalSince1970: 120)))
        // 结束时间早于最后活动时间，应拒绝且不推进 revision。
        await store.apply(.sessionClose(sessionID: "s1", endedAt: Date(timeIntervalSince1970: 110), revision: 3))

        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertEqual(s?.isClosed, false, "endedAt < lastActiveAt 不应关闭")
        XCTAssertNil(s?.endedAt)
        XCTAssertEqual(s?.revision, 2, "拒绝关闭不应推进 revision")
        // 被拒绝的关闭不推进 revision，后续合法时间仍可关闭会话。
        await store.apply(.sessionClose(sessionID: "s1", endedAt: Date(timeIntervalSince1970: 130), revision: 3))
        let s2 = await store.fetchSession(sessionID: "s1")
        XCTAssertEqual(s2?.isClosed, true)
        XCTAssertEqual(s2?.endedAt?.timeIntervalSince1970, 130)
        XCTAssertEqual(s2?.lastActiveAt.timeIntervalSince1970, 130)
        XCTAssertEqual(s2?.updatedAt.timeIntervalSince1970, 130)
    }

    /// 验证结束时间等于最后活动时间时允许关闭。
    func testCloseEndedAtEqualsLastActiveAtAccepted() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))
        await store.apply(.sessionTick(sessionID: "s1", deltaSeconds: 10, revision: 2, at: Date(timeIntervalSince1970: 120)))
        // 结束时间等于最后活动时间的边界允许关闭。
        await store.apply(.sessionClose(sessionID: "s1", endedAt: Date(timeIntervalSince1970: 120), revision: 3))

        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertEqual(s?.isClosed, true, "endedAt == lastActiveAt 应关闭")
        XCTAssertEqual(s?.endedAt?.timeIntervalSince1970, 120)
        XCTAssertEqual(s?.lastActiveAt.timeIntervalSince1970, 120)
        XCTAssertEqual(s?.updatedAt.timeIntervalSince1970, 120)
    }

    /// 验证关闭后结束时间、最后活动时间与更新时间一致。
    func testCloseConsistencyAllFieldsEqualEndedAt() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))
        await store.apply(.sessionTick(sessionID: "s1", deltaSeconds: 10, revision: 2, at: Date(timeIntervalSince1970: 150)))
        // close endedAt=160 >= lastActiveAt=150 成功，三者一致取 endedAt
        await store.apply(.sessionClose(sessionID: "s1", endedAt: Date(timeIntervalSince1970: 160), revision: 3))

        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertEqual(s?.isClosed, true)
        XCTAssertEqual(s?.endedAt?.timeIntervalSince1970, 160)
        XCTAssertEqual(s?.lastActiveAt.timeIntervalSince1970, 160, "lastActiveAt 取 endedAt 一致")
        XCTAssertEqual(s?.updatedAt.timeIntervalSince1970, 160, "updatedAt 取 endedAt 一致")
    }

    // MARK: - 分页、计数与继续收听查询

    /// 分页按最近播放时间降序，offset 与 limit 决定结果范围。
    func testFetchRecentHistoriesPagePagination() async throws {
        let store = try await makeStore()
        for i in 1...5 {
            let track = PlaybackTrackRef(workID: i, trackHash: "\(i)/f1", trackTitle: "T\(i)")
            await store.apply(.historyDelta(workID: i, deltaSeconds: 1, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: Double(i) * 100)))
        }
        // 降序：[5,4,3,2,1]；offset=2 跳过 5,4，limit=2 取 3,2
        let result = await store.fetchRecentHistoriesPage(offset: 2, limit: 2)
        let page = try result.get()
        XCTAssertEqual(page.count, 2)
        XCTAssertEqual(page[0].workID, 3)
        XCTAssertEqual(page[1].workID, 2)
    }

    /// 非正数 limit 返回空成功结果。
    func testFetchRecentHistoriesPageLimitZeroReturnsSuccessEmpty() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 1, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))
        let r0 = await store.fetchRecentHistoriesPage(offset: 0, limit: 0)
        if case .success(let arr) = r0 { XCTAssertTrue(arr.isEmpty) } else { XCTFail("limit=0 应返回 success([])") }
        let rNeg = await store.fetchRecentHistoriesPage(offset: 0, limit: -3)
        if case .success(let arr) = rNeg { XCTAssertTrue(arr.isEmpty) } else { XCTFail("limit<0 应返回 success([])") }
    }

    /// 空数据仍返回成功的零计数。
    func testCountHistories() async throws {
        let store = try await makeStore()
        let empty = try await store.countHistories().get()
        XCTAssertEqual(empty, 0, "无数据应返回 success(0)")
        for i in 1...3 {
            let track = PlaybackTrackRef(workID: i, trackHash: "\(i)/f1", trackTitle: "T")
            await store.apply(.historyDelta(workID: i, deltaSeconds: 1, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: Double(i) * 100)))
        }
        let count = try await store.countHistories().get()
        XCTAssertEqual(count, 3)
    }

    /// 只返回符合继续收听条件的记录。
    func testFetchContinueListeningFiltersEligible() async throws {
        let store = try await makeStore()
        // eligible：pos=50,dur=300,hash 非空,completed=false
        let elig = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A", position: 50, duration: 300, playedAt: Date(timeIntervalSince1970: 300))
        // 已完成记录不应续播。
        let comp = PlaybackHistorySnapshot(workID: 2, trackHash: "2/f1", trackTitle: "B", position: 50, duration: 300, playedAt: Date(timeIntervalSince1970: 290), completed: true)
        // 剩余时间不足续播阈值。
        let near = PlaybackHistorySnapshot(workID: 3, trackHash: "3/f1", trackTitle: "C", position: 295, duration: 300, playedAt: Date(timeIntervalSince1970: 280))
        // 播放位置未达到续播阈值。
        let short = PlaybackHistorySnapshot(workID: 4, trackHash: "4/f1", trackTitle: "D", position: 3, duration: 300, playedAt: Date(timeIntervalSince1970: 270))
        // 无音轨 hash，不能定位续播目标。
        let noHash = PlaybackHistorySnapshot(workID: 5, trackHash: "", trackTitle: "E", position: 50, duration: 300, playedAt: Date(timeIntervalSince1970: 260))
        await store.apply(.historySnapshot(workID: 1, snapshot: elig, revision: 1, at: Date(timeIntervalSince1970: 300)))
        await store.apply(.historySnapshot(workID: 2, snapshot: comp, revision: 1, at: Date(timeIntervalSince1970: 290)))
        await store.apply(.historySnapshot(workID: 3, snapshot: near, revision: 1, at: Date(timeIntervalSince1970: 280)))
        await store.apply(.historySnapshot(workID: 4, snapshot: short, revision: 1, at: Date(timeIntervalSince1970: 270)))
        await store.apply(.historySnapshot(workID: 5, snapshot: noHash, revision: 1, at: Date(timeIntervalSince1970: 260)))

        let result = try await store.fetchContinueListening(limit: 4).get()
        XCTAssertEqual(result.count, 1, "只有一条 eligible")
        XCTAssertEqual(result[0].workID, 1)
    }

    /// 继续收听结果按最近播放时间降序并遵守查询上限。
    func testFetchContinueListeningLimit4() async throws {
        let store = try await makeStore()
        for i in 1...6 {
            let snap = PlaybackHistorySnapshot(workID: i, trackHash: "\(i)/f1", trackTitle: "T\(i)", position: 50, duration: 300, playedAt: Date(timeIntervalSince1970: Double(i) * 100))
            await store.apply(.historySnapshot(workID: i, snapshot: snap, revision: 1, at: Date(timeIntervalSince1970: Double(i) * 100)))
        }
        let result = try await store.fetchContinueListening(limit: 4).get()
        XCTAssertEqual(result.count, 4, "limit=4 截取前 4")
        XCTAssertEqual(result[0].workID, 6, "降序首条为最近")
        XCTAssertEqual(result[3].workID, 3)
    }

    /// 前置不合格记录较多时，后续合格记录仍应出现在结果中。
    func testFetchContinueListeningBeyondPoolOf50() async throws {
        let store = try await makeStore()
        // 前 50 条不合格（completed=true），lastPlayedAt 较新（101..150）。
        for i in 1...50 {
            let snap = PlaybackHistorySnapshot(workID: i, trackHash: "\(i)/f1", trackTitle: "T\(i)", position: 50, duration: 300, playedAt: Date(timeIntervalSince1970: Double(100 + i)), completed: true)
            await store.apply(.historySnapshot(workID: i, snapshot: snap, revision: 1, at: Date(timeIntervalSince1970: Double(100 + i))))
        }
        // 第 51 条合格（completed=false, pos=50, dur=300, hash 非空），lastPlayedAt 最旧（50）。
        let elig51 = PlaybackHistorySnapshot(workID: 51, trackHash: "51/f1", trackTitle: "T51", position: 50, duration: 300, playedAt: Date(timeIntervalSince1970: 50))
        await store.apply(.historySnapshot(workID: 51, snapshot: elig51, revision: 1, at: Date(timeIntervalSince1970: 50)))

        let result = try await store.fetchContinueListening(limit: 4).get()
        XCTAssertEqual(result.count, 1, "前 50 不合格，第 51 合格应被返回（移除 50 上限）")
        XCTAssertEqual(result[0].workID, 51)
    }

    /// 不可用容器返回失败，与成功的空结果区分。
    func testContainerNilReturnsFailureUnavailable() async {
        let store = PlaybackPersistenceStore(container: nil)
        let page = await store.fetchRecentHistoriesPage(offset: 0, limit: 10)
        if case .failure(.unavailable) = page {} else { XCTFail("分页查询 nil 容器应为 .failure(.unavailable)") }
        let count = await store.countHistories()
        if case .failure(.unavailable) = count {} else { XCTFail("计数 nil 容器应为 .failure(.unavailable)") }
        let cont = await store.fetchContinueListening(limit: 4)
        if case .failure(.unavailable) = cont {} else { XCTFail("继续收听 nil 容器应为 .failure(.unavailable)") }
    }

    /// 验证有效空容器与不可用容器分别返回成功与失败。
    func testErrorDistinguishableFromEmpty() async throws {
        let store = try await makeStore()
        // 空数据是 success（非 failure）
        let emptyPage = await store.fetchRecentHistoriesPage(offset: 0, limit: 10)
        if case .success(let arr) = emptyPage { XCTAssertTrue(arr.isEmpty) } else { XCTFail("空数据应为 success") }
        let emptyCount = await store.countHistories()
        if case .success(let c) = emptyCount { XCTAssertEqual(c, 0) } else { XCTFail("空计数应为 success(0)") }
        let emptyCont = await store.fetchContinueListening(limit: 4)
        if case .success(let arr) = emptyCont { XCTAssertTrue(arr.isEmpty) } else { XCTFail("空继续收听应为 success([])") }
        // nil 容器是 failure（与空数据 .success(0) 区分）
        let nilStore = PlaybackPersistenceStore(container: nil)
        let failCount = await nilStore.countHistories()
        if case .failure(.unavailable) = failCount {} else { XCTFail("nil 容器应为 .failure(.unavailable)，不应与空数据 .success(0) 混淆") }
    }

    /// 验证包含必要模型的内存容器可正常查询与写入。
    func testMemoryContainerWithThreeModelsSchema() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: PlaybackCheckpoint.self, WorkPlaybackHistory.self, ListeningSession.self, PrivacyTombstone.self,
            configurations: config
        )
        let store = PlaybackPersistenceStore(container: container)
        let count = try await store.countHistories().get()
        XCTAssertEqual(count, 0)
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))
        let countAfter = try await store.countHistories().get()
        XCTAssertEqual(countAfter, 1)
    }

    // MARK: - 复合写入

    /// 历史增量与会话 tick 在同一 ModelContext 中原子执行。
    func testApplyCompoundHistoryDeltaAndSessionTick() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))
        let op = CompoundPersistenceOperation(
            history: .delta(workID: 1, deltaSeconds: 10, deltaPlays: 0, track: track, revision: 1, at: Date(timeIntervalSince1970: 110)),
            session: .tick(sessionID: "s1", deltaSeconds: 10, revision: 2, at: Date(timeIntervalSince1970: 110)))
        let outcome = await store.applyCompound(op)
        XCTAssertTrue(outcome.isFullySuccessful, "复合写应成功")
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h?.totalListenSeconds, 10, "history delta 原子写入")
        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertEqual(s?.listenSeconds, 10, "session tick 原子写入")
    }

    /// 身份不匹配使复合历史操作失败，不能报告为成功。
    func testApplyCompoundPartialFailureHistoryIdentityMismatch() async throws {
        let store = try await makeStore()
        let badTrack = PlaybackTrackRef(workID: 999, trackHash: "999/f1", trackTitle: "Z")
        let op = CompoundPersistenceOperation(
            history: .delta(workID: 1, deltaSeconds: 10, deltaPlays: 0, track: badTrack, revision: 1, at: Date(timeIntervalSince1970: 100)),
            session: .none)
        let outcome = await store.applyCompound(op)
        XCTAssertFalse(outcome.historyApplied, "身份不一致 history 应失败")
        XCTAssertNotNil(outcome.diagnostics, "部分失败应有 diagnostics")
        let h = await store.fetchHistory(workID: 1)
        XCTAssertNil(h, "身份不一致不应写入")
    }

    /// 空操作被视为成功的复合写入。
    func testApplyCompoundNoneOpsFullySuccessful() async throws {
        let store = try await makeStore()
        let op = CompoundPersistenceOperation()
        let outcome = await store.applyCompound(op)
        XCTAssertTrue(outcome.isFullySuccessful, "none op 应成功")
        XCTAssertNil(outcome.diagnostics)
    }

    /// 空操作在容器不可用时仍返回降级诊断。
    func testApplyCompoundContainerNilDegrades() async {
        let store = PlaybackPersistenceStore(container: nil)
        let op = CompoundPersistenceOperation()
        let outcome = await store.applyCompound(op)
        XCTAssertTrue(outcome.historyApplied, "none op 在 nil container 应成功")
        XCTAssertTrue(outcome.sessionApplied)
        XCTAssertNotNil(outcome.diagnostics, "nil container 应有 diagnostics")
    }

    /// 迟到 revision 是正常无操作，不应作为失败上报。
    func testApplyCompoundLateRevisionDroppedIsNotError() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        let op1 = CompoundPersistenceOperation(
            history: .delta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 5, at: Date(timeIntervalSince1970: 100)),
            session: .none)
        _ = await store.applyCompound(op1)
        let op2 = CompoundPersistenceOperation(
            history: .delta(workID: 1, deltaSeconds: 99, deltaPlays: 1, track: track, revision: 3, at: Date(timeIntervalSince1970: 100)),
            session: .none)
        let outcome = await store.applyCompound(op2)
        XCTAssertTrue(outcome.historyApplied, "迟到丢弃是正常 no-op 不算错误")
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h?.totalListenSeconds, 10, "迟到 revision 不应累计")
    }

    /// 复合清除操作会删除已有历史。
    func testApplyCompoundClearHistory() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        let op1 = CompoundPersistenceOperation(
            history: .delta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)),
            session: .none)
        _ = await store.applyCompound(op1)
        let op2 = CompoundPersistenceOperation(
            history: .clear(workID: 1, revision: 2, at: Date(timeIntervalSince1970: 200)),
            session: .none)
        let outcome = await store.applyCompound(op2)
        XCTAssertTrue(outcome.isFullySuccessful)
        let h = await store.fetchHistory(workID: 1)
        XCTAssertNil(h, "clear 应删除历史")
    }

    /// 会话关闭事件可以更新完成状态。
    func testApplyCompoundSessionCloseWithCompleted() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))
        let op = CompoundPersistenceOperation(
            history: .none,
            session: .close(sessionID: "s1", endedAt: Date(timeIntervalSince1970: 120), revision: 2, completed: true))
        _ = await store.applyCompound(op)
        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertEqual(s?.isClosed, true)
        XCTAssertEqual(s?.completed, true, "completed=true 应设置")
    }

    /// completed 为 nil 时保留原有会话值。
    func testApplyCompoundSessionCloseNilCompletedPreservesValue() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A", completed: false)
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))
        let op = CompoundPersistenceOperation(
            history: .none,
            session: .close(sessionID: "s1", endedAt: Date(timeIntervalSince1970: 120), revision: 2, completed: nil))
        _ = await store.applyCompound(op)
        let s = await store.fetchSession(sessionID: "s1")
        XCTAssertEqual(s?.isClosed, true)
        XCTAssertEqual(s?.completed, false, "completed=nil 不改动")
    }

    /// 增量与快照在同一 context 中原子写入。
    func testApplyCompoundDeltaAndSnapshotAtomic() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        let snap = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A",
                                           position: 50, duration: 300, playedAt: Date(timeIntervalSince1970: 110),
                                           workTitle: "W", circleName: "C", sourceID: "S",
                                           queueIndex: 0, queueCount: 0, completed: false)
        let op = CompoundPersistenceOperation(
            history: .deltaAndSnapshot(workID: 1, deltaSeconds: 5, deltaPlays: 0, track: track,
                                       snapshot: snap, revision: 1, at: Date(timeIntervalSince1970: 110)),
            session: .none)
        let outcome = await store.applyCompound(op)
        XCTAssertTrue(outcome.isFullySuccessful, "deltaAndSnapshot 应成功")
        XCTAssertEqual(outcome.historyStatus, .applied, "deltaAndSnapshot 真实写入应 applied")
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h?.totalListenSeconds, 5, "delta 累计")
        XCTAssertEqual(h?.lastPosition, 50, "snapshot 覆盖 position")
    }

    /// 增量身份无效时，组合操作不能部分成功。
    func testApplyCompoundDeltaAndSnapshotDeltaFailure() async throws {
        let store = try await makeStore()
        let badTrack = PlaybackTrackRef(workID: 999, trackHash: "999/f1", trackTitle: "Z")
        let snap = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A",
                                           position: 50, duration: 300, playedAt: Date(timeIntervalSince1970: 110),
                                           workTitle: "W", circleName: "C", sourceID: "S",
                                           queueIndex: 0, queueCount: 0, completed: false)
        let op = CompoundPersistenceOperation(
            history: .deltaAndSnapshot(workID: 1, deltaSeconds: 5, deltaPlays: 0, track: badTrack,
                                       snapshot: snap, revision: 1, at: Date(timeIntervalSince1970: 110)),
            session: .none)
        let outcome = await store.applyCompound(op)
        XCTAssertEqual(outcome.historyStatus, .failed, "delta 身份不一致应 failed")
        XCTAssertNotNil(outcome.diagnostics)
    }

    /// 验证迟到 revision 被丢弃时返回 no-op 状态而非失败。
    func testApplyCompoundLateRevisionReturnsNoopStatus() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        let op1 = CompoundPersistenceOperation(
            history: .delta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 5, at: Date(timeIntervalSince1970: 100)),
            session: .none)
        _ = await store.applyCompound(op1)
        let op2 = CompoundPersistenceOperation(
            history: .delta(workID: 1, deltaSeconds: 99, deltaPlays: 1, track: track, revision: 3, at: Date(timeIntervalSince1970: 100)),
            session: .none)
        let outcome = await store.applyCompound(op2)
        XCTAssertEqual(outcome.historyStatus, .noop, "迟到 revision 应 noop")
        XCTAssertTrue(outcome.historyApplied, "兼容：noop 仍 historyApplied=true")
    }

    /// 验证已存在的 sessionID 不会重复创建会话。
    func testApplyCompoundSessionStartExistingReturnsNoopStatus() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))
        let op = CompoundPersistenceOperation(
            history: .none,
            session: .start(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 2))
        let outcome = await store.applyCompound(op)
        XCTAssertEqual(outcome.sessionStatus, .noop, "已存在 sessionID 应 noop")
        XCTAssertTrue(outcome.sessionApplied, "兼容：noop 仍 sessionApplied=true")
    }

    /// 验证 Store 不可用时的非空复合操作返回失败状态。
    func testApplyCompoundNilContainerNonNoneReturnsFailedStatus() async {
        let store = PlaybackPersistenceStore(container: nil)
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        let op = CompoundPersistenceOperation(
            history: .delta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)),
            session: .none)
        let outcome = await store.applyCompound(op)
        XCTAssertEqual(outcome.historyStatus, .failed, "nil container 非 none 应 failed")
        XCTAssertFalse(outcome.historyApplied)
    }

    // MARK: - 复合写入原子性

    /// 会话创建校验失败时，复合写中的历史增量也回滚，不落盘。
    func testApplyCompoundAtomicHistoryDeltaValidSessionStartInvalidRollsBack() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        let op = CompoundPersistenceOperation(
            history: .delta(workID: 1, deltaSeconds: 5, deltaPlays: 1, track: track, revision: 10, at: Date(timeIntervalSince1970: 100)),
            session: .start(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: -1))
        let r = await store.applyCompound(op)
        XCTAssertEqual(r.historyStatus, .failed, "事务回滚：history delta 也标 failed")
        XCTAssertEqual(r.sessionStatus, .failed, "session start 无效 failed")
        // history delta 未落盘（rollback）
        let h = await store.fetchHistory(workID: 1)
        XCTAssertNil(h, "history delta 因 session 失败回滚，未落盘")
    }

    /// 历史身份校验失败时，会话 tick 也回滚、不累计。
    func testApplyCompoundAtomicSessionTickValidHistoryIdentityInvalidRollsBack() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: statDay, initialTrackCount: 1, revision: 1))
        // history delta 身份不一致（workID=1 != track.workID=999）
        let badTrack = PlaybackTrackRef(workID: 999, trackHash: "999/f1", trackTitle: "Z")
        let op = CompoundPersistenceOperation(
            history: .delta(workID: 1, deltaSeconds: 5, deltaPlays: 0, track: badTrack, revision: 20, at: Date(timeIntervalSince1970: 200)),
            session: .tick(sessionID: "s1", deltaSeconds: 5, revision: 2, at: Date(timeIntervalSince1970: 200)))
        let r = await store.applyCompound(op)
        XCTAssertEqual(r.historyStatus, .failed, "history 身份不一致 failed")
        XCTAssertEqual(r.sessionStatus, .failed, "事务回滚：session tick 也标 failed")
        // session tick 未累计（rollback）
        let sessions = await store.fetchActiveSessions()
        XCTAssertEqual(sessions.first?.listenSeconds, 0, "session tick 因 history 失败回滚，未累计")
    }

    /// 快照校验失败时，复合写入中的增量也回滚。
    func testApplyCompoundAtomicDeltaAndSnapshotRollsBackOnSnapshotFailed() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        let badSnap = PlaybackHistorySnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A", position: -10, duration: 300, playedAt: Date(timeIntervalSince1970: 100))
        let op = CompoundPersistenceOperation(
            history: .deltaAndSnapshot(workID: 1, deltaSeconds: 5, deltaPlays: 1, track: track, snapshot: badSnap, revision: 30, at: Date(timeIntervalSince1970: 100)),
            session: .none)
        let r = await store.applyCompound(op)
        XCTAssertEqual(r.historyStatus, .failed, "snapshot 非法 → delta 也回滚")
        // history delta 未落盘（rollback）
        let h = await store.fetchHistory(workID: 1)
        XCTAssertNil(h, "delta 因 snapshot 失败回滚，未落盘")
    }

    /// 关闭操作因 revision 过旧被拒绝时，复合写入中的 tick 也回滚。
    func testApplyCompoundAtomicTickAndCloseRollsBackOnCloseNoop() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        let startDate = Date(timeIntervalSince1970: 100)
        // 先创建 session（revision=1, lastActiveAt=startDate）
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: startDate, statisticalDay: statDay, initialTrackCount: 1, revision: 1))
        // tickAndClose：tick revision=2（applied），但 close revision=1（<= session.revision=2 后 → noop）
        let op = CompoundPersistenceOperation(
            history: .none,
            session: .tickAndClose(sessionID: "s1", deltaSeconds: 5, tickRevision: 2, closeRevision: 1, endedAt: startDate, completed: nil))
        let r = await store.applyCompound(op)
        XCTAssertEqual(r.sessionStatus, .failed, "close noop → tickAndClose 回滚")
        // listenSeconds 不变（tick 回滚），closed 不变（close noop）
        let sessions = await store.fetchActiveSessions()
        XCTAssertEqual(sessions.first?.listenSeconds, 0, "tick 因 close noop 回滚，未累计")
        XCTAssertEqual(sessions.first?.isClosed, false, "closed 不变")
        XCTAssertEqual(sessions.first?.revision, 1, "revision 不变（tick 回滚）")
    }

    // MARK: - 按统计日查询收听日历

    /// 为日期查询提供确定性的 UTC 日历。
    private var utcCal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }

    /// 构造指定 UTC 日期和时间，避免手算时间戳。
    private func utcDate(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0) -> Date {
        var c = DateComponents()
        c.year = y; c.month = m; c.day = d; c.hour = h
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal.date(from: c) ?? Date(timeIntervalSince1970: 0)
    }

    /// 写入一条已固化统计日的会话。
    private func insertSession(_ store: PlaybackPersistenceStore,
                               workID: Int,
                               sessionID: String,
                               startedAt: Date,
                               statisticalDay: String,
                               revision: Int = 1) async {
        let track = PlaybackTrackRef(workID: workID, trackHash: "\(workID)/f1", trackTitle: "T\(workID)")
        await store.apply(.sessionStart(workID: workID, track: track, sessionID: sessionID,
                                        startedAt: startedAt, statisticalDay: statisticalDay,
                                        initialTrackCount: 1, revision: revision))
    }

    /// 按年份前缀查询会话，结果使用固化的 statisticalDay。
    func testFetchSessionsByYearPrefixReturnsDTOs() async throws {
        let store = try await makeStore()
        await insertSession(store, workID: 1, sessionID: "s1", startedAt: utcDate(2026, 1, 15), statisticalDay: "2026-01-15")
        await insertSession(store, workID: 2, sessionID: "s2", startedAt: utcDate(2026, 6, 1), statisticalDay: "2026-06-01")
        await insertSession(store, workID: 3, sessionID: "s3", startedAt: utcDate(2025, 12, 31), statisticalDay: "2025-12-31")
        let records = try await store.fetchSessions(statisticalDayPrefix: "2026-", offset: 0, limit: 100).get()
        XCTAssertEqual(records.count, 2, "2026- 前缀只返回 statisticalDay 属 2026 的 2 条")
        XCTAssertTrue(records.allSatisfy { $0.statisticalDay.hasPrefix("2026-") })
    }

    /// 验证会话按固化的统计日归属，而不是按开始时间归日。
    func testFetchSessions5OClockStatisticalDayNotStartedAt() async throws {
        let store = try await makeStore()
        // startedAt 2024-01-01 03:00（凌晨），统计日固化 2023-12-31（5:00 边界归属前一天）
        await insertSession(store, workID: 1, sessionID: "s1",
                            startedAt: utcDate(2024, 1, 1, 3),
                            statisticalDay: "2023-12-31")
        // 查 2024- 不应返回（尽管 startedAt 在 2024）
        let rec2024 = try await store.fetchSessions(statisticalDayPrefix: "2024-", offset: 0, limit: 100).get()
        XCTAssertTrue(rec2024.isEmpty, "按 statisticalDay 归属 2023，不应被 2024- 查到")
        // 查 2023- 应返回
        let rec2023 = try await store.fetchSessions(statisticalDayPrefix: "2023-", offset: 0, limit: 100).get()
        XCTAssertEqual(rec2023.count, 1)
        XCTAssertEqual(rec2023[0].statisticalDay, "2023-12-31")
    }

    /// 跨年时由统计日决定年份，与会话开始时间无关。
    func testFetchSessionsCrossYearAttribution() async throws {
        let store = try await makeStore()
        await insertSession(store, workID: 1, sessionID: "s1", startedAt: utcDate(2024, 1, 1, 3), statisticalDay: "2023-12-31")
        await insertSession(store, workID: 2, sessionID: "s2", startedAt: utcDate(2023, 12, 31, 20), statisticalDay: "2024-01-01")
        let r23 = try await store.fetchSessions(statisticalDayPrefix: "2023-", offset: 0, limit: 100).get()
        let r24 = try await store.fetchSessions(statisticalDayPrefix: "2024-", offset: 0, limit: 100).get()
        XCTAssertEqual(r23.count, 1)
        XCTAssertEqual(r23[0].sessionID, "s1")
        XCTAssertEqual(r24.count, 1)
        XCTAssertEqual(r24[0].sessionID, "s2")
    }

    /// 非法年份前缀返回成功的空结果。
    func testFetchSessionsInvalidPrefixReturnsSuccessEmpty() async throws {
        let store = try await makeStore()
        await insertSession(store, workID: 1, sessionID: "s1", startedAt: utcDate(2026, 1, 15), statisticalDay: "2026-01-15")
        let invalidPrefixes = ["2026", "20260", "abcd-", "2026-0", "2026-01", "202-", ""]
        for p in invalidPrefixes {
            let r = await store.fetchSessions(statisticalDayPrefix: p, offset: 0, limit: 100)
            if case .success(let arr) = r {
                XCTAssertTrue(arr.isEmpty, "非法 prefix \(p) 应返回 success([])")
            } else {
                XCTFail("非法 prefix \(p) 应返回 success([]) 非 failure")
            }
        }
    }

    /// 分页遵循统计日降序排列。
    func testFetchSessionsPaginationOffsetLimit() async throws {
        let store = try await makeStore()
        for i in 1...5 {
            await insertSession(store, workID: i, sessionID: "s\(i)",
                                startedAt: utcDate(2026, 1, i),
                                statisticalDay: "2026-01-0\(i)")
        }
        // 按统计日降序分页，offset 从排序后的记录中跳过条目。
        let page = try await store.fetchSessions(statisticalDayPrefix: "2026-", offset: 1, limit: 2).get()
        XCTAssertEqual(page.count, 2)
        XCTAssertEqual(page[0].statisticalDay, "2026-01-04")
        XCTAssertEqual(page[1].statisticalDay, "2026-01-03")
    }

    /// 统计日相同的会话再按开始时间降序排列。
    func testFetchSessionsSortStatisticalDayDescThenStartedAtDesc() async throws {
        let store = try await makeStore()
        await insertSession(store, workID: 1, sessionID: "s1", startedAt: utcDate(2026, 1, 15, 1), statisticalDay: "2026-01-15")
        await insertSession(store, workID: 2, sessionID: "s2", startedAt: utcDate(2026, 1, 15, 3), statisticalDay: "2026-01-15")
        await insertSession(store, workID: 3, sessionID: "s3", startedAt: utcDate(2026, 2, 1, 2), statisticalDay: "2026-02-01")
        let recs = try await store.fetchSessions(statisticalDayPrefix: "2026-", offset: 0, limit: 100).get()
        XCTAssertEqual(recs.count, 3)
        XCTAssertEqual(recs[0].statisticalDay, "2026-02-01", "statisticalDay DESC 优先")
        // 同 statisticalDay 2026-01-15 的两条，startedAt DESC: s2(3点) 在 s1(1点) 前
        XCTAssertEqual(recs[1].sessionID, "s2")
        XCTAssertEqual(recs[2].sessionID, "s1")
    }

    /// 非正数 limit 返回成功的空结果。
    func testFetchSessionsLimitZeroReturnsSuccessEmpty() async throws {
        let store = try await makeStore()
        await insertSession(store, workID: 1, sessionID: "s1", startedAt: utcDate(2026, 1, 15), statisticalDay: "2026-01-15")
        let r0 = await store.fetchSessions(statisticalDayPrefix: "2026-", offset: 0, limit: 0)
        if case .success(let arr) = r0 { XCTAssertTrue(arr.isEmpty) } else { XCTFail("limit=0 应 success([])") }
        let rNeg = await store.fetchSessions(statisticalDayPrefix: "2026-", offset: 0, limit: -5)
        if case .success(let arr) = rNeg { XCTAssertTrue(arr.isEmpty) } else { XCTFail("limit<0 应 success([])") }
    }

    /// 查询无匹配记录时返回成功的空结果。
    func testFetchSessionsEmptyReturnsSuccessEmpty() async throws {
        let store = try await makeStore()
        let r = await store.fetchSessions(statisticalDayPrefix: "2026-", offset: 0, limit: 100)
        if case .success(let arr) = r { XCTAssertTrue(arr.isEmpty) } else { XCTFail("无数据应 success([])") }
    }

    /// 容器不可用时，查询返回失败。
    func testFetchSessionsContainerNilReturnsUnavailable() async throws {
        let store = PlaybackPersistenceStore(container: nil)
        let r = await store.fetchSessions(statisticalDayPrefix: "2026-", offset: 0, limit: 100)
        if case .failure(let err) = r {
            XCTAssertEqual(err, .unavailable)
        } else { XCTFail("container nil 应 failure(.unavailable)") }
    }

    /// 按统计日年份前缀统计会话数。
    func testCountSessionsByYearPrefix() async throws {
        let store = try await makeStore()
        await insertSession(store, workID: 1, sessionID: "s1", startedAt: utcDate(2026, 1, 15), statisticalDay: "2026-01-15")
        await insertSession(store, workID: 2, sessionID: "s2", startedAt: utcDate(2026, 6, 1), statisticalDay: "2026-06-01")
        await insertSession(store, workID: 3, sessionID: "s3", startedAt: utcDate(2025, 12, 31), statisticalDay: "2025-12-31")
        let c26 = try await store.countSessions(statisticalDayPrefix: "2026-").get()
        let c25 = try await store.countSessions(statisticalDayPrefix: "2025-").get()
        let c24 = try await store.countSessions(statisticalDayPrefix: "2024-").get()
        XCTAssertEqual(c26, 2)
        XCTAssertEqual(c25, 1)
        XCTAssertEqual(c24, 0, "无 2024 数据返回 success(0)")
    }

    /// 非法年份前缀返回成功的零计数。
    func testCountSessionsInvalidPrefixReturnsSuccessZero() async throws {
        let store = try await makeStore()
        await insertSession(store, workID: 1, sessionID: "s1", startedAt: utcDate(2026, 1, 15), statisticalDay: "2026-01-15")
        for p in ["2026", "abcd-", "202-", ""] {
            let r = await store.countSessions(statisticalDayPrefix: p)
            if case .success(let n) = r { XCTAssertEqual(n, 0, "非法 prefix \(p) 应 success(0)") }
            else { XCTFail("非法 prefix \(p) 应 success(0) 非 failure") }
        }
    }

    /// 容器不可用时，年份计数查询返回失败。
    func testCountSessionsContainerNilReturnsUnavailable() async throws {
        let store = PlaybackPersistenceStore(container: nil)
        let r = await store.countSessions(statisticalDayPrefix: "2026-")
        if case .failure(let err) = r { XCTAssertEqual(err, .unavailable) }
        else { XCTFail("container nil 应 failure(.unavailable)") }
    }

    /// 年份列表按降序去重，并包含当前年。
    func testAvailableSessionYearsDescendingWithCurrentYear() async throws {
        let store = try await makeStore()
        await insertSession(store, workID: 1, sessionID: "s1", startedAt: utcDate(2025, 6, 1), statisticalDay: "2025-06-01")
        await insertSession(store, workID: 2, sessionID: "s2", startedAt: utcDate(2027, 1, 15), statisticalDay: "2027-01-15")
        let ref = utcDate(2025, 7, 22)
        let years = try await store.availableSessionYears(referenceDate: ref, calendar: utcCal).get()
        // 2025, 2027 + 当前年 2025 → 去重 [2027, 2025]
        XCTAssertEqual(years, [2027, 2025])
    }

    /// 没有会话记录时，年份列表仍包含当前年。
    func testAvailableSessionYearsEmptyReturnsCurrentYear() async throws {
        let store = try await makeStore()
        let ref = utcDate(2025, 7, 22)
        let years = try await store.availableSessionYears(referenceDate: ref, calendar: utcCal).get()
        XCTAssertEqual(years, [2025])
    }

    /// 年份从固化统计日计算，不按会话开始时间计算。
    func testAvailableSessionYearsUsesStatisticalDayNotStartedAt() async throws {
        let store = try await makeStore()
        // startedAt 2024-01-01 03:00，statisticalDay 2023-12-31（5:00 边界归属前一天）
        await insertSession(store, workID: 1, sessionID: "s1",
                            startedAt: utcDate(2024, 1, 1, 3),
                            statisticalDay: "2023-12-31")
        let ref = utcDate(2024, 1, 1, 3)
        let years = try await store.availableSessionYears(referenceDate: ref, calendar: utcCal).get()
        // statisticalDay 2023 + 当前年 2024 → [2024, 2023]
        XCTAssertEqual(years, [2024, 2023])
    }

    /// 非法统计日不应贡献可用年份。
    func testAvailableSessionYearsIgnoresInvalidStatisticalDay() async throws {
        let store = try await makeStore()
        await insertSession(store, workID: 1, sessionID: "s1", startedAt: utcDate(2026, 1, 15), statisticalDay: "2026-01-15")
        await insertSession(store, workID: 2, sessionID: "s2", startedAt: utcDate(2026, 2, 1), statisticalDay: "bad")
        await insertSession(store, workID: 3, sessionID: "s3", startedAt: utcDate(2026, 3, 1), statisticalDay: "abc-12-31")
        // 两种非法统计日格式都不应贡献年份。
        let ref = utcDate(2025, 7, 22)
        let years = try await store.availableSessionYears(referenceDate: ref, calendar: utcCal).get()
        XCTAssertEqual(years, [2026, 2025])
    }

    /// 容器不可用时，年份查询返回失败。
    func testAvailableSessionYearsContainerNilReturnsUnavailable() async throws {
        let store = PlaybackPersistenceStore(container: nil)
        let r = await store.availableSessionYears(referenceDate: Date(timeIntervalSince1970: 0), calendar: utcCal)
        if case .failure(let err) = r { XCTAssertEqual(err, .unavailable) }
        else { XCTFail("container nil 应 failure(.unavailable)") }
    }

    // MARK: - 严格校验统计日

    /// 查询仅返回格式与日历日期均有效的统计日。
    func testFetchSessionsFiltersInvalidAndRolledStatisticalDay() async throws {
        let store = try await makeStore()
        await insertSession(store, workID: 1, sessionID: "s1", startedAt: utcDate(2026, 1, 15), statisticalDay: "2026-01-15")
        await insertSession(store, workID: 2, sessionID: "s2", startedAt: utcDate(2026, 2, 1), statisticalDay: "2026-bad")
        await insertSession(store, workID: 3, sessionID: "s3", startedAt: utcDate(2026, 2, 1), statisticalDay: "2026-02-30")
        await insertSession(store, workID: 4, sessionID: "s4", startedAt: utcDate(2026, 3, 1), statisticalDay: "2026-13-01")
        let records = try await store.fetchSessions(statisticalDayPrefix: "2026-", offset: 0, limit: 100).get()
        XCTAssertEqual(records.count, 1, "只有 2026-01-15 严格合法，其余过滤")
        XCTAssertEqual(records[0].statisticalDay, "2026-01-15")
    }

    /// 计数时忽略格式错误或不存在的统计日。
    func testCountSessionsFiltersInvalidAndRolledStatisticalDay() async throws {
        let store = try await makeStore()
        await insertSession(store, workID: 1, sessionID: "s1", startedAt: utcDate(2026, 1, 15), statisticalDay: "2026-01-15")
        await insertSession(store, workID: 2, sessionID: "s2", startedAt: utcDate(2026, 2, 1), statisticalDay: "2026-02-30")
        await insertSession(store, workID: 3, sessionID: "s3", startedAt: utcDate(2026, 3, 1), statisticalDay: "2026-13-01")
        let count = try await store.countSessions(statisticalDayPrefix: "2026-").get()
        XCTAssertEqual(count, 1, "只有 2026-01-15 严格合法被计数")
    }

    /// 年份列表不采纳格式错误或不存在的统计日。
    func testAvailableSessionYearsIgnoresRolledAndInvalidDay() async throws {
        let store = try await makeStore()
        await insertSession(store, workID: 1, sessionID: "s1", startedAt: utcDate(2026, 2, 1), statisticalDay: "2026-02-30")
        await insertSession(store, workID: 2, sessionID: "s2", startedAt: utcDate(2026, 3, 1), statisticalDay: "2026-13-01")
        await insertSession(store, workID: 3, sessionID: "s3", startedAt: utcDate(2026, 1, 1), statisticalDay: "2026-bad")
        await insertSession(store, workID: 4, sessionID: "s4", startedAt: utcDate(2025, 6, 1), statisticalDay: "2025-06-01")
        // 无效统计日不贡献年份，唯一有效日期属于 2025。
        let ref = utcDate(2025, 7, 22)
        let years = try await store.availableSessionYears(referenceDate: ref, calendar: utcCal).get()
        XCTAssertEqual(years, [2025], "滚动/非法日不贡献年份，只有 2025 合法 + 当前年 2025 去重")
    }

    /// 无效记录在分页前过滤，不占用合法结果的分页名额。
    func testFetchSessionsPaginationSkipsInvalidRecords() async throws {
        let store = try await makeStore()
        // bad 字典序最大，DESC 排第一；合法 01-01/01-02/01-03 排其后
        await insertSession(store, workID: 0, sessionID: "s0", startedAt: utcDate(2026, 1, 1), statisticalDay: "2026-bad")
        await insertSession(store, workID: 1, sessionID: "s1", startedAt: utcDate(2026, 1, 1), statisticalDay: "2026-01-01")
        await insertSession(store, workID: 2, sessionID: "s2", startedAt: utcDate(2026, 1, 2), statisticalDay: "2026-01-02")
        await insertSession(store, workID: 3, sessionID: "s3", startedAt: utcDate(2026, 1, 3), statisticalDay: "2026-01-03")
        // 过滤后 DESC: [01-03, 01-02, 01-01]，offset=0 limit=2 → [01-03, 01-02]
        let page = try await store.fetchSessions(statisticalDayPrefix: "2026-", offset: 0, limit: 2).get()
        XCTAssertEqual(page.count, 2)
        XCTAssertEqual(page[0].statisticalDay, "2026-01-03")
        XCTAssertEqual(page[1].statisticalDay, "2026-01-02")
        // offset=2 limit=2 → [01-01]（bad 已过滤不占名额）
        let page2 = try await store.fetchSessions(statisticalDayPrefix: "2026-", offset: 2, limit: 2).get()
        XCTAssertEqual(page2.count, 1)
        XCTAssertEqual(page2[0].statisticalDay, "2026-01-01")
    }

    // MARK: - 隐私数据清理

    /// 单事务清理指定作品的历史、会话与检查点，并阻止迟到写入复活数据。
    func testClearWorkDataDeletesAllLayersAndSetsTombstone() async throws {
        let store = try await makeStore()
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track, revision: 1, at: Date(timeIntervalSince1970: 100)))
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: "2024-01-15", initialTrackCount: 1, revision: 1))
        let checkpoint = PlaybackCheckpointSnapshot(workID: 1, trackHash: "1/f1", trackTitle: "A",
                                                    position: 10, duration: 300, queueIndex: 0,
                                                    revision: 1, capturedAt: Date(timeIntervalSince1970: 100))
        let checkpointWrite = await store.applyCheckpointWrite(snapshot: checkpoint)
        XCTAssertEqual(checkpointWrite, .applied, "清理前须有实际断点")
        let (h, s, cp, diag) = await store.clearWorkData(workID: 1, revision: 100)
        XCTAssertEqual(h, .applied, "history 应 applied")
        XCTAssertEqual(s, .applied, "session 应 applied")
        XCTAssertEqual(cp, .applied, "checkpoint 应 applied")
        XCTAssertNil(diag, "无 diagnostics")
        // 清除标记应阻止旧 revision 写入复活历史。
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 5, deltaPlays: 1, track: track, revision: 50, at: Date(timeIntervalSince1970: 200)))
        let history = await store.fetchHistory(workID: 1)
        XCTAssertNil(history, "迟到 history 写应被 tombstone 挡")
        let lateCheckpointWrite = await store.applyCheckpointWrite(snapshot: checkpoint)
        XCTAssertEqual(lateCheckpointWrite, .noop, "迟到断点写入同样受清理墓碑保护")
    }

    /// 全局清理会删除历史、会话与检查点。
    func testClearAllDataDeletesEverything() async throws {
        let store = try await makeStore()
        let track1 = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "A")
        let track2 = PlaybackTrackRef(workID: 2, trackHash: "2/f1", trackTitle: "B")
        await store.apply(.historyDelta(workID: 1, deltaSeconds: 10, deltaPlays: 1, track: track1, revision: 1, at: Date(timeIntervalSince1970: 100)))
        await store.apply(.historyDelta(workID: 2, deltaSeconds: 20, deltaPlays: 1, track: track2, revision: 1, at: Date(timeIntervalSince1970: 100)))
        await store.apply(.sessionStart(workID: 1, track: track1, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), statisticalDay: "2024-01-15", initialTrackCount: 1, revision: 1))
        for track in [track1, track2] {
            let checkpoint = PlaybackCheckpointSnapshot(workID: track.workID, trackHash: try XCTUnwrap(track.trackHash),
                                                        trackTitle: track.trackTitle, position: 10, duration: 300,
                                                        queueIndex: 0, revision: 1, capturedAt: Date(timeIntervalSince1970: 100))
            let checkpointWrite = await store.applyCheckpointWrite(snapshot: checkpoint)
            XCTAssertEqual(checkpointWrite, .applied, "清理前须有每个作品的实际断点")
        }
        let (h, s, cp, diag) = await store.clearAllData(revision: 200)
        XCTAssertEqual(h, .applied)
        XCTAssertEqual(s, .applied)
        XCTAssertEqual(cp, .applied)
        XCTAssertNil(diag)
        let count = try await store.countHistories().get()
        XCTAssertEqual(count, 0, "全部 history 应清空")
    }
}
