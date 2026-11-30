import XCTest
import SwiftData
@testable import Neiro
/// 验证会话删除、迟到写入隔离、历史重算与元数据回填。
/// 删除范围限于指定会话，保留断点；持久化墓碑阻止已删会话复活。
final class SessionDeletionTests: XCTestCase {

    // MARK: - 辅助

    private func makeContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(
            for: PlaybackCheckpoint.self, WorkPlaybackHistory.self,
                  ListeningSession.self, PrivacyTombstone.self,
            configurations: config)
    }

    private func makeStore(container: ModelContainer) -> PlaybackPersistenceStore {
        PlaybackPersistenceStore(container: container)
    }

    private func makeCoordinator(container: ModelContainer) -> (PlaybackPersistenceCoordinator, PlaybackPersistenceStore, PlaybackCheckpointStore) {
        let store = makeStore(container: container)
        let cpStore = PlaybackCheckpointStore(container: container, writer: store)
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let policy = StatisticsDayPolicy(calendar: utcCal)
        let coordinator = PlaybackPersistenceCoordinator(
            store: store, checkpointStore: cpStore, statisticsDayPolicy: policy)
        return (coordinator, store, cpStore)
    }

    private let baseDate = Date(timeIntervalSince1970: 1705276800) // 2024-01-15 00:00:00 UTC

    private func snap(generation: Int,
                      workID: Int = 1,
                      trackHash: String = "1/f1",
                      trackTitle: String = "T",
                      workTitle: String = "W",
                      circleName: String = "C",
                      sourceID: String = "RJ001",
                      artworkURL: String = "https://cover/1",
                      isActuallyPlaying: Bool = true,
                      position: Double = 0,
                      duration: Double = 300,
                      uptime: Int64 = 0,
                      wallDate: Date = Date(timeIntervalSince1970: 1705276800),
                      speed: Float = 1) -> PlaybackPlayerSnapshot {
        PlaybackPlayerSnapshot(generation: generation, workID: workID,
                               trackID: trackHash, trackHash: trackHash,
                               trackTitle: trackTitle, workTitle: workTitle,
                               circleName: circleName, sourceID: sourceID,
                               artworkURL: artworkURL,
                               isActuallyPlaying: isActuallyPlaying,
                               position: position, duration: duration,
                               monotonicUptimeMs: uptime, wallDate: wallDate,
                               speed: speed)
    }

    private func checkpointCount(container: ModelContainer, workID: Int) -> Int {
        let context = ModelContext(container)
        let desc = FetchDescriptor<PlaybackCheckpoint>(predicate: #Predicate { $0.workID == workID })
        return (try? context.fetch(desc).count) ?? -1
    }

    private func sessionCount(container: ModelContainer, workID: Int) -> Int {
        let context = ModelContext(container)
        let desc = FetchDescriptor<ListeningSession>(predicate: #Predicate { $0.workID == workID })
        return (try? context.fetch(desc).count) ?? -1
    }

    // MARK: - 删除单 session + 重算 history

    /// 不同月份同 work 两 session，删除本月 session 后上月保留；history 聚合重算。
    func testDeleteOneSessionOtherMonthPreservedAndHistoryRecomputed() async throws {
        let container = try makeContainer()
        let (coordinator, store, _) = makeCoordinator(container: container)
        // session1：1 月
        let jan = baseDate
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: jan)))
        _ = await coordinator.apply(.tick(snap(generation: 1, uptime: 5000, wallDate: jan.addingTimeInterval(5))))
        _ = await coordinator.apply(.stopped(snap(generation: 1, uptime: 10000, wallDate: jan.addingTimeInterval(10))))
        // session2：2 月
        let feb = baseDate.addingTimeInterval(31 * 86400)
        _ = await coordinator.apply(.started(snap(generation: 2, uptime: 20000, wallDate: feb)))
        _ = await coordinator.apply(.tick(snap(generation: 2, uptime: 25000, wallDate: feb.addingTimeInterval(5))))
        _ = await coordinator.apply(.stopped(snap(generation: 2, uptime: 30000, wallDate: feb.addingTimeInterval(10))))

        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 2)
        // 按 startedAt DESC：session2 在前
        let s1 = sessions.first(where: { $0.startedAt == jan })!
        let s2 = sessions.first(where: { $0.startedAt == feb })!

        let outcome = await coordinator.deleteListeningSession(sessionID: s2.sessionID)
        XCTAssertEqual(outcome.status, .applied, "删除非 active session 成功")

        let remaining = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual(remaining.first?.sessionID, s1.sessionID, "上月 session 保留")

        let h = await store.fetchHistory(workID: 1)
        XCTAssertNotNil(h)
        XCTAssertEqual(h?.playCount, 1, "playCount = 剩余 session 数")
        // session1 listenSeconds = tick delta 5s（started→tick 5s，stopped tickAndClose 结算 5s→10s）
        XCTAssertEqual(h?.totalListenSeconds ?? 0, s1.listenSeconds, accuracy: 0.5,
                       "totalListenSeconds = 剩余 session 的 listenSeconds")
        XCTAssertEqual(h?.lastTrackHash, s1.trackHash, "lastTrackHash 取自剩余最近 session")
    }

    /// 无剩余 session → 删除 history，但仍不删 checkpoint。
    func testDeleteLastSessionRemovesHistoryKeepsCheckpoint() async throws {
        let container = try makeContainer()
        let (coordinator, store, _) = makeCoordinator(container: container)
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.stopped(snap(generation: 1, uptime: 5000, wallDate: baseDate.addingTimeInterval(5))))

        let sessions = await store.fetchRecentSessions(limit: 10)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(checkpointCount(container: container, workID: 1), 1, "started 后 checkpoint 存在")

        let outcome = await coordinator.deleteListeningSession(sessionID: sessions[0].sessionID)
        XCTAssertEqual(outcome.status, .applied)

        XCTAssertEqual(sessionCount(container: container, workID: 1), 0)
        let h = await store.fetchHistory(workID: 1)
        XCTAssertNil(h, "无剩余 session → history 删除")
        XCTAssertEqual(checkpointCount(container: container, workID: 1), 1, "checkpoint 不删")
    }

    /// active session 拒绝：仅 currentSessionID 匹配才 blocked。
    func testActiveSessionBlockedWhenCurrentSessionIDMatches() async throws {
        let container = try makeContainer()
        let (coordinator, store, _) = makeCoordinator(container: container)
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let active = await store.fetchRecentSessions(limit: 10).first!
        // currentSessionID 匹配 → blocked
        let blocked = await coordinator.deleteListeningSession(sessionID: active.sessionID)
        XCTAssertEqual(blocked.status, .blocked, "active session（currentSessionID 匹配）拒绝删除")
        XCTAssertEqual(sessionCount(container: container, workID: 1), 1, "blocked 不删")
        XCTAssertEqual(active.isClosed, false, "active session 确实 isClosed=false")
    }

    /// 重启后遗留的未关闭会话可以删除，仅当前正在收听的会话受保护。
    func testLegacyOpenSessionNotBlockedDeleted() async throws {
        let container = try makeContainer()
        let (_, store, _) = makeCoordinator(container: container)
        // 经 Store 直建一个 isClosed=false 的 session（Coordinator 从未接收 started，currentSessionID=nil）
        let sid = "legacy-open-sid"
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "T")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: sid,
                                        startedAt: baseDate, statisticalDay: "2024-01-15",
                                        initialTrackCount: 1, revision: 1))
        let rec = await store.fetchRecentSessions(limit: 10).first!
        XCTAssertEqual(rec.isClosed, false, "遗留 session isClosed=false")

        // 新 Coordinator（同 container，currentSessionID=nil）删除 → 不 blocked
        let (coord2, _, _) = makeCoordinator(container: container)
        let outcome = await coord2.deleteListeningSession(sessionID: sid)
        XCTAssertEqual(outcome.status, .applied, "遗留 isClosed=false session 非 active，允许删除")
        XCTAssertEqual(sessionCount(container: container, workID: 1), 0)
    }

    // MARK: - sessionID tombstone 防复活

    /// 重启后迟到 tick 不能复活已删 session（sessionID 持久 tombstone）。
    func testLateTickAfterRestartDoesNotResurrect() async throws {
        let container = try makeContainer()
        let (coordinator, store, _) = makeCoordinator(container: container)
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.stopped(snap(generation: 1, uptime: 5000, wallDate: baseDate.addingTimeInterval(5))))
        let sid = await store.fetchRecentSessions(limit: 10).first!.sessionID

        let outcome = await coordinator.deleteListeningSession(sessionID: sid)
        XCTAssertEqual(outcome.status, .applied)
        XCTAssertEqual(sessionCount(container: container, workID: 1), 0)

        // 模拟重启：新 Store（同 container，加载持久 tombstone）
        let store2 = makeStore(container: container)
        // 迟到 tick（低 revision）→ tombstone 挡，session 不复活
        await store2.apply(.sessionTick(sessionID: sid, deltaSeconds: 5, revision: 1,
                                        at: baseDate.addingTimeInterval(6)))
        XCTAssertEqual(sessionCount(container: container, workID: 1), 0, "迟到 tick 不复活已删 session")

        // 迟到 sessionStart（同 sessionID 低 revision）→ tombstone 挡
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "T")
        await store2.apply(.sessionStart(workID: 1, track: track, sessionID: sid,
                                         startedAt: baseDate, statisticalDay: "2024-01-15",
                                         initialTrackCount: 1, revision: 1))
        XCTAssertEqual(sessionCount(container: container, workID: 1), 0, "迟到 start 不复活已删 session")
    }

    /// 删除后用更高 revision 的 tick 对新 sessionID 不受影响（tombstone 仅挡被删 sessionID）。
    func testTombstoneOnlyBlocksDeletedSessionID() async throws {
        let container = try makeContainer()
        let (coordinator, store, _) = makeCoordinator(container: container)
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.stopped(snap(generation: 1, uptime: 5000, wallDate: baseDate.addingTimeInterval(5))))
        let s1 = await store.fetchRecentSessions(limit: 10).first!
        _ = await coordinator.deleteListeningSession(sessionID: s1.sessionID)

        // 新 session（不同 sessionID，高 revision）正常创建
        let newSID = UUID().uuidString
        let track = PlaybackTrackRef(workID: 1, trackHash: "1/f2", trackTitle: "T2")
        await store.apply(.sessionStart(workID: 1, track: track, sessionID: newSID,
                                        startedAt: baseDate.addingTimeInterval(100),
                                        statisticalDay: "2024-01-15",
                                        initialTrackCount: 1, revision: 10000))
        XCTAssertEqual(sessionCount(container: container, workID: 1), 1, "新 sessionID 不被 tombstone 挡")
    }

    // MARK: - 播放快照元数据注入

    /// 播放音轨携带作品标题、社团、封面与来源元数据。
    func testAudioTrackFromNodeInjectsWorkMetadata() throws {
        let json = #"{"type":"audio","title":"track01.mp3","hash":"1/f1"}"#.data(using: .utf8)!
        let node = try JSONDecoder().decode(TrackNode.self, from: json)
        let baseURL = URL(string: "https://example.com")!
        let cover = "https://example.com/api/cover/1?type=main"
        let track = AudioTrack(from: node, workId: 1, baseURL: baseURL,
                               artworkUrl: cover, lyricUrl: nil,
                               sourceId: "RJ001",
                               workTitle: "作品1", circleName: "社团A")
        XCTAssertNotNil(track, "AudioTrack(from:) 构造成功")
        XCTAssertEqual(track?.album, "作品1", "workTitle 注入 album")
        XCTAssertEqual(track?.artist, "社团A", "circleName 注入 artist")
        XCTAssertEqual(track?.artworkUrl, cover, "artworkUrl 注入")
        XCTAssertEqual(track?.sourceId, "RJ001", "sourceId 注入")
        // makePersistenceSnapshot 用 album/artist 映射 workTitle/circleName，故非空
        XCTAssertEqual(track?.album ?? "", "作品1")
        XCTAssertEqual(track?.artist ?? "", "社团A")
    }

    // MARK: - 元数据回填

    /// 旧空元数据回填幂等：重复调用不重复变更，仅填空字段。
    func testBackfillMetadataIdempotentFillsEmpty() async throws {
        let container = try makeContainer()
        let (_, store, _) = makeCoordinator(container: container)
        // 创建空元数据 session（workTitle/circleName/sourceID/artworkURL 全空）
        let sid = "backfill-sid"
        let track = PlaybackTrackRef(workID: 7, trackHash: "7/f1", trackTitle: "T")  // track 自带空 workTitle
        await store.apply(.sessionStart(workID: 7, track: track, sessionID: sid,
                                        startedAt: baseDate, statisticalDay: "2024-01-15",
                                        initialTrackCount: 1, revision: 1))
        let r1 = await store.backfillWorkMetadata(workID: 7, workTitle: "作品7",
                                                   circleName: "社团C", sourceID: "RJ007",
                                                   artworkURL: "https://cover/7")
        XCTAssertEqual(r1, .applied)
        let after1 = await store.fetchRecentSessions(limit: 10).first(where: { $0.sessionID == sid })
        XCTAssertEqual(after1?.workTitle, "作品7")
        XCTAssertEqual(after1?.circleName, "社团C")
        XCTAssertEqual(after1?.sourceID, "RJ007")
        XCTAssertEqual(after1?.artworkURL, "https://cover/7")

        // 重复回填（字段已非空，无变化 → .noop，不 save）
        let r2 = await store.backfillWorkMetadata(workID: 7, workTitle: "不应覆盖",
                                                   circleName: nil, sourceID: nil, artworkURL: nil)
        XCTAssertEqual(r2, .noop, "无变化返回 .noop")
        let after2 = await store.fetchRecentSessions(limit: 10).first(where: { $0.sessionID == sid })
        XCTAssertEqual(after2?.workTitle, "作品7", "已非空字段不被覆盖")
        XCTAssertEqual(after2?.artworkURL, "https://cover/7")
    }

    // MARK: - SwiftData 迁移默认值兼容

    /// ListeningSession.artworkURL 与 PrivacyTombstone.sessionID 声明默认值，
    /// 确保旧数据库轻量迁移有默认值，旧式构造（不传新参数）仍编译可用。
    func testModelDefaultsCompileAndBackwardCompatible() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let s = ListeningSession(
            sessionID: "compat-sid", workID: 1, trackHash: "1/f1", trackTitle: "T",
            startedAt: baseDate, createdAt: baseDate, updatedAt: baseDate)
        XCTAssertEqual(s.artworkURL, "", "artworkURL 默认空串")
        context.insert(s)
        let t = PrivacyTombstone(scope: "session", workID: 1, revision: 5, createdAt: baseDate)
        XCTAssertNil(t.sessionID, "sessionID 默认 nil")
        XCTAssertTrue(t.key.hasPrefix("session:work:"), "无 sessionID 时 key 走 work 级")
        context.insert(t)
        try context.save()
    }

    // MARK: - 会话封面快照

    /// 新 started 后 SessionRecord.artworkURL 等于快照携带的 cover（从 AudioTrack.artworkUrl 写入）。
    func testStartedSessionArtworkURLEqualsSnapshotCover() async throws {
        let container = try makeContainer()
        let (coordinator, store, _) = makeCoordinator(container: container)
        let cover = "https://example.com/api/cover/1?type=main"
        _ = await coordinator.apply(.started(snap(generation: 1, artworkURL: cover,
                                               uptime: 0, wallDate: baseDate)))
        let rec = await store.fetchRecentSessions(limit: 10).first!
        XCTAssertEqual(rec.artworkURL, cover, "新 session artworkURL 从快照携带写入")
    }

    /// 快照未携带 cover（空串）时 session.artworkURL 为空，后续可由回填填充。
    func testStartedSessionArtworkURLEmptyWhenSnapshotEmpty() async throws {
        let container = try makeContainer()
        let (coordinator, store, _) = makeCoordinator(container: container)
        _ = await coordinator.apply(.started(snap(generation: 1, artworkURL: "",
                                               uptime: 0, wallDate: baseDate)))
        let rec = await store.fetchRecentSessions(limit: 10).first!
        XCTAssertEqual(rec.artworkURL, "", "空快照 → session artworkURL 空")
    }

    // MARK: - 删除进入 pendingPersistenceTask 链

    /// makeDeleteSessionBarrier 同步构造 (operation, tail)，删除须等待旧事件完成。
    /// 用 ContinueGate 控制 prev task：未释放时 delete operation 不返回；释放后返回 applied。
    func testDeleteSessionBarrierWaitsForPrevEvent() async throws {
        let container = try makeContainer()
        let (coordinator, store, _) = makeCoordinator(container: container)
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.stopped(snap(generation: 1, uptime: 5000, wallDate: baseDate.addingTimeInterval(5))))
        let sid = await store.fetchRecentSessions(limit: 10).first!.sessionID

        let gate = ContinueGate()
        let prevTask = Task<Void, Never> { await gate.wait() }
        let pair = await AudioPlayerService.makeDeleteSessionBarrier(
            coordinator: coordinator, pendingTask: prevTask, sessionID: sid)
        // 用 actor 标记完成状态；structured task group 会等待尚未释放的 gate，导致死锁。
        let observer = BarrierOutcomeObserver()
        let observerTask = Task<Void, Never> {
            let o = await pair.operation.value
            await observer.record(o)
        }
        // prev 未释放，delete operation 不应在 50ms 内完成
        try? await Task.sleep(nanoseconds: 50_000_000)
        let earlyDone = await observer.isCompleted()
        XCTAssertFalse(earlyDone, "prev 未完成时 delete operation 不返回")
        await gate.release()
        _ = await observerTask.value
        let outcome = await observer.outcome()
        XCTAssertEqual(outcome?.status, .applied, "prev 释放后 delete 完成")
        XCTAssertEqual(sessionCount(container: container, workID: 1), 0)
    }

    /// 删除最新会话后，从仍有会话的音轨中选取最新 checkpoint。
    /// 场景：A 旧 checkpoint + B 新 checkpoint，删 B 剩 A → 选 A 位置（非错误清 0）。
    func testRecomputeHistoryCheckpointSelectsLatestMatchingRemaining() async throws {
        let container = try makeContainer()
        let (_, store, _) = makeCoordinator(container: container)
        let context = ModelContext(container)
        let s1 = ListeningSession(sessionID: "s1", workID: 1, trackHash: "1/f1",
                                  trackTitle: "T1", startedAt: baseDate,
                                  listenSeconds: 10,
                                  createdAt: baseDate, updatedAt: baseDate,
                                  lastActiveAt: baseDate)
        let feb = baseDate.addingTimeInterval(31 * 86400)
        let s2 = ListeningSession(sessionID: "s2", workID: 1, trackHash: "1/f2",
                                  trackTitle: "T2", startedAt: feb,
                                  listenSeconds: 5,
                                  createdAt: feb, updatedAt: feb,
                                  lastActiveAt: feb)
        context.insert(s1); context.insert(s2)
        // A 旧 checkpoint（updatedAt=baseDate），B 新 checkpoint（updatedAt=feb 更新）
        let cpA = PlaybackCheckpoint(key: "1|1/f1", workID: 1, trackHash: "1/f1",
                                     trackTitle: "T1", position: 30, duration: 180,
                                     queueIndex: 0, updatedAt: baseDate)
        let cpB = PlaybackCheckpoint(key: "1|1/f2", workID: 1, trackHash: "1/f2",
                                     trackTitle: "T2", position: 90, duration: 200,
                                     queueIndex: 0, updatedAt: feb)
        context.insert(cpA); context.insert(cpB)
        try context.save()
        // 删 session2（B）→ remaining={s1 trackA}
        let outcome = await store.deleteListeningSession(sessionID: "s2", revision: 100)
        XCTAssertEqual(outcome.status, .applied)
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h?.lastTrackHash, "1/f1", "选 A checkpoint（匹配 remaining）")
        XCTAssertEqual(h?.lastPosition ?? -1, 30, accuracy: 0.5, "选 A 位置（非 B 被删清 0）")
        XCTAssertEqual(h?.lastDuration ?? -1, 180, accuracy: 0.5, "选 A duration")
        XCTAssertEqual(h?.playCount, 1)
    }

    // MARK: - history 重算进度一致性

    /// 删除最新 session B，checkpoint=B（对应被删段，不在 remaining hashes），
    /// history 不得继续采用 checkpoint 位置——切到 mostRecent remaining trackHash/title，
    /// lastPosition/lastDuration 清 0。checkpoint 本身不删但不用于 continue。
    func testRecomputeHistoryCheckpointForDeletedTrackClearsPosition() async throws {
        let container = try makeContainer()
        let (coordinator, store, checkpoints) = makeCoordinator(container: container)
        // session1：track A，1 月
        _ = await coordinator.apply(.started(snap(generation: 1, trackHash: "1/f1",
                                               uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.stopped(snap(generation: 1, trackHash: "1/f1",
                                               uptime: 5000,
                                               wallDate: baseDate.addingTimeInterval(5))))
        // session2：track B，2 月（最新）；stopped 快照携带确定 position/duration
        let feb = baseDate.addingTimeInterval(31 * 86400)
        _ = await coordinator.apply(.started(snap(generation: 2, trackHash: "1/f2",
                                               position: 120, duration: 200,
                                               uptime: 10000, wallDate: feb)))
        _ = await coordinator.apply(.stopped(snap(generation: 2, trackHash: "1/f2",
                                               position: 90, duration: 200,
                                               uptime: 15000,
                                               wallDate: feb.addingTimeInterval(5))))
        // coordinator 也会保存 A 的断点；本用例专门覆盖仅剩被删音轨 B 断点的分支。
        let cleared = await checkpoints.clearCheckpoint(workID: 1, trackHash: "1/f1", revision: 10_000)
        XCTAssertTrue(cleared)
        let checkpointHashes = try ModelContext(container).fetch(FetchDescriptor<PlaybackCheckpoint>()).map(\.trackHash)
        XCTAssertEqual(checkpointHashes, ["1/f2"], "前置条件：没有可供 remaining 音轨 A 回退的断点")
        let sessions = await store.fetchRecentSessions(limit: 10)
        let s2 = sessions.first(where: { $0.trackHash == "1/f2" })!
        // 最新 checkpoint = session2 stopped 快照：track B / position 90 / duration 200
        // 删除最新 session2 → remaining = {session1 track A}
        let outcome = await coordinator.deleteListeningSession(sessionID: s2.sessionID)
        XCTAssertEqual(outcome.status, .applied)
        let h = await store.fetchHistory(workID: 1)
        XCTAssertNotNil(h)
        // checkpoint.trackHash=B 不在 remaining hashes {A} → 不采用，切到 mostRecent remaining
        XCTAssertEqual(h?.lastTrackHash, "1/f1", "checkpoint 对应被删段 → history 切到 remaining trackHash")
        XCTAssertEqual(h?.lastPosition ?? -1, 0, "checkpoint 不可用 → lastPosition 清 0")
        XCTAssertEqual(h?.lastDuration ?? -1, 0, "checkpoint 不可用 → lastDuration 清 0")
        XCTAssertEqual(h?.playCount, 1)
    }

    /// checkpoint.trackHash 匹配任一 remaining session → 可保留 checkpoint 位置。
    /// 删除 session2 B，但 checkpoint=A（在 remaining）→ history 用 checkpoint A 位置。
    func testRecomputeHistoryCheckpointMatchingRemainingKeepsPosition() async throws {
        let container = try makeContainer()
        let (_, store, _) = makeCoordinator(container: container)
        let context = ModelContext(container)
        // 直接建两个 session（不经 coordinator，不写 checkpoint）
        let s1 = ListeningSession(sessionID: "s1", workID: 1, trackHash: "1/f1",
                                  trackTitle: "T1", startedAt: baseDate,
                                  listenSeconds: 10,
                                  createdAt: baseDate, updatedAt: baseDate,
                                  lastActiveAt: baseDate)
        let feb = baseDate.addingTimeInterval(31 * 86400)
        let s2 = ListeningSession(sessionID: "s2", workID: 1, trackHash: "1/f2",
                                  trackTitle: "T2", startedAt: feb,
                                  listenSeconds: 5,
                                  createdAt: feb, updatedAt: feb,
                                  lastActiveAt: feb)
        context.insert(s1); context.insert(s2)
        // checkpoint 指向 track A（在 remaining），position=30 duration=180
        let cp = PlaybackCheckpoint(key: "1|1/f1", workID: 1, trackHash: "1/f1",
                                    trackTitle: "T1", position: 30, duration: 180,
                                    queueIndex: 0, updatedAt: baseDate)
        context.insert(cp)
        try context.save()
        // 删除 session2（最新，track B）——checkpoint=A 在 remaining → 可保留
        let outcome = await store.deleteListeningSession(sessionID: "s2", revision: 100)
        XCTAssertEqual(outcome.status, .applied)
        let h = await store.fetchHistory(workID: 1)
        XCTAssertNotNil(h)
        XCTAssertEqual(h?.lastTrackHash, "1/f1", "checkpoint 匹配 remaining → 保留 checkpoint trackHash")
        XCTAssertEqual(h?.lastPosition ?? -1, 30, accuracy: 0.5, "checkpoint 可用 → lastPosition 取自 checkpoint")
        XCTAssertEqual(h?.lastDuration ?? -1, 180, accuracy: 0.5, "checkpoint 可用 → lastDuration 取自 checkpoint")
        XCTAssertEqual(h?.playCount, 1)
    }

    /// 删除最新 session 且无 checkpoint、剩余 session 与原 history lastTrackHash 不一致：
    /// lastPosition/lastDuration 清 0，防继续收听指向被删段。
    func testRecomputeHistoryClearsPositionOnHashMismatchNoCheckpoint() async throws {
        let container = try makeContainer()
        let (_, store, _) = makeCoordinator(container: container)
        let context = ModelContext(container)
        // 直接建两个 session（不经 coordinator，不写 checkpoint）
        let s1 = ListeningSession(sessionID: "s1", workID: 1, trackHash: "1/f1",
                                  trackTitle: "T1", startedAt: baseDate,
                                  listenSeconds: 10,
                                  createdAt: baseDate, updatedAt: baseDate,
                                  lastActiveAt: baseDate)
        let feb = baseDate.addingTimeInterval(31 * 86400)
        let s2 = ListeningSession(sessionID: "s2", workID: 1, trackHash: "1/f2",
                                  trackTitle: "T2", startedAt: feb,
                                  listenSeconds: 5,
                                  createdAt: feb, updatedAt: feb,
                                  lastActiveAt: feb)
        context.insert(s1); context.insert(s2)
        // history 指向 track B（被删的最新段），position=120 duration=200
        let h = WorkPlaybackHistory(workID: 1, totalListenSeconds: 15, playCount: 2,
                                    lastTrackHash: "1/f2", lastTrackTitle: "T2",
                                    lastPosition: 120, lastDuration: 200,
                                    lastPlayedAt: feb, createdAt: baseDate, updatedAt: baseDate)
        context.insert(h)
        try context.save()
        // 删除 session2（最新，track B）——无 checkpoint，剩余 session1 track A 与原 history track B 不一致
        let outcome = await store.deleteListeningSession(sessionID: "s2", revision: 100)
        XCTAssertEqual(outcome.status, .applied)
        let h2 = await store.fetchHistory(workID: 1)
        XCTAssertNotNil(h2)
        XCTAssertEqual(h2?.lastTrackHash, "1/f1", "lastTrackHash 取剩余最近 session")
        XCTAssertEqual(h2?.lastPosition ?? -1, 0, "hash 不一致无 checkpoint → lastPosition 清 0")
        XCTAssertEqual(h2?.lastDuration ?? -1, 0, "hash 不一致无 checkpoint → lastDuration 清 0")
        XCTAssertEqual(h2?.playCount, 1)
    }

    // MARK: - session tombstone parser 严格性

    /// 仅会话作用域且标识非空的墓碑进入会话删除索引。
    func testTombstoneParserOnlyAcceptsSessionIDScopeWithNonEmptyID() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        // 异常行 1：scope="session" 但 sessionID 非空（不应进 sessionID map，应进 session work 级 fallback）
        let bad1 = PrivacyTombstone(scope: "session", workID: 1, revision: 50,
                                    createdAt: baseDate, sessionID: "leak-sid")
        // 异常行 2：scope="session-id" 但 sessionID 为 nil（key 走 global fallback，不应进 sessionID map）
        let bad2 = PrivacyTombstone(scope: "session-id", workID: nil, revision: 60, createdAt: baseDate)
        let good = PrivacyTombstone(scope: "session-id", workID: nil, revision: 70,
                                    createdAt: baseDate, sessionID: "good-sid")
        context.insert(bad1); context.insert(bad2); context.insert(good)
        try context.save()
        let store2 = makeStore(container: container)
        // 有效会话墓碑阻止迟到 start，不依赖 tick 找不到记录而提前返回。
        let unaffectedTrack = PlaybackTrackRef(workID: 2, trackHash: "2/f1", trackTitle: "T")
        await store2.apply(.sessionStart(workID: 2, track: unaffectedTrack, sessionID: "good-sid",
                                         startedAt: baseDate, statisticalDay: "2024-01-15",
                                         initialTrackCount: 1, revision: 1))
        let blockedSession = await store2.fetchSession(sessionID: "good-sid")
        XCTAssertNil(blockedSession, "有效 session-id 墓碑必须阻止迟到 start")

        // bad1 仍是合法作品级门禁；使用其他 sessionID 独立验证该作用域。
        let blockedTrack = PlaybackTrackRef(workID: 1, trackHash: "1/f1", trackTitle: "T")
        await store2.apply(.sessionStart(workID: 1, track: blockedTrack, sessionID: "work-blocked",
                                         startedAt: baseDate, statisticalDay: "2024-01-15",
                                         initialTrackCount: 1, revision: 1))
        XCTAssertEqual(sessionCount(container: container, workID: 1), 0, "作品级墓碑仍须阻止旧版本写入")

        // leak-sid 不应污染会话门禁；在未被作品级门禁覆盖的作品上必须可创建。
        await store2.apply(.sessionStart(workID: 2, track: unaffectedTrack, sessionID: "leak-sid",
                                         startedAt: baseDate, statisticalDay: "2024-01-15",
                                         initialTrackCount: 1, revision: 1))
        XCTAssertEqual(sessionCount(container: container, workID: 2), 1, "leak-sid 不被异常行污染挡")
    }

    // MARK: - Session 删除成功通知

    /// applied 后 post listeningSessionDeleted（payload 含 sessionID/workID/revision）；
    /// blocked/noop/failed 不 post。
    func testSessionDeletedNotificationPostedOnApplied() async throws {
        let container = try makeContainer()
        let (coordinator, store, _) = makeCoordinator(container: container)
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.stopped(snap(generation: 1, uptime: 5000, wallDate: baseDate.addingTimeInterval(5))))
        let sid = await store.fetchRecentSessions(limit: 10).first!.sessionID

        var received: [AnyHashable: Any]? = nil
        let token = NotificationCenter.default.addObserver(forName: .listeningSessionDeleted, object: nil, queue: .main) { note in
            received = note.userInfo
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let outcome = await coordinator.deleteListeningSession(sessionID: sid)
        XCTAssertEqual(outcome.status, .applied)
        // 等 MainActor post 完成
        await Task.yield()
        XCTAssertNotNil(received, "applied 后 post 通知")
        XCTAssertEqual(received?["sessionID"] as? String, sid, "payload sessionID")
        XCTAssertEqual(received?["workID"] as? Int, 1, "payload workID")
        let rev = received?["revision"] as? Int
        XCTAssertNotNil(rev, "payload revision")
        XCTAssertGreaterThan(rev ?? 0, 0, "payload revision 为正整数")
    }

    /// blocked 不 post 通知。
    func testSessionDeletedNotificationNotPostedOnBlocked() async throws {
        let container = try makeContainer()
        let (coordinator, store, _) = makeCoordinator(container: container)
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        let active = await store.fetchRecentSessions(limit: 10).first!

        var received: [AnyHashable: Any]? = nil
        let token = NotificationCenter.default.addObserver(forName: .listeningSessionDeleted, object: nil, queue: .main) { note in
            received = note.userInfo
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let outcome = await coordinator.deleteListeningSession(sessionID: active.sessionID)
        XCTAssertEqual(outcome.status, .blocked)
        await Task.yield()
        XCTAssertNil(received, "blocked 不 post 通知")
    }

    /// noop（session 不存在）不 post 通知。
    func testSessionDeletedNotificationNotPostedOnNoop() async throws {
        let container = try makeContainer()
        let (coordinator, _, _) = makeCoordinator(container: container)

        var received: [AnyHashable: Any]? = nil
        let token = NotificationCenter.default.addObserver(forName: .listeningSessionDeleted, object: nil, queue: .main) { note in
            received = note.userInfo
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let outcome = await coordinator.deleteListeningSession(sessionID: "nonexistent-sid")
        XCTAssertEqual(outcome.status, .noop)
        await Task.yield()
        XCTAssertNil(received, "noop 不 post 通知")
    }

    // MARK: - 删除 barrier 真并发顺序

    /// 用 gate 让 prev 挂起，makeDeleteSessionBarrier 同步返回并立即安装 tail；
    /// 在 prev 未释放、delete 未完成时创建 new Task 捕获 tail，释放后断言顺序 old→delete→new。
    /// operation/tail 多次 await 只执行一次。
    func testDeleteSessionBarrierOldDeleteNewOrder() async throws {
        let container = try makeContainer()
        let (coordinator, store, _) = makeCoordinator(container: container)
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.stopped(snap(generation: 1, uptime: 5000, wallDate: baseDate.addingTimeInterval(5))))
        let sid = await store.fetchRecentSessions(limit: 10).first!.sessionID

        let gate = ContinueGate()
        let recorder = OrderRecorder()
        let prevTask = Task<Void, Never> {
            await gate.wait()
            await recorder.record("old")
        }
        let deletePair = await AudioPlayerService.makeDeleteSessionBarrier(
            coordinator: coordinator, pendingTask: prevTask, sessionID: sid)
        let deleteTail = deletePair.tail
        let newTask = Task<Void, Never> {
            _ = await deleteTail.value
            let remaining = await store.fetchRecentSessions(limit: 10)
            XCTAssertTrue(remaining.isEmpty, "新事件执行前删除必须完整提交")
            await recorder.record("new")
        }
        await gate.release()
        let outcome = await deletePair.operation.value
        XCTAssertEqual(outcome.status, .applied)
        _ = await newTask.value
        let order = await recorder.snapshot()
        XCTAssertEqual(order, ["old", "new"], "旧事件先完成；新事件已验证删除提交")
    }

    /// operation 与 tail 多次 await 仍只执行一次（Task 结果缓存）。
    func testDeleteSessionBarrierOperationExecutesOnce() async throws {
        let container = try makeContainer()
        let (coordinator, store, _) = makeCoordinator(container: container)
        _ = await coordinator.apply(.started(snap(generation: 1, uptime: 0, wallDate: baseDate)))
        _ = await coordinator.apply(.stopped(snap(generation: 1, uptime: 5000, wallDate: baseDate.addingTimeInterval(5))))
        let sid = await store.fetchRecentSessions(limit: 10).first!.sessionID

        let counter = DeleteCounter()
        let prevTask: Task<Void, Never>? = nil
        // 多次等待同一 operation，应返回相同结果且不重复删除。
        let pair = await AudioPlayerService.makeDeleteSessionBarrier(
            coordinator: coordinator, pendingTask: prevTask, sessionID: sid)
        let o1 = await pair.operation.value
        let o2 = await pair.operation.value
        let o3 = await pair.operation.value
        XCTAssertEqual(o1.status, .applied)
        XCTAssertEqual(o1, o2, "多次 await 返回同一结果（Task 缓存）")
        XCTAssertEqual(o2, o3)
        _ = await pair.tail.value
        _ = await pair.tail.value
        XCTAssertEqual(sessionCount(container: container, workID: 1), 0)
        await counter.recordCalled()
    }

    // MARK: - History 聚合 completed/totalSeconds 语义

    /// completed 为剩余 sessions 任一 completed，非仅 mostRecent。
    /// 场景：session1 completed=true（旧），session2 completed=false（新）；删 session2 → history.completed=true。
    func testHistoryCompletedIsAnyRemainingCompleted() async throws {
        let container = try makeContainer()
        let (_, store, _) = makeCoordinator(container: container)
        let context = ModelContext(container)
        let s1 = ListeningSession(sessionID: "s1", workID: 1, trackHash: "1/f1",
                                  trackTitle: "T1", startedAt: baseDate,
                                  listenSeconds: 10,
                                  createdAt: baseDate, updatedAt: baseDate,
                                  lastActiveAt: baseDate,
                                  completed: true)
        let feb = baseDate.addingTimeInterval(31 * 86400)
        let s2 = ListeningSession(sessionID: "s2", workID: 1, trackHash: "1/f1",
                                  trackTitle: "T2", startedAt: feb,
                                  listenSeconds: 5,
                                  createdAt: feb, updatedAt: feb,
                                  lastActiveAt: feb,
                                  completed: false)
        context.insert(s1); context.insert(s2)
        try context.save()
        // 删除 session2（最新，completed=false）→ remaining={s1 completed=true}
        let outcome = await store.deleteListeningSession(sessionID: "s2", revision: 100)
        XCTAssertEqual(outcome.status, .applied)
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h?.completed, true, "completed 取剩余任一 completed")
    }

    /// totalSeconds 过滤 NaN/负值归 0；playCount = 剩余 session 数。
    func testHistoryTotalSecondsFiltersNaNAndNegative() async throws {
        let container = try makeContainer()
        let (_, store, _) = makeCoordinator(container: container)
        let context = ModelContext(container)
        let s1 = ListeningSession(sessionID: "s1", workID: 1, trackHash: "1/f1",
                                  trackTitle: "T1", startedAt: baseDate,
                                  listenSeconds: 10,
                                  createdAt: baseDate, updatedAt: baseDate,
                                  lastActiveAt: baseDate)
        let feb = baseDate.addingTimeInterval(31 * 86400)
        // s2 含非法 listenSeconds（NaN/负）
        let s2 = ListeningSession(sessionID: "s2", workID: 1, trackHash: "1/f1",
                                  trackTitle: "T2", startedAt: feb,
                                  listenSeconds: Double.nan,
                                  createdAt: feb, updatedAt: feb,
                                  lastActiveAt: feb)
        let s3 = ListeningSession(sessionID: "s3", workID: 1, trackHash: "1/f1",
                                  trackTitle: "T3", startedAt: feb.addingTimeInterval(100),
                                  listenSeconds: -20,
                                  createdAt: feb.addingTimeInterval(100),
                                  updatedAt: feb.addingTimeInterval(100),
                                  lastActiveAt: feb.addingTimeInterval(100))
        context.insert(s1); context.insert(s2); context.insert(s3)
        try context.save()
        // 删除 s3（最新）→ remaining={s1=10, s2=NaN}
        let outcome = await store.deleteListeningSession(sessionID: "s3", revision: 100)
        XCTAssertEqual(outcome.status, .applied)
        let h = await store.fetchHistory(workID: 1)
        XCTAssertEqual(h?.totalListenSeconds ?? -1, 10, accuracy: 0.5, "NaN/负值过滤")
        XCTAssertEqual(h?.playCount, 2, "playCount = 剩余 session 数")
    }

    // MARK: - 左滑删除命中决策

    /// 打开态按钮命中并触发删除；关闭态不拦截（穿透到前景，保留 tap/drag 互斥）。
    func testSwipeDeleteHitDecisionOpenCloseSemantics() {
        let open = DeleteHitDecision.resolve(isSwipeOpen: true)
        XCTAssertTrue(open.allowsHitTesting, "打开态命中")
        XCTAssertTrue(open.shouldFireDelete, "打开态触发删除")
        XCTAssertEqual(open.opacityValue, 1)
        let closed = DeleteHitDecision.resolve(isSwipeOpen: false)
        XCTAssertFalse(closed.allowsHitTesting, "关闭态不拦截（穿透前景）")
        XCTAssertFalse(closed.shouldFireDelete, "关闭态不触发删除")
        XCTAssertEqual(closed.opacityValue, 0)
    }
}

/// 测试用 continuation 门：控制 prev task 完成时机，验证 barrier 顺序。
private actor ContinueGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if released { return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            waiters.append(c)
        }
    }
    func release() {
        released = true
        for w in waiters { w.resume() }
        waiters.removeAll()
    }
}

/// 记录事件执行顺序，用于断言 old→delete→new。
private actor OrderRecorder {
    private var order: [String] = []
    func record(_ tag: String) async { order.append(tag) }
    func snapshot() async -> [String] { order }
}

private actor DeleteCounter {
    private(set) var called = 0
    func recordCalled() async { called += 1 }
}

/// 观察 barrier operation 结果，避免用 structured task group 包住永不结束子任务。
private actor BarrierOutcomeObserver {
    private(set) var completed = false
    private(set) var recordedOutcome: SessionDeletionOutcome?
    func record(_ o: SessionDeletionOutcome) async {
        recordedOutcome = o
        completed = true
    }
    func isCompleted() async -> Bool { completed }
    func outcome() async -> SessionDeletionOutcome? { recordedOutcome }
}
