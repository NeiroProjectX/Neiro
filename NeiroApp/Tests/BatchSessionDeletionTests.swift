import XCTest
import SwiftData
@testable import Neiro

final class BatchSessionDeletionTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_705_276_800)

    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: PlaybackCheckpoint.self, WorkPlaybackHistory.self,
                 ListeningSession.self, PrivacyTombstone.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func seed(_ container: ModelContainer, sessionID: String,
                      workID: Int = 1, seconds: Double = 10, offset: Double = 0) throws {
        let context = ModelContext(container)
        let startedAt = date.addingTimeInterval(offset)
        context.insert(ListeningSession(
            sessionID: sessionID, workID: workID, trackHash: "\(workID)/\(sessionID)",
            trackTitle: "同名音轨", startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(seconds), listenSeconds: seconds,
            isClosed: true, revision: 1, createdAt: startedAt, updatedAt: startedAt,
            workTitle: "作品 \(workID)", lastActiveAt: startedAt.addingTimeInterval(seconds),
            statisticalDay: "2024-01-15"))
        context.insert(PlaybackCheckpoint(
            key: "\(workID)|\(workID)/\(sessionID)", workID: workID,
            trackHash: "\(workID)/\(sessionID)", trackTitle: "同名音轨",
            position: seconds, duration: 120, queueIndex: 0, updatedAt: startedAt))
        try context.save()
    }

    private func tombstoneIDs(_ container: ModelContainer) throws -> Set<String> {
        Set(try ModelContext(container).fetch(FetchDescriptor<PrivacyTombstone>())
            .compactMap(\.sessionID))
    }

    func testBatchDeletesExactIDsAndDeduplicatesWithoutTouchingSameTitleTrack() async throws {
        let container = try makeContainer()
        try seed(container, sessionID: "a", seconds: 10)
        try seed(container, sessionID: "b", seconds: 20, offset: 60)
        try seed(container, sessionID: "c", seconds: 30, offset: 120)
        let store = PlaybackPersistenceStore(container: container)

        let outcome = await store.deleteListeningSessions(sessionIDs: ["b", "a", "b"], revision: 100)

        XCTAssertEqual(outcome.status, .applied)
        XCTAssertEqual(outcome.workIDs, [1])
        let remaining = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(remaining.map(\.sessionID), ["c"])
        let history = await store.fetchHistory(workID: 1)
        XCTAssertEqual(history?.playCount, 1)
        XCTAssertEqual(history?.totalListenSeconds, 30)
        XCTAssertEqual(history?.lastTrackHash, "1/c")
        XCTAssertEqual(try tombstoneIDs(container), Set(["a", "b"]))
        let checkpoints = try ModelContext(container).fetch(FetchDescriptor<PlaybackCheckpoint>())
        XCTAssertEqual(checkpoints.count, 3, "删除收听记录保留全部播放断点")
    }

    func testBatchAcrossWorksRecomputesEachHistory() async throws {
        let container = try makeContainer()
        try seed(container, sessionID: "a", workID: 1, seconds: 10)
        try seed(container, sessionID: "b", workID: 2, seconds: 20)
        try seed(container, sessionID: "c", workID: 2, seconds: 30, offset: 60)
        let store = PlaybackPersistenceStore(container: container)
        // 建立真实历史，再在下一次删除中验证最后一条会话删除后的历史清除。
        try seed(container, sessionID: "setup", workID: 1)
        _ = await store.deleteListeningSession(sessionID: "setup", revision: 50)

        let outcome = await store.deleteListeningSessions(sessionIDs: ["a", "b"], revision: 100)

        XCTAssertEqual(outcome.status, .applied)
        XCTAssertEqual(outcome.workIDs, [1, 2])
        let firstHistory = await store.fetchHistory(workID: 1)
        let secondHistory = await store.fetchHistory(workID: 2)
        XCTAssertNil(firstHistory)
        XCTAssertEqual(secondHistory?.totalListenSeconds, 30)
        XCTAssertEqual(secondHistory?.playCount, 1)
    }

    func testMissingTargetRejectsEntireBatchAndDoesNotAdvanceTombstones() async throws {
        let container = try makeContainer()
        try seed(container, sessionID: "a")
        try seed(container, sessionID: "b")
        let store = PlaybackPersistenceStore(container: container)

        let failed = await store.deleteListeningSessions(sessionIDs: ["a", "b", "missing"], revision: 100)

        XCTAssertEqual(failed.status, .failed)
        XCTAssertNotNil(failed.diagnostics)
        let remaining = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(Set(remaining.map(\.sessionID)), Set(["a", "b"]))
        XCTAssertTrue(try tombstoneIDs(container).isEmpty)
        let retry = await store.deleteListeningSessions(sessionIDs: ["a", "b"], revision: 100)
        XCTAssertEqual(retry.status, .applied, "失败不得推进版本门禁，原版本可完整重试")
    }

    func testInvalidIDRejectsEntireBatchAndEmptyOrMissingBatchIsNoop() async throws {
        let container = try makeContainer()
        try seed(container, sessionID: "a")
        let store = PlaybackPersistenceStore(container: container)

        let invalid = await store.deleteListeningSessions(sessionIDs: ["a", " \n"], revision: 100)
        let empty = await store.deleteListeningSessions(sessionIDs: [], revision: 100)
        let missing = await store.deleteListeningSessions(sessionIDs: ["missing-a", "missing-b"], revision: 100)

        XCTAssertEqual(invalid.status, .failed)
        XCTAssertEqual(empty.status, .noop)
        XCTAssertEqual(missing.status, .noop)
        let remaining = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(remaining.map(\.sessionID), ["a"])
        XCTAssertTrue(try tombstoneIDs(container).isEmpty)
    }

    func testBatchDeletionTombstonesSurviveRestartForEveryTarget() async throws {
        let container = try makeContainer()
        try seed(container, sessionID: "a")
        try seed(container, sessionID: "b")
        let store = PlaybackPersistenceStore(container: container)
        let result = await store.deleteListeningSessions(sessionIDs: ["a", "b"], revision: 100)
        XCTAssertEqual(result.status, .applied)
        let restarted = PlaybackPersistenceStore(container: container)

        for sessionID in ["a", "b"] {
            let track = PlaybackTrackRef(workID: 1, trackHash: "1/\(sessionID)", trackTitle: "同名音轨")
            await restarted.apply(.sessionStart(
                workID: 1, track: track, sessionID: sessionID, startedAt: date,
                statisticalDay: "2024-01-15", initialTrackCount: 1, revision: 99))
            await restarted.apply(.sessionTick(sessionID: sessionID, deltaSeconds: 5, revision: 99, at: date))
            await restarted.apply(.sessionClose(sessionID: sessionID, endedAt: date, revision: 99))
        }

        let remaining = await restarted.fetchRecentSessions(limit: 10)
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertEqual(try tombstoneIDs(container), Set(["a", "b"]))
        let retry = await restarted.deleteListeningSessions(sessionIDs: ["a", "b"], revision: 101)
        XCTAssertEqual(retry.status, .noop)
    }

    func testLegacyTickAndCloseRespectPersistedSessionGateForStaleRow() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        // 模拟旧版遗留行与已提交墓碑并存，分别验证 tick 与 close，避免仅靠 start 门禁遮住缺陷。
        context.insert(ListeningSession(
            sessionID: "stale", workID: 1, trackHash: "1/stale", trackTitle: "同名音轨",
            startedAt: date, listenSeconds: 10, revision: 1,
            createdAt: date, updatedAt: date, statisticalDay: "2024-01-15"))
        context.insert(PrivacyTombstone(
            scope: "session-id", workID: nil, revision: 100, createdAt: date, sessionID: "stale"))
        try context.save()
        let store = PlaybackPersistenceStore(container: container)

        await store.apply(.sessionTick(
            sessionID: "stale", deltaSeconds: 5, revision: 99, at: date.addingTimeInterval(5)))
        await store.apply(.sessionClose(
            sessionID: "stale", endedAt: date.addingTimeInterval(10), revision: 100))

        let records = await store.fetchRecentSessions(limit: 10)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.listenSeconds, 10)
        XCTAssertEqual(record.revision, 1)
        XCTAssertFalse(record.isClosed)
        XCTAssertNil(record.endedAt)
        XCTAssertEqual(record.lastActiveAt, date)
    }

    func testActiveSessionBlocksWholeBatchWithoutNotification() async throws {
        let container = try makeContainer()
        try seed(container, sessionID: "closed")
        let store = PlaybackPersistenceStore(container: container)
        let coordinator = PlaybackPersistenceCoordinator(store: store)
        let snapshot = PlaybackPlayerSnapshot(
            generation: 1, workID: 1, trackID: "1/active", trackHash: "1/active",
            trackTitle: "同名音轨", workTitle: "作品", circleName: "", sourceID: "",
            artworkURL: "", isActuallyPlaying: true, position: 0, duration: 120,
            monotonicUptimeMs: 0, wallDate: date, speed: 1)
        _ = await coordinator.apply(.started(snapshot))
        let currentSessionID = await coordinator.currentSessionID
        let activeID = try XCTUnwrap(currentSessionID)
        let notification = expectation(forNotification: .listeningSessionDeleted, object: nil)
        notification.isInverted = true

        let outcome = await coordinator.deleteListeningSessions(sessionIDs: ["closed", activeID])

        XCTAssertEqual(outcome.status, .blocked)
        let remaining = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(Set(remaining.map(\.sessionID)), Set(["closed", activeID]))
        XCTAssertTrue(try tombstoneIDs(container).isEmpty)
        await fulfillment(of: [notification], timeout: 0.05)
    }

    func testBatchPostsOneNotificationWithAllDeletedIDs() async throws {
        let container = try makeContainer()
        try seed(container, sessionID: "a")
        try seed(container, sessionID: "b", workID: 2)
        let store = PlaybackPersistenceStore(container: container)
        let coordinator = PlaybackPersistenceCoordinator(store: store)
        let notification = expectation(forNotification: .listeningSessionDeleted, object: nil) { note in
            XCTAssertEqual(note.userInfo?["sessionIDs"] as? [String], ["a", "b"])
            XCTAssertEqual(note.userInfo?["workIDs"] as? [Int], [1, 2])
            XCTAssertNil(note.userInfo?["sessionID"], "批量通知不伪装成单条删除")
            XCTAssertNotNil(note.userInfo?["revision"] as? Int)
            return true
        }
        notification.assertForOverFulfill = true

        let outcome = await coordinator.deleteListeningSessions(sessionIDs: ["b", "a", "b"])

        XCTAssertEqual(outcome.status, .applied)
        await fulfillment(of: [notification], timeout: 1)
    }

    @MainActor
    func testBatchBarrierWaitsForOldEventsAndFinishesBeforeNewEvents() async throws {
        let container = try makeContainer()
        try seed(container, sessionID: "a")
        try seed(container, sessionID: "b")
        let store = PlaybackPersistenceStore(container: container)
        let coordinator = PlaybackPersistenceCoordinator(store: store)
        let gate = BatchDeletionGate()
        let previous = Task<Void, Never> { await gate.wait() }
        let pair = AudioPlayerService.makeDeleteSessionsBarrier(
            coordinator: coordinator, pendingTask: previous, sessionIDs: ["a", "b"])
        let next = Task {
            await pair.tail.value
            return await store.fetchRecentSessions(limit: 10)
        }
        await Task.yield()
        let before = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(before.count, 2, "旧事件未结束时禁止删除")

        await gate.release()
        let outcome = await pair.operation.value
        let after = await next.value
        let cachedOutcome = await pair.operation.value

        XCTAssertEqual(outcome.status, .applied)
        XCTAssertTrue(after.isEmpty, "新事件只会观察到完整删除后的状态")
        XCTAssertEqual(cachedOutcome, outcome, "同一屏障多次等待不会重新执行删除")
    }

    func testUnavailableStoreFailsBatchExplicitly() async {
        let coordinator = PlaybackPersistenceCoordinator(store: PlaybackPersistenceStore(container: nil))
        let outcome = await coordinator.deleteListeningSessions(sessionIDs: ["a", "b"])
        XCTAssertEqual(outcome.status, .failed)
        XCTAssertNotNil(outcome.diagnostics)
    }
}

private actor BatchDeletionGate {
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
