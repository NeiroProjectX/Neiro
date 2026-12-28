import Foundation
import SwiftData
import SwiftUI
#if canImport(SQLite3)
import SQLite3
#endif

/// Persists history, sessions, and checkpoints with revision/deletion gates, returning immutable records across the actor boundary.
/// Compound history/session/tick-checkpoint writes and privacy clears commit atomically; lifecycle checkpoints use separate calls.
actor PlaybackPersistenceStore {
    private(set) var diagnostics: String?
    /// 容器打开失败的原因；成功时为 nil。用于区分"没有数据"与"库打不开"。
    private(set) var containerFailureReason: String?
    private var container: ModelContainer?

    /// Highest applied delta revision per work; only newer deltas may accumulate.
    private var deltaLatestRevision: [Int: Int] = [:]
    /// Highest applied snapshot revision per work; delta and snapshot gates are independent.
    private var snapshotLatestRevision: [Int: Int] = [:]
    private var historyTombstoneRevision: [Int: Int] = [:]

    // MARK: - Durable deletion gates

    /// Writes remain disabled until persisted deletion gates are loaded.
    private var tombstonesReady: Bool = false
    private var tombstoneLoadFailed: Bool = false
    /// Per-work history deletion gates; writes at or below the revision are rejected.
    private var historyWorkTombstone: [Int: Int] = [:]
    private var historyGlobalTombstone: Int?
    private var sessionWorkTombstone: [Int: Int] = [:]
    private var sessionGlobalTombstone: Int?
    private var checkpointWorkTombstone: [Int: Int] = [:]
    private var checkpointGlobalTombstone: Int?
    /// Per-session deletion gates reject late start, tick, and close events.
    private var sessionIDTombstoneRevisions: [String: Int] = [:]

    init(container: ModelContainer?) {
        self.container = container
        guard let container else {
            diagnostics = "持久化存储未初始化：本地数据库不可用，历史/会话功能已禁用"
            return
        }        // 初始化阶段同步读取墓碑，再开放写入；解析使用静态辅助函数，避免提前进入 actor 隔离域。
        let ctx = ModelContext(container)
        do {
            let all = try ctx.fetch(FetchDescriptor<PrivacyTombstone>())
            let parsed = Self.parseTombstones(all)
            historyWorkTombstone = parsed.historyWork
            historyGlobalTombstone = parsed.historyGlobal
            sessionWorkTombstone = parsed.sessionWork
            sessionGlobalTombstone = parsed.sessionGlobal
            checkpointWorkTombstone = parsed.checkpointWork
            checkpointGlobalTombstone = parsed.checkpointGlobal
            sessionIDTombstoneRevisions = parsed.sessionIDTombstones
            tombstonesReady = true
        } catch {
            tombstoneLoadFailed = true
            diagnostics = "tombstone 加载失败：清理防复活不可用"
        }
    }

    /// 记录容器打开失败原因以供诊断展示，区分存储不可用与空历史（避免误判为磁盘数据丢失）。
    func reportContainerFailure(_ reason: String?) {
        guard let reason, !reason.isEmpty else { return }
        containerFailureReason = reason
        diagnostics = "本地数据库打开失败：\(reason)"
    }

    /// Parsed snapshot of the in-memory deletion gates.
    private struct ParsedTombstones {
        let historyWork: [Int: Int]
        let historyGlobal: Int?
        let sessionWork: [Int: Int]
        let sessionGlobal: Int?
        let checkpointWork: [Int: Int]
        let checkpointGlobal: Int?
        let sessionIDTombstones: [String: Int]
    }

    /// Parses persisted deletion gates into the highest revision for each scope and work.
    private static func parseTombstones(_ all: [PrivacyTombstone]) -> ParsedTombstones {
        var hw: [Int: Int] = [:], sw: [Int: Int] = [:], cw: [Int: Int] = [:]
        var hg: Int?, sg: Int?, cg: Int?
        var sidTomb: [String: Int] = [:]
        for t in all {
            if t.scope == "session-id", let sid = t.sessionID, !sid.isEmpty {
                sidTomb[sid] = max(sidTomb[sid] ?? 0, t.revision)
                continue
            }
            switch (t.scope, t.workID) {
            case ("history", let w?):
                hw[w] = max(hw[w] ?? 0, t.revision)
            case ("history", nil):
                hg = max(hg ?? 0, t.revision)
            case ("session", let w?):
                sw[w] = max(sw[w] ?? 0, t.revision)
            case ("session", nil):
                sg = max(sg ?? 0, t.revision)
            case ("checkpoint", let w?):
                cw[w] = max(cw[w] ?? 0, t.revision)
            case ("checkpoint", nil):
                cg = max(cg ?? 0, t.revision)
            default:
                break
            }
        }
        return ParsedTombstones(historyWork: hw, historyGlobal: hg,
                                sessionWork: sw, sessionGlobal: sg,
                                checkpointWork: cw, checkpointGlobal: cg,
                                sessionIDTombstones: sidTomb)
    }

    /// Rejects writes at or below the global or per-work deletion revision.
    private func tombstoneBlocks(scope: String, workID: Int, revision: Int) -> Bool {
        switch scope {
        case "history":
            if let g = historyGlobalTombstone, revision <= g { return true }
            if let w = historyWorkTombstone[workID], revision <= w { return true }
        case "session":
            if let g = sessionGlobalTombstone, revision <= g { return true }
            if let w = sessionWorkTombstone[workID], revision <= w { return true }
        case "checkpoint":
            if let g = checkpointGlobalTombstone, revision <= g { return true }
            if let w = checkpointWorkTombstone[workID], revision <= w { return true }
        default:
            break
        }
        return false
    }

    /// Rejects late events for a deleted session when their revision is not newer than its deletion gate.
    private func sessionIDTombstoneBlocks(sessionID: String, revision: Int) -> Bool {
        if let t = sessionIDTombstoneRevisions[sessionID], revision <= t { return true }
        return false
    }

    var isAvailable: Bool { container != nil }

    // MARK: - Event routing

    /// Routes an immutable persistence event to its history or session operation.
    func apply(_ event: PlaybackPersistenceEvent) {
        switch event {
        case let .historyDelta(workID, deltaSeconds, deltaPlays, track, revision, at):
            addListenDelta(workID: workID,
                           deltaSeconds: deltaSeconds,
                           deltaPlays: deltaPlays,
                           track: track,
                           revision: revision,
                           at: at)
        case let .historySnapshot(workID, snapshot, revision, at):
            upsertHistorySnapshot(workID: workID,
                                  snapshot: snapshot,
                                  revision: revision,
                                  at: at)
        case let .clearHistory(workID, revision, at):
            clearHistory(workID: workID, revision: revision, at: at)
        case let .sessionStart(workID, track, sessionID, startedAt, statisticalDay, initialTrackCount, revision):
            startSession(workID: workID,
                         track: track,
                         sessionID: sessionID,
                         startedAt: startedAt,
                         statisticalDay: statisticalDay,
                         initialTrackCount: initialTrackCount,
                         revision: revision)
        case let .sessionTick(sessionID, deltaSeconds, revision, at):
            tickSession(sessionID: sessionID,
                        deltaSeconds: deltaSeconds,
                        revision: revision,
                        at: at)
        case let .sessionClose(sessionID, endedAt, revision):
            closeSession(sessionID: sessionID,
                         endedAt: endedAt,
                         revision: revision)
        }
    }

    // MARK: - Atomic history and session writes

    private typealias PerformResult = (status: PersistenceOpStatus, error: String?)

    /// Applies history, session, and optional checkpoint changes atomically; revision gates advance only after saving.
    /// A failed or partially applied history/session pair rolls back. Session batches require every child operation to apply.
    func applyCompound(_ op: CompoundPersistenceOperation) -> PersistenceWriteOutcome {
        guard let container else {
            return PersistenceWriteOutcome(
                historyStatus: op.history == .none ? .noop : .failed,
                sessionStatus: op.session == .none ? .noop : .failed,
                checkpointStatus: op.checkpoint == .none ? .noop : .failed,
                diagnostics: "持久化存储未初始化：复合写入已禁用")
        }
        guard tombstonesReady else {
            return PersistenceWriteOutcome(
                historyStatus: op.history == .none ? .noop : .failed,
                sessionStatus: op.session == .none ? .noop : .failed,
                checkpointStatus: op.checkpoint == .none ? .noop : .failed,
                diagnostics: tombstoneLoadFailed ? "tombstone 加载失败：写入已禁用" : "tombstone 未就绪：写入已禁用")
        }
        let context = ModelContext(container)
        var historyStatus: PersistenceOpStatus = .noop
        var sessionStatus: PersistenceOpStatus = .noop
        var checkpointStatus: PersistenceOpStatus = .noop
        var msgs: [String] = []
        var historyDeltaToAdvance: (workID: Int, revision: Int)?
        var historySnapshotToAdvance: (workID: Int, revision: Int)?
        var historyClearToAdvance: (workID: Int, revision: Int)?
        var checkpointWriteToAdvance: (key: String, revision: Int)?
        var checkpointClearToAdvance: (key: String, revision: Int)?

        switch op.history {
        case let .delta(workID, deltaSeconds, deltaPlays, track, revision, at):
            if tombstoneBlocks(scope: "history", workID: workID, revision: revision) { break }
            if let applied = deltaLatestRevision[workID], revision <= applied { break }
            let r = performHistoryDelta(context, workID: workID,
                                        deltaSeconds: deltaSeconds,
                                        deltaPlays: deltaPlays,
                                        track: track,
                                        revision: revision,
                                        at: at)
            if r.status == .failed {
                historyStatus = .failed
                if let e = r.error { msgs.append(e) }
            } else {
                historyStatus = .applied
                historyDeltaToAdvance = (workID, revision)
            }
        case let .snapshot(workID, snapshot, revision, at):
            if tombstoneBlocks(scope: "history", workID: workID, revision: revision) { break }
            if let applied = snapshotLatestRevision[workID], revision <= applied { break }
            let r = performHistorySnapshot(context, workID: workID,
                                          snapshot: snapshot,
                                          revision: revision,
                                          at: at)
            if r.status == .failed {
                historyStatus = .failed
                if let e = r.error { msgs.append(e) }
            } else {
                historyStatus = .applied
                historySnapshotToAdvance = (workID, revision)
            }
        case let .deltaAndSnapshot(workID, deltaSeconds, deltaPlays, track, snapshot, revision, at):
            if tombstoneBlocks(scope: "history", workID: workID, revision: revision) { break }
            if let applied = deltaLatestRevision[workID], revision <= applied {
            } else {
                let r = performHistoryDelta(context, workID: workID,
                                            deltaSeconds: deltaSeconds,
                                            deltaPlays: deltaPlays,
                                            track: track,
                                            revision: revision,
                                            at: at)
                if r.status == .failed {
                    historyStatus = .failed
                    if let e = r.error { msgs.append(e) }
                } else {
                    historyDeltaToAdvance = (workID, revision)
                }
            }
            if historyStatus != .failed {
                if let applied = snapshotLatestRevision[workID], revision <= applied {
                } else {
                    let r = performHistorySnapshot(context, workID: workID,
                                                 snapshot: snapshot,
                                                 revision: revision,
                                                 at: at)
                    if r.status == .failed {
                        historyStatus = .failed
                        if let e = r.error { msgs.append(e) }
                    } else {
                        historySnapshotToAdvance = (workID, revision)
                    }
                }
            }
            if historyStatus != .failed,
               historyDeltaToAdvance != nil || historySnapshotToAdvance != nil {
                historyStatus = .applied
            }
        case let .clear(workID, revision, at):
            let maxApplied = max(deltaLatestRevision[workID] ?? 0, snapshotLatestRevision[workID] ?? 0)
            if maxApplied > revision { break }
            let r = performHistoryClear(context, workID: workID,
                                        revision: revision,
                                        at: at)
            if r.status == .failed {
                historyStatus = .failed
                if let e = r.error { msgs.append(e) }
            } else {
                historyStatus = .applied
                historyClearToAdvance = (workID, revision)
            }
        case .none:
            break
        }

        if historyStatus == .failed {
            context.rollback()
            return PersistenceWriteOutcome(
                historyStatus: .failed,
                sessionStatus: op.session == .none ? .noop : .failed,
                checkpointStatus: op.checkpoint == .none ? .noop : .failed,
                diagnostics: msgs.isEmpty ? "历史写入失败，事务已回滚" : msgs.joined(separator: "；"))
        }

        let sessionResult = performSessionOperation(op.session, in: context)
        sessionStatus = sessionResult.status
        if let error = sessionResult.error { msgs.append(error) }

        if sessionStatus == .failed {
            context.rollback()
            return PersistenceWriteOutcome(
                historyStatus: op.history == .none ? .noop : .failed,
                sessionStatus: .failed,
                checkpointStatus: op.checkpoint == .none ? .noop : .failed,
                diagnostics: msgs.isEmpty ? "会话写入失败，事务已回滚" : msgs.joined(separator: "；"))
        }

        // A no-op paired with an applied operation would desynchronize history and sessions; roll both back.
        if op.history != .none, op.session != .none,
           (historyStatus == .applied) != (sessionStatus == .applied) {
            context.rollback()
            return PersistenceWriteOutcome(
                historyStatus: .failed,
                sessionStatus: .failed,
                checkpointStatus: op.checkpoint == .none ? .noop : .failed,
                diagnostics: "复合写入仅部分生效，已回滚以保持历史与会话一致")
        }

        // Coalesce optional checkpoint change into the same ModelContext.save() transaction.
        switch op.checkpoint {
        case let .write(snapshot):
            if !snapshot.trackHash.isEmpty {
                let key = "\(snapshot.workID)|\(snapshot.trackHash)"
                let blockedByKey = checkpointKeyTombstone[key].map { snapshot.revision <= $0 } ?? false
                let blockedByTombstone = tombstoneBlocks(scope: "checkpoint", workID: snapshot.workID, revision: snapshot.revision)
                let stale = checkpointLatestRevision[key].map { snapshot.revision <= $0 } ?? false
                if !blockedByKey && !blockedByTombstone && !stale {
                    var desc = FetchDescriptor<PlaybackCheckpoint>(predicate: #Predicate { $0.key == key })
                    desc.fetchLimit = 1
                    do {
                        let now = Date()
                        if let existing = try context.fetch(desc).first {
                            existing.trackTitle = snapshot.trackTitle
                            existing.position = snapshot.position
                            existing.duration = snapshot.duration
                            existing.queueIndex = snapshot.queueIndex
                            existing.updatedAt = now
                        } else {
                            context.insert(PlaybackCheckpoint(
                                key: key,
                                workID: snapshot.workID,
                                trackHash: snapshot.trackHash,
                                trackTitle: snapshot.trackTitle,
                                position: snapshot.position,
                                duration: snapshot.duration,
                                queueIndex: snapshot.queueIndex,
                                updatedAt: now))
                        }
                        checkpointStatus = .applied
                        checkpointWriteToAdvance = (key, snapshot.revision)
                    } catch {
                        checkpointStatus = .failed
                    }
                }
            }
        case let .clear(workID, trackHash, revision):
            if !trackHash.isEmpty {
                let key = "\(workID)|\(trackHash)"
                let stale = checkpointLatestRevision[key].map { $0 > revision } ?? false
                if !stale {
                    let desc = FetchDescriptor<PlaybackCheckpoint>(predicate: #Predicate { $0.key == key })
                    do {
                        let items = try context.fetch(desc)
                        for item in items { context.delete(item) }
                        checkpointStatus = .applied
                        checkpointClearToAdvance = (key, revision)
                    } catch {
                        checkpointStatus = .failed
                    }
                }
            }
        case .none:
            break
        }

        do {
            try context.save()
        } catch {
            context.rollback()
            let errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
            return PersistenceWriteOutcome(historyStatus: .failed,
                                          sessionStatus: .failed,
                                          checkpointStatus: op.checkpoint == .none ? .noop : .failed,
                                          diagnostics: "复合写入保存失败：\(errorMessage)")
        }

        // Advance in-memory gates only after the transaction commits.
        if let adv = historyDeltaToAdvance {
            deltaLatestRevision[adv.workID] = adv.revision
        }
        if let adv = historySnapshotToAdvance {
            snapshotLatestRevision[adv.workID] = adv.revision
            historyTombstoneRevision.removeValue(forKey: adv.workID)
        }
        if let adv = historyClearToAdvance {
            historyTombstoneRevision[adv.workID] = max(historyTombstoneRevision[adv.workID] ?? 0, adv.revision)
            deltaLatestRevision[adv.workID] = max(deltaLatestRevision[adv.workID] ?? 0, adv.revision)
            snapshotLatestRevision[adv.workID] = max(snapshotLatestRevision[adv.workID] ?? 0, adv.revision)
        }
        if let adv = checkpointWriteToAdvance {
            checkpointLatestRevision[adv.key] = adv.revision
            checkpointKeyTombstone.removeValue(forKey: adv.key)
        }
        if let adv = checkpointClearToAdvance {
            checkpointKeyTombstone[adv.key] = max(checkpointKeyTombstone[adv.key] ?? 0, adv.revision)
            checkpointLatestRevision[adv.key] = max(checkpointLatestRevision[adv.key] ?? 0, adv.revision)
        }

        return PersistenceWriteOutcome(historyStatus: historyStatus,
                                      sessionStatus: sessionStatus,
                                      checkpointStatus: checkpointStatus,
                                      diagnostics: msgs.isEmpty ? nil : msgs.joined(separator: "；"))
    }

    /// Applies session operations as a unit so a failed batch cannot partially close or start sessions.
    private func performSessionOperation(_ op: CompoundPersistenceOperation.SessionOp,
                                         in context: ModelContext) -> PerformResult {
        switch op {
        case let .start(workID, track, sessionID, startedAt, statisticalDay, initialTrackCount, revision):
            return performSessionStart(context, workID: workID, track: track, sessionID: sessionID,
                startedAt: startedAt, statisticalDay: statisticalDay,
                initialTrackCount: initialTrackCount, revision: revision)
        case let .tick(sessionID, deltaSeconds, revision, at):
            return performSessionTick(context, sessionID: sessionID, deltaSeconds: deltaSeconds,
                                      revision: revision, at: at)
        case let .close(sessionID, endedAt, revision, completed):
            return performSessionClose(context, sessionID: sessionID, endedAt: endedAt,
                                       revision: revision, completed: completed)
        case let .tickAndClose(sessionID, deltaSeconds, tickRevision, closeRevision, endedAt, completed):
            let tick = performSessionTick(context, sessionID: sessionID, deltaSeconds: deltaSeconds,
                                          revision: tickRevision, at: endedAt)
            guard tick.status == .applied else {
                return (.failed, tick.error ?? "会话增量未生效，关闭结算回滚")
            }
            let close = performSessionClose(context, sessionID: sessionID, endedAt: endedAt,
                                            revision: closeRevision, completed: completed)
            guard close.status == .applied else {
                return (.failed, close.error ?? "会话未真实关闭，复合结算回滚")
            }
            return (.applied, nil)
        case let .batch(operations):
            guard !operations.isEmpty else { return (.noop, nil) }
            for operation in operations {
                let result = performSessionOperation(operation, in: context)
                guard result.status == .applied else {
                    return (.failed, result.error ?? "会话切分未完整生效，事务回滚")
                }
            }
            return (.applied, nil)
        case .none:
            return (.noop, nil)
        }
    }

    // Mutates history in the supplied context; the caller owns saving and revision advancement.
    private func performHistoryDelta(_ context: ModelContext,
                                     workID: Int,
                                     deltaSeconds: Double,
                                     deltaPlays: Int,
                                     track: PlaybackTrackRef,
                                     revision: Int,
                                     at: Date) -> PerformResult {
        guard revision >= 0 else { return (.failed, "历史增量输入无效：revision 为负") }
        guard workID == track.workID else { return (.failed, "历史增量身份不一致：workID=\(workID) 与 track.workID=\(track.workID)") }
        guard deltaSeconds.isFinite, deltaSeconds >= 0, deltaPlays >= 0 else { return (.failed, "历史增量输入无效：deltaSeconds/deltaPlays 为负或非有限") }
        guard isQueueValid(queueIndex: track.queueIndex, queueCount: track.queueCount) else { return (.failed, "历史增量输入无效：queueIndex/queueCount 不合法") }
        var descriptor = FetchDescriptor<WorkPlaybackHistory>(
            predicate: #Predicate { $0.workID == workID }
        )
        descriptor.fetchLimit = 1
        guard let fetched = try? context.fetch(descriptor) else { return (.failed, "历史增量查询失败") }
        if let existing = fetched.first {
            existing.totalListenSeconds += deltaSeconds
            existing.playCount += deltaPlays
            if at >= existing.lastPlayedAt {
                existing.lastTrackHash = track.trackHash
                existing.lastTrackTitle = track.trackTitle
                existing.workTitle = track.workTitle
                existing.circleName = track.circleName
                existing.sourceID = track.sourceID
                existing.queueIndex = track.queueIndex
                existing.queueCount = track.queueCount
                existing.completed = track.completed
                existing.lastPlayedAt = at
                existing.updatedAt = at
            }
        } else {
            let h = WorkPlaybackHistory(
                workID: workID,
                totalListenSeconds: deltaSeconds,
                playCount: deltaPlays,
                lastTrackHash: track.trackHash,
                lastTrackTitle: track.trackTitle,
                lastPosition: 0,
                lastDuration: 0,
                lastPlayedAt: at,
                workTitle: track.workTitle,
                circleName: track.circleName,
                sourceID: track.sourceID,
                queueIndex: track.queueIndex,
                queueCount: track.queueCount,
                completed: track.completed,
                createdAt: at,
                updatedAt: at
            )
            context.insert(h)
        }
        return (.applied, nil)
    }

    private func performHistorySnapshot(_ context: ModelContext,
                                        workID: Int,
                                        snapshot: PlaybackHistorySnapshot,
                                        revision: Int,
                                        at: Date) -> PerformResult {
        guard revision >= 0 else { return (.failed, "历史快照输入无效：revision 为负") }
        guard workID == snapshot.workID else { return (.failed, "历史快照身份不一致：workID=\(workID) 与 snapshot.workID=\(snapshot.workID)") }
        guard snapshot.position.isFinite, snapshot.position >= 0,
              snapshot.duration.isFinite, snapshot.duration >= 0 else { return (.failed, "历史快照输入无效：position/duration 为负或非有限") }
        guard isQueueValid(queueIndex: snapshot.queueIndex, queueCount: snapshot.queueCount) else { return (.failed, "历史快照输入无效：queueIndex/queueCount 不合法") }
        var descriptor = FetchDescriptor<WorkPlaybackHistory>(
            predicate: #Predicate { $0.workID == workID }
        )
        descriptor.fetchLimit = 1
        guard let fetched = try? context.fetch(descriptor) else { return (.failed, "历史快照查询失败") }
        // 备份还原携带权威累计值时才覆盖，普通播放快照不触碰累计字段。
        let restoredTotalSeconds = snapshot.totalListenSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let restoredPlayCount = snapshot.playCount.flatMap { $0 >= 0 ? $0 : nil }
        if let existing = fetched.first {
            existing.lastTrackHash = snapshot.trackHash
            existing.lastTrackTitle = snapshot.trackTitle
            existing.lastPosition = snapshot.position
            existing.lastDuration = snapshot.duration
            existing.lastPlayedAt = max(existing.lastPlayedAt, snapshot.playedAt)
            existing.workTitle = snapshot.workTitle
            existing.circleName = snapshot.circleName
            existing.sourceID = snapshot.sourceID
            existing.queueIndex = snapshot.queueIndex
            existing.queueCount = snapshot.queueCount
            existing.completed = snapshot.completed
            if let restoredTotalSeconds {
                existing.totalListenSeconds = restoredTotalSeconds
            }
            if let restoredPlayCount {
                existing.playCount = restoredPlayCount
            }
            existing.updatedAt = at
        } else {
            let h = WorkPlaybackHistory(
                workID: workID,
                totalListenSeconds: restoredTotalSeconds ?? 0,
                playCount: restoredPlayCount ?? 0,
                lastTrackHash: snapshot.trackHash,
                lastTrackTitle: snapshot.trackTitle,
                lastPosition: snapshot.position,
                lastDuration: snapshot.duration,
                lastPlayedAt: snapshot.playedAt,
                workTitle: snapshot.workTitle,
                circleName: snapshot.circleName,
                sourceID: snapshot.sourceID,
                queueIndex: snapshot.queueIndex,
                queueCount: snapshot.queueCount,
                completed: snapshot.completed,
                createdAt: at,
                updatedAt: at
            )
            context.insert(h)
        }
        return (.applied, nil)
    }

    private func performHistoryClear(_ context: ModelContext,
                                     workID: Int,
                                     revision: Int,
                                     at: Date) -> PerformResult {
        guard revision >= 0 else { return (.failed, "历史清理输入无效：revision 为负") }
        let descriptor = FetchDescriptor<WorkPlaybackHistory>(
            predicate: #Predicate { $0.workID == workID }
        )
        guard let items = try? context.fetch(descriptor) else { return (.failed, "历史清理查询失败") }
        for item in items {
            context.delete(item)
        }
        return (.applied, nil)
    }

    private func performSessionStart(_ context: ModelContext,
                                     workID: Int,
                                     track: PlaybackTrackRef,
                                     sessionID: String,
                                     startedAt: Date,
                                     statisticalDay: String,
                                     initialTrackCount: Int,
                                     revision: Int) -> PerformResult {
        guard revision >= 0 else { return (.failed, "会话启动输入无效：revision 为负") }
        guard !sessionID.isEmpty else { return (.failed, "会话启动输入无效：sessionID 为空") }
        guard !statisticalDay.isEmpty else { return (.failed, "会话启动输入无效：statisticalDay 为空") }
        guard initialTrackCount >= 1 else { return (.failed, "会话启动输入无效：initialTrackCount 必须 >= 1") }
        guard workID == track.workID else { return (.failed, "会话启动身份不一致：workID=\(workID) 与 track.workID=\(track.workID)") }
        if tombstoneBlocks(scope: "session", workID: workID, revision: revision) { return (.noop, nil) }
        if sessionIDTombstoneBlocks(sessionID: sessionID, revision: revision) { return (.noop, nil) }
        var descriptor = FetchDescriptor<ListeningSession>(
            predicate: #Predicate { $0.sessionID == sessionID }
        )
        descriptor.fetchLimit = 1
        guard let fetched = try? context.fetch(descriptor) else { return (.failed, "会话启动查询失败") }
        if fetched.first != nil { return (.noop, nil) }
        let s = ListeningSession(
            sessionID: sessionID,
            workID: workID,
            trackHash: track.trackHash,
            trackTitle: track.trackTitle,
            startedAt: startedAt,
            endedAt: nil,
            listenSeconds: 0,
            isClosed: false,
            revision: revision,
            createdAt: startedAt,
            updatedAt: startedAt,
            workTitle: track.workTitle,
            circleName: track.circleName,
            sourceID: track.sourceID,
            lastActiveAt: startedAt,
            trackCount: initialTrackCount,
            completed: track.completed,
            statisticalDay: statisticalDay,
            artworkURL: track.artworkURL)
        context.insert(s)
        return (.applied, nil)
    }

    private func performSessionTick(_ context: ModelContext,
                                    sessionID: String,
                                    deltaSeconds: Double,
                                    revision: Int,
                                    at: Date) -> PerformResult {
        guard revision >= 0 else { return (.failed, "会话 tick 输入无效：revision 为负") }
        guard deltaSeconds.isFinite, deltaSeconds >= 0 else { return (.failed, "会话 tick 输入无效：deltaSeconds 为负或非有限") }
        var descriptor = FetchDescriptor<ListeningSession>(
            predicate: #Predicate { $0.sessionID == sessionID }
        )
        descriptor.fetchLimit = 1
        guard let fetched = try? context.fetch(descriptor) else { return (.failed, "会话 tick 查询失败") }
        guard let session = fetched.first else { return (.noop, nil) }
        if tombstoneBlocks(scope: "session", workID: session.workID, revision: revision) { return (.noop, nil) }
        if sessionIDTombstoneBlocks(sessionID: sessionID, revision: revision) { return (.noop, nil) }
        guard !session.isClosed else { return (.noop, nil) }
        guard revision > session.revision else { return (.noop, nil) }
        guard at >= session.lastActiveAt else { return (.noop, nil) }
        session.listenSeconds += deltaSeconds
        session.revision = revision
        session.lastActiveAt = at
        session.updatedAt = at
        return (.applied, nil)
    }

    private func performSessionClose(_ context: ModelContext,
                                     sessionID: String,
                                     endedAt: Date,
                                     revision: Int,
                                     completed: Bool?) -> PerformResult {
        guard revision >= 0 else { return (.failed, "会话关闭输入无效：revision 为负") }
        var descriptor = FetchDescriptor<ListeningSession>(
            predicate: #Predicate { $0.sessionID == sessionID }
        )
        descriptor.fetchLimit = 1
        guard let fetched = try? context.fetch(descriptor) else { return (.failed, "会话关闭查询失败") }
        guard let session = fetched.first else { return (.noop, nil) }
        if tombstoneBlocks(scope: "session", workID: session.workID, revision: revision) { return (.noop, nil) }
        if sessionIDTombstoneBlocks(sessionID: sessionID, revision: revision) { return (.noop, nil) }
        guard !session.isClosed else { return (.noop, nil) }
        guard revision > session.revision else { return (.noop, nil) }
        guard endedAt >= session.lastActiveAt else { return (.noop, nil) }
        session.isClosed = true
        session.endedAt = endedAt
        session.revision = revision
        if let c = completed { session.completed = c }
        session.lastActiveAt = endedAt
        session.updatedAt = endedAt
        return (.applied, nil)
    }

    // MARK: - History writes

    // Accumulate only newer revisions; an older wall time may add totals without replacing display metadata.
    private func addListenDelta(workID: Int,
                                deltaSeconds: Double,
                                deltaPlays: Int,
                                track: PlaybackTrackRef,
                                revision: Int,
                                at: Date) {
        guard let container else { return }
        guard tombstonesReady else { return }
        guard revision >= 0 else {
            diagnostics = "历史增量输入无效：revision 为负"
            return
        }
        guard workID == track.workID else {
            diagnostics = "历史增量身份不一致：workID=\(workID) 与 track.workID=\(track.workID)"
            return
        }
        guard deltaSeconds.isFinite, deltaSeconds >= 0, deltaPlays >= 0 else {
            diagnostics = "历史增量输入无效：deltaSeconds/deltaPlays 为负或非有限"
            return
        }
        guard isQueueValid(queueIndex: track.queueIndex, queueCount: track.queueCount) else {
            diagnostics = "历史增量输入无效：queueIndex/queueCount 不合法"
            return
        }
        if tombstoneBlocks(scope: "history", workID: workID, revision: revision) { return }
        if let applied = deltaLatestRevision[workID], revision <= applied { return }

        let context = ModelContext(container)
        var descriptor = FetchDescriptor<WorkPlaybackHistory>(
            predicate: #Predicate { $0.workID == workID }
        )
        descriptor.fetchLimit = 1

        let fetched: [WorkPlaybackHistory]
        do {
            fetched = try context.fetch(descriptor)
        } catch {
            diagnostics = "历史增量查询失败：\(error.localizedDescription)"
            return
        }

        let now = at
        if let existing = fetched.first {
            existing.totalListenSeconds += deltaSeconds
            existing.playCount += deltaPlays
            if at >= existing.lastPlayedAt {
                existing.lastTrackHash = track.trackHash
                existing.lastTrackTitle = track.trackTitle
                existing.workTitle = track.workTitle
                existing.circleName = track.circleName
                existing.sourceID = track.sourceID
                existing.queueIndex = track.queueIndex
                existing.queueCount = track.queueCount
                existing.completed = track.completed
                existing.lastPlayedAt = at
                existing.updatedAt = now
            }
        } else {
            let h = WorkPlaybackHistory(
                workID: workID,
                totalListenSeconds: deltaSeconds,
                playCount: deltaPlays,
                lastTrackHash: track.trackHash,
                lastTrackTitle: track.trackTitle,
                lastPosition: 0,
                lastDuration: 0,
                lastPlayedAt: at,
                workTitle: track.workTitle,
                circleName: track.circleName,
                sourceID: track.sourceID,
                queueIndex: track.queueIndex,
                queueCount: track.queueCount,
                completed: track.completed,
                createdAt: now,
                updatedAt: now
            )
            context.insert(h)
        }
        guard save(context) else {
            diagnostics = "历史增量保存失败"
            return
        }
        deltaLatestRevision[workID] = revision
    }

    // Snapshot and delta revisions are independent so either update cannot suppress the other.
    private func upsertHistorySnapshot(workID: Int,
                                       snapshot: PlaybackHistorySnapshot,
                                       revision: Int,
                                       at: Date) {
        guard let container else { return }
        guard tombstonesReady else { return }
        guard revision >= 0 else {
            diagnostics = "历史快照输入无效：revision 为负"
            return
        }
        guard workID == snapshot.workID else {
            diagnostics = "历史快照身份不一致：workID=\(workID) 与 snapshot.workID=\(snapshot.workID)"
            return
        }
        guard snapshot.position.isFinite, snapshot.position >= 0,
              snapshot.duration.isFinite, snapshot.duration >= 0 else {
            diagnostics = "历史快照输入无效：position/duration 为负或非有限"
            return
        }
        guard isQueueValid(queueIndex: snapshot.queueIndex, queueCount: snapshot.queueCount) else {
            diagnostics = "历史快照输入无效：queueIndex/queueCount 不合法"
            return
        }
        if tombstoneBlocks(scope: "history", workID: workID, revision: revision) { return }
        if let applied = snapshotLatestRevision[workID], revision <= applied { return }

        let context = ModelContext(container)
        var descriptor = FetchDescriptor<WorkPlaybackHistory>(
            predicate: #Predicate { $0.workID == workID }
        )
        descriptor.fetchLimit = 1

        let fetched: [WorkPlaybackHistory]
        do {
            fetched = try context.fetch(descriptor)
        } catch {
            diagnostics = "历史快照查询失败：\(error.localizedDescription)"
            return
        }

        let now = at
        // 备份还原携带权威累计值时才覆盖，普通播放快照不触碰累计字段。
        let restoredTotalSeconds = snapshot.totalListenSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let restoredPlayCount = snapshot.playCount.flatMap { $0 >= 0 ? $0 : nil }
        if let existing = fetched.first {
            existing.lastTrackHash = snapshot.trackHash
            existing.lastTrackTitle = snapshot.trackTitle
            existing.lastPosition = snapshot.position
            existing.lastDuration = snapshot.duration
            existing.lastPlayedAt = max(existing.lastPlayedAt, snapshot.playedAt)
            existing.workTitle = snapshot.workTitle
            existing.circleName = snapshot.circleName
            existing.sourceID = snapshot.sourceID
            existing.queueIndex = snapshot.queueIndex
            existing.queueCount = snapshot.queueCount
            existing.completed = snapshot.completed
            if let restoredTotalSeconds {
                existing.totalListenSeconds = restoredTotalSeconds
            }
            if let restoredPlayCount {
                existing.playCount = restoredPlayCount
            }
            existing.updatedAt = now
        } else {
            let h = WorkPlaybackHistory(
                workID: workID,
                totalListenSeconds: restoredTotalSeconds ?? 0,
                playCount: restoredPlayCount ?? 0,
                lastTrackHash: snapshot.trackHash,
                lastTrackTitle: snapshot.trackTitle,
                lastPosition: snapshot.position,
                lastDuration: snapshot.duration,
                lastPlayedAt: snapshot.playedAt,
                workTitle: snapshot.workTitle,
                circleName: snapshot.circleName,
                sourceID: snapshot.sourceID,
                queueIndex: snapshot.queueIndex,
                queueCount: snapshot.queueCount,
                completed: snapshot.completed,
                createdAt: now,
                updatedAt: now
            )
            context.insert(h)
        }
        guard save(context) else {
            diagnostics = "历史快照保存失败"
            return
        }
        snapshotLatestRevision[workID] = revision
        historyTombstoneRevision.removeValue(forKey: workID)
    }

    // Delete history and advance process-local gates; newer revisions may create history again.
    private func clearHistory(workID: Int, revision: Int, at: Date) {
        guard let container else { return }
        guard revision >= 0 else {
            diagnostics = "历史清理输入无效：revision 为负"
            return
        }
        let maxApplied = max(deltaLatestRevision[workID] ?? 0, snapshotLatestRevision[workID] ?? 0)
        if maxApplied > revision { return }
        let context = ModelContext(container)
        let descriptor = FetchDescriptor<WorkPlaybackHistory>(
            predicate: #Predicate { $0.workID == workID }
        )
        let items: [WorkPlaybackHistory]
        do {
            items = try context.fetch(descriptor)
        } catch {
            diagnostics = "历史清理查询失败：\(error.localizedDescription)"
            return
        }
        for item in items {
            context.delete(item)
        }
        guard save(context) else {
            diagnostics = "历史清理保存失败"
            return
        }
        historyTombstoneRevision[workID] = max(historyTombstoneRevision[workID] ?? 0, revision)
        deltaLatestRevision[workID] = max(deltaLatestRevision[workID] ?? 0, revision)
        snapshotLatestRevision[workID] = max(snapshotLatestRevision[workID] ?? 0, revision)
    }

    // MARK: - History queries

    /// Fetches one immutable history record without exposing a SwiftData model across the actor boundary.
    func fetchHistory(workID: Int) -> WorkPlaybackHistoryRecord? {
        guard let container else { return nil }
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<WorkPlaybackHistory>(
            predicate: #Predicate { $0.workID == workID }
        )
        descriptor.fetchLimit = 1
        do {
            guard let h = try context.fetch(descriptor).first else { return nil }
            return WorkPlaybackHistoryRecord(from: h)
        } catch {
            diagnostics = "历史查询失败：\(error.localizedDescription)"
            return nil
        }
    }

    /// Fetches recent history records ordered by playback time.
    func fetchRecentHistories(limit: Int = 50) -> [WorkPlaybackHistoryRecord] {
        guard let container else { return [] }
        guard limit > 0 else { return [] }
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<WorkPlaybackHistory>(
            sortBy: [.init(\.lastPlayedAt, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        do {
            return try context.fetch(descriptor).map { WorkPlaybackHistoryRecord(from: $0) }
        } catch {
            diagnostics = "最近历史查询失败：\(error.localizedDescription)"
            return []
        }
    }

    // MARK: - Paged history and resume queries

    /// Fetches a history page, preserving query errors; non-positive limits succeed empty and negative offsets use zero.
    func fetchRecentHistoriesPage(offset: Int, limit: Int) -> Result<[WorkPlaybackHistoryRecord], PlaybackPersistenceError> {
        guard let container else { return .failure(.unavailable) }
        guard limit > 0 else { return .success([]) }
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<WorkPlaybackHistory>(
            sortBy: [.init(\.lastPlayedAt, order: .reverse)]
        )
        descriptor.fetchOffset = max(offset, 0)
        descriptor.fetchLimit = limit
        do {
            let records = try context.fetch(descriptor).map { WorkPlaybackHistoryRecord(from: $0) }
            return .success(records)
        } catch {
            return .failure(.fetchFailed(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")))
        }
    }

    /// 统计含未入编目历史（如自建目录/无番号作品）在内的去重会话作品数；可按需排除目录虚拟负 ID 以避免重复计入。
    func distinctSessionWorkCount(excludingNegativeIDs: Bool = false) -> Int {
        guard let container else { return 0 }
        let context = ModelContext(container)
        let descriptor = FetchDescriptor<ListeningSession>()
        do {
            let sessions = try context.fetch(descriptor)
            let projectedIDs = Set(
                sessions
                    .map { ListeningSessionRecord(from: $0) }
                    .filter { (!excludingNegativeIDs || $0.workID > 0) && (ListeningStatistics.includeInProjection($0) || $0.listenSeconds >= 5) }
                    .map(\.workID)
            )
            return projectedIDs.count
        } catch {
            return 0
        }
    }

    /// 全量分页导出播放历史，避免大库受固定条数上限静默截断。
    func fetchAllHistoriesForBackup(batchSize: Int = 2000) -> [WorkPlaybackHistoryRecord] {
        guard let container, batchSize > 0 else { return [] }
        let context = ModelContext(container)
        var offset = 0
        var all: [WorkPlaybackHistoryRecord] = []
        while true {
            var descriptor = FetchDescriptor<WorkPlaybackHistory>(
                sortBy: [.init(\.lastPlayedAt, order: .reverse)]
            )
            descriptor.fetchOffset = offset
            descriptor.fetchLimit = batchSize
            guard let batch = try? context.fetch(descriptor), !batch.isEmpty else { break }
            all.append(contentsOf: batch.map { WorkPlaybackHistoryRecord(from: $0) })
            if batch.count < batchSize { break }
            offset += batch.count
        }
        return all
    }

    /// 全量分页导出收听会话，避免大库受固定条数上限静默截断。
    func fetchAllSessionsForBackup(batchSize: Int = 2000) -> [ListeningSessionRecord] {
        guard let container, batchSize > 0 else { return [] }
        let context = ModelContext(container)
        var offset = 0
        var all: [ListeningSessionRecord] = []
        while true {
            var descriptor = FetchDescriptor<ListeningSession>(
                sortBy: [.init(\.startedAt, order: .reverse)]
            )
            descriptor.fetchOffset = offset
            descriptor.fetchLimit = batchSize
            guard let batch = try? context.fetch(descriptor), !batch.isEmpty else { break }
            all.append(contentsOf: batch.map { ListeningSessionRecord(from: $0) })
            if batch.count < batchSize { break }
            offset += batch.count
        }
        return all
    }

    /// Counts history records, distinguishing an empty store from unavailable storage or fetch failure.
    func countHistories() -> Result<Int, PlaybackPersistenceError> {
        guard let container else { return .failure(.unavailable) }
        let context = ModelContext(container)
        let descriptor = FetchDescriptor<WorkPlaybackHistory>()
        do {
            return .success(try context.fetchCount(descriptor))
        } catch {
            return .failure(.fetchFailed(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")))
        }
    }

    /// Returns recent histories eligible under ResumeEligibilityPolicy, fetching bounded uncompleted batches.
    /// Non-positive limits succeed empty; storage or fetch failures remain errors.
    func fetchContinueListening(limit: Int = 4) -> Result<[WorkPlaybackHistoryRecord], PlaybackPersistenceError> {
        guard let container else { return .failure(.unavailable) }
        guard limit > 0 else { return .success([]) }
        let context = ModelContext(container)
        let policy = ResumeEligibilityPolicy()
        let minPosition = ResumeEligibilityPolicy.minPosition
        let batchSize = max(limit * 4, 16)
        var eligible: [WorkPlaybackHistoryRecord] = []
        eligible.reserveCapacity(limit)
        var offset = 0
        do {
            while eligible.count < limit {
                var descriptor = FetchDescriptor<WorkPlaybackHistory>(
                    predicate: #Predicate<WorkPlaybackHistory> { !$0.completed && $0.lastPosition >= minPosition },
                    sortBy: [.init(\.lastPlayedAt, order: .reverse)]
                )
                descriptor.fetchLimit = batchSize
                descriptor.fetchOffset = offset
                let batch = try context.fetch(descriptor)
                if batch.isEmpty { break }
                for item in batch {
                    let record = WorkPlaybackHistoryRecord(from: item)
                    if case .eligible = policy.evaluate(position: record.lastPosition,
                                                        duration: record.lastDuration,
                                                        trackHash: record.lastTrackHash,
                                                        isCompleted: record.completed) {
                        eligible.append(record)
                        if eligible.count == limit { break }
                    }
                }
                if batch.count < batchSize { break }
                offset += batch.count
            }
            return .success(eligible)
        } catch {
            return .failure(.fetchFailed(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")))
        }
    }

    // MARK: - Session writes

    // Create a session without resetting an existing ID; its statistical day is fixed at creation.
    private func startSession(workID: Int,
                              track: PlaybackTrackRef,
                              sessionID: String,
                              startedAt: Date,
                              statisticalDay: String,
                              initialTrackCount: Int,
                              revision: Int) {
        guard let container else { return }
        guard tombstonesReady else { return }
        guard revision >= 0 else {
            diagnostics = "会话启动输入无效：revision 为负"
            return
        }
        guard !sessionID.isEmpty else {
            diagnostics = "会话启动输入无效：sessionID 为空"
            return
        }
        guard !statisticalDay.isEmpty else {
            diagnostics = "会话启动输入无效：statisticalDay 为空（创建时须固化统计日）"
            return
        }
        guard initialTrackCount >= 1 else {
            diagnostics = "会话启动输入无效：initialTrackCount 必须 >= 1"
            return
        }
        guard workID == track.workID else {
            diagnostics = "会话启动身份不一致：workID=\(workID) 与 track.workID=\(track.workID)"
            return
        }
        if tombstoneBlocks(scope: "session", workID: workID, revision: revision) { return }
        if sessionIDTombstoneBlocks(sessionID: sessionID, revision: revision) { return }

        let context = ModelContext(container)
        var descriptor = FetchDescriptor<ListeningSession>(
            predicate: #Predicate { $0.sessionID == sessionID }
        )
        descriptor.fetchLimit = 1

        let fetched: [ListeningSession]
        do {
            fetched = try context.fetch(descriptor)
        } catch {
            diagnostics = "会话启动查询失败：\(error.localizedDescription)"
            return
        }

        if fetched.first != nil { return }

        let s = ListeningSession(
            sessionID: sessionID,
            workID: workID,
            trackHash: track.trackHash,
            trackTitle: track.trackTitle,
            startedAt: startedAt,
            endedAt: nil,
            listenSeconds: 0,
            isClosed: false,
            revision: revision,
            createdAt: startedAt,
            updatedAt: startedAt,
            workTitle: track.workTitle,
            circleName: track.circleName,
            sourceID: track.sourceID,
            lastActiveAt: startedAt,
            trackCount: initialTrackCount,
            completed: track.completed,
            statisticalDay: statisticalDay
        )
        context.insert(s)
        guard save(context) else {
            diagnostics = "会话启动保存失败"
            return
        }
    }

    // Require a newer revision and a nondecreasing timestamp; rejected timestamps do not advance the gate.
    private func tickSession(sessionID: String,
                             deltaSeconds: Double,
                             revision: Int,
                             at: Date) {
        guard let container else { return }
        guard tombstonesReady else { return }
        guard revision >= 0 else {
            diagnostics = "会话 tick 输入无效：revision 为负"
            return
        }
        guard deltaSeconds.isFinite, deltaSeconds >= 0 else {
            diagnostics = "会话 tick 输入无效：deltaSeconds 为负或非有限"
            return
        }
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<ListeningSession>(
            predicate: #Predicate { $0.sessionID == sessionID }
        )
        descriptor.fetchLimit = 1
        let session: ListeningSession
        do {
            guard let s = try context.fetch(descriptor).first else { return }
            session = s
        } catch {
            diagnostics = "会话 tick 查询失败：\(error.localizedDescription)"
            return
        }
        if tombstoneBlocks(scope: "session", workID: session.workID, revision: revision) { return }
        if sessionIDTombstoneBlocks(sessionID: sessionID, revision: revision) { return }
        guard !session.isClosed else { return }
        guard revision > session.revision else { return }
        guard at >= session.lastActiveAt else {
            diagnostics = "会话 tick 时间回拨：at 早于 lastActiveAt，丢弃且不推进 revision"
            return
        }
        session.listenSeconds += deltaSeconds
        session.revision = revision
        session.lastActiveAt = at
        session.updatedAt = at
        guard save(context) else {
            diagnostics = "会话 tick 保存失败"
            return
        }
    }

    // Closing is idempotent and rejects timestamps earlier than lastActiveAt.
    private func closeSession(sessionID: String, endedAt: Date, revision: Int) {
        guard let container else { return }
        guard tombstonesReady else { return }
        guard revision >= 0 else {
            diagnostics = "会话关闭输入无效：revision 为负"
            return
        }
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<ListeningSession>(
            predicate: #Predicate { $0.sessionID == sessionID }
        )
        descriptor.fetchLimit = 1
        let session: ListeningSession
        do {
            guard let s = try context.fetch(descriptor).first else { return }
            session = s
        } catch {
            diagnostics = "会话关闭查询失败：\(error.localizedDescription)"
            return
        }
        if tombstoneBlocks(scope: "session", workID: session.workID, revision: revision) { return }
        if sessionIDTombstoneBlocks(sessionID: sessionID, revision: revision) { return }
        guard !session.isClosed else { return }
        guard revision > session.revision else { return }
        guard endedAt >= session.lastActiveAt else {
            diagnostics = "会话关闭时间回拨：endedAt 早于 lastActiveAt"
            return
        }
        session.isClosed = true
        session.endedAt = endedAt
        session.revision = revision
        session.lastActiveAt = endedAt
        session.updatedAt = endedAt
        guard save(context) else {
            diagnostics = "会话关闭保存失败"
            return
        }
    }

    // MARK: - Session queries

    /// Fetches one immutable session record without exposing a SwiftData model across the actor boundary.
    func fetchSession(sessionID: String) -> ListeningSessionRecord? {
        guard let container else { return nil }
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<ListeningSession>(
            predicate: #Predicate { $0.sessionID == sessionID }
        )
        descriptor.fetchLimit = 1
        do {
            guard let s = try context.fetch(descriptor).first else { return nil }
            return ListeningSessionRecord(from: s)
        } catch {
            diagnostics = "会话查询失败：\(error.localizedDescription)"
            return nil
        }
    }

    /// Fetches recent sessions ordered by start time.
    func fetchRecentSessions(limit: Int = 50) -> [ListeningSessionRecord] {
        guard let container else { return [] }
        guard limit > 0 else { return [] }
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<ListeningSession>(
            sortBy: [.init(\.startedAt, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        do {
            return try context.fetch(descriptor).map { ListeningSessionRecord(from: $0) }
        } catch {
            diagnostics = "最近会话查询失败：\(error.localizedDescription)"
            return []
        }
    }

    /// Fetches sessions that have not been closed.
    func fetchActiveSessions() -> [ListeningSessionRecord] {
        guard let container else { return [] }
        let context = ModelContext(container)
        let descriptor = FetchDescriptor<ListeningSession>(
            predicate: #Predicate { $0.isClosed == false },
            sortBy: [.init(\.startedAt, order: .reverse)]
        )
        do {
            return try context.fetch(descriptor).map { ListeningSessionRecord(from: $0) }
        } catch {
            diagnostics = "活跃会话查询失败：\(error.localizedDescription)"
            return []
        }
    }

    /// 切换账号时热替换底层 SwiftData 容器，清空内存防倒退缓存并重载新容器墓碑门禁。
    func switchContainer(_ newContainer: ModelContainer?, failureReason: String? = nil) {
        deltaLatestRevision.removeAll()
        snapshotLatestRevision.removeAll()
        historyTombstoneRevision.removeAll()
        historyWorkTombstone.removeAll()
        historyGlobalTombstone = nil
        sessionWorkTombstone.removeAll()
        sessionGlobalTombstone = nil
        checkpointLatestRevision.removeAll()
        checkpointKeyTombstone.removeAll()
        checkpointWorkTombstone.removeAll()
        checkpointGlobalTombstone = nil
        sessionIDTombstoneRevisions.removeAll()
        containerFailureReason = nil
        diagnostics = nil
        tombstonesReady = false
        tombstoneLoadFailed = false

        let previousContainerURL: URL? = {
            guard let existing = self.container,
                  let config = existing.configurations.first,
                  !config.isStoredInMemoryOnly else { return nil }
            return config.url
        }()

        self.container = newContainer
        #if canImport(SQLite3)
        if let previousContainerURL {
            Self.compactSQLiteStore(at: previousContainerURL)
        }
        #endif
        guard let newContainer else {
            if let failureReason, !failureReason.isEmpty {
                reportContainerFailure(failureReason)
            } else {
                diagnostics = "持久化存储未初始化：本地数据库不可用，历史/会话功能已禁用"
            }
            return
        }
        let ctx = ModelContext(newContainer)
        do {
            let all = try ctx.fetch(FetchDescriptor<PrivacyTombstone>())
            let parsed = Self.parseTombstones(all)
            historyWorkTombstone = parsed.historyWork
            historyGlobalTombstone = parsed.historyGlobal
            sessionWorkTombstone = parsed.sessionWork
            sessionGlobalTombstone = parsed.sessionGlobal
            checkpointWorkTombstone = parsed.checkpointWork
            checkpointGlobalTombstone = parsed.checkpointGlobal
            sessionIDTombstoneRevisions = parsed.sessionIDTombstones
            tombstonesReady = true
        } catch {
            tombstoneLoadFailed = true
            diagnostics = "tombstone 加载失败：清理防复活不可用"
        }
    }

    /// Returns the highest persisted session/tombstone revision, or zero for missing data or query failure.
    /// Ensures post-clear session allocations stay strictly above persisted deletion gates.
    func maxKnownSessionRevision() -> Int {
        guard let container else { return 0 }
        let context = ModelContext(container)
        var sDesc = FetchDescriptor<ListeningSession>(
            sortBy: [.init(\.revision, order: .reverse)]
        )
        sDesc.fetchLimit = 1
        let maxSession = (try? context.fetch(sDesc).first?.revision) ?? 0
        var tDesc = FetchDescriptor<PrivacyTombstone>(
            sortBy: [.init(\.revision, order: .reverse)]
        )
        tDesc.fetchLimit = 1
        let maxTombstone = (try? context.fetch(tDesc).first?.revision) ?? 0
        return max(maxSession, maxTombstone)
    }

    /// 汇总当前容器中达到统计投影门槛（>= 120s）的收听会话总时长，保持个人页与统计页口径一致。
    func totalListeningSeconds() -> Double {
        guard let container else { return 0 }
        let context = ModelContext(container)
        let descriptor = FetchDescriptor<ListeningSession>()
        guard let sessions = try? context.fetch(descriptor) else { return 0 }
        var sum = 0.0
        for session in sessions
            where session.listenSeconds.isFinite
            && session.listenSeconds >= ListeningStatistics.minimumProjectionSeconds {
            sum += session.listenSeconds
        }
        return sum
    }

    /// 检查当前持久化容器是否至少包含一条收听历史、会话或断点记录。
    func hasAnyRecords() -> Bool {
        guard let container else { return false }
        let context = ModelContext(container)
        var historyDesc = FetchDescriptor<WorkPlaybackHistory>()
        historyDesc.fetchLimit = 1
        if let items = try? context.fetch(historyDesc), !items.isEmpty { return true }

        var sessionDesc = FetchDescriptor<ListeningSession>()
        sessionDesc.fetchLimit = 1
        if let items = try? context.fetch(sessionDesc), !items.isEmpty { return true }

        var cpDesc = FetchDescriptor<PlaybackCheckpoint>()
        cpDesc.fetchLimit = 1
        if let items = try? context.fetch(cpDesc), !items.isEmpty { return true }

        return false
    }

    /// 备份覆盖恢复前清空当前账户库内全部历史、会话、断点与墓碑，
    /// 不写阻断全局墓碑，确保后续导入的备份条目与将来新增播放均可正常落盘。
    func wipeAllDataForBackupRestore() async {
        guard let container else { return }
        let context = ModelContext(container)
        do {
            for item in try context.fetch(FetchDescriptor<WorkPlaybackHistory>()) {
                context.delete(item)
            }
            for item in try context.fetch(FetchDescriptor<ListeningSession>()) {
                context.delete(item)
            }
            for item in try context.fetch(FetchDescriptor<PlaybackCheckpoint>()) {
                context.delete(item)
            }
            for item in try context.fetch(FetchDescriptor<PrivacyTombstone>()) {
                context.delete(item)
            }
            try context.save()
        } catch {
            context.rollback()
            diagnostics = "覆盖前清理失败：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))"
            return
        }
        deltaLatestRevision.removeAll()
        snapshotLatestRevision.removeAll()
        historyTombstoneRevision.removeAll()
        checkpointLatestRevision.removeAll()
        checkpointKeyTombstone.removeAll()
        historyWorkTombstone.removeAll()
        historyGlobalTombstone = nil
        sessionWorkTombstone.removeAll()
        sessionGlobalTombstone = nil
        checkpointWorkTombstone.removeAll()
        checkpointGlobalTombstone = nil
        sessionIDTombstoneRevisions.removeAll()
        tombstonesReady = true
        tombstoneLoadFailed = false
        #if canImport(SQLite3)
        Self.compactSQLiteStoreIfOnDisk(container: container)
        #endif
    }

    // MARK: - Track listened state queries

    /// 查询指定作品中已听完的音轨 hash 集合。
    /// 触发条件：音轨播放进度达到 85% 以上（断点 position / duration >= 0.85）或收听会话标记为 completed。
    func fetchListenedTrackHashes(workID: Int) -> Set<String> {
        guard let container else { return [] }
        let context = ModelContext(container)
        var listened = Set<String>()

        let cpDesc = FetchDescriptor<PlaybackCheckpoint>(
            predicate: #Predicate { $0.workID == workID }
        )
        if let checkpoints = try? context.fetch(cpDesc) {
            for cp in checkpoints {
                guard !cp.trackHash.isEmpty else { continue }
                if cp.duration > 0 && (cp.position / cp.duration) >= 0.85 {
                    listened.insert(cp.trackHash)
                }
            }
        }

        let sessDesc = FetchDescriptor<ListeningSession>(
            predicate: #Predicate { $0.workID == workID }
        )
        if let sessions = try? context.fetch(sessDesc) {
            for s in sessions {
                guard let hash = s.trackHash, !hash.isEmpty else { continue }
                if s.completed {
                    listened.insert(hash)
                }
            }
        }

        var histDesc = FetchDescriptor<WorkPlaybackHistory>(
            predicate: #Predicate { $0.workID == workID }
        )
        histDesc.fetchLimit = 1
        if let history = try? context.fetch(histDesc).first {
            if let lastHash = history.lastTrackHash, !lastHash.isEmpty {
                if history.completed || (history.lastDuration > 0 && (history.lastPosition / history.lastDuration) >= 0.85) {
                    listened.insert(lastHash)
                }
            }
        }

        return listened
    }

    // MARK: - Statistical-day queries

    /// Parses a positive four-digit year prefix followed by a hyphen.
    private static func validatedYearPrefix(_ prefix: String) -> Int? {
        guard prefix.count == 5 else { return nil }
        let yearEnd = prefix.index(prefix.startIndex, offsetBy: 4)
        guard prefix[yearEnd] == "-" else { return nil }
        let yearStr = String(prefix[prefix.startIndex..<yearEnd])
        guard let year = Int(yearStr), year > 0 else { return nil }
        return year
    }

    // String-range predicates are only coarse filters; validate dates in UTC and reject calendar normalization.
    private static func strictStatisticalDay(_ day: String) -> Bool {
        let parts = day.split(separator: "-")
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              y > 0, m >= 1, m <= 12, d >= 1, d <= 31 else {
            return false
        }
        var c = DateComponents()
        c.year = y
        c.month = m
        c.day = d
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let date = cal.date(from: c) else { return false }
        let verify = cal.dateComponents([.year, .month, .day], from: date)
        return verify.year == y && verify.month == m && verify.day == d
    }

    /// Pages by stored statistical day, validating dates before offset/limit so malformed rows consume no slots.
    /// Invalid prefixes or non-positive limits succeed empty; negative offsets use zero.
    func fetchSessions(statisticalDayPrefix prefix: String,
                       offset: Int,
                       limit: Int) -> Result<[ListeningSessionRecord], PlaybackPersistenceError> {
        guard let container else { return .failure(.unavailable) }
        guard let year = Self.validatedYearPrefix(prefix) else { return .success([]) }
        guard limit > 0 else { return .success([]) }
        let context = ModelContext(container)
        let lo = "\(year)-01-01"
        let hi = "\(year)-12-31"
        var descriptor = FetchDescriptor<ListeningSession>(
            predicate: #Predicate { $0.statisticalDay >= lo && $0.statisticalDay <= hi },
            sortBy: [.init(\.statisticalDay, order: .reverse),
                     .init(\.startedAt, order: .reverse)]
        )
        do {
            let matched = try context.fetch(descriptor)
            let strict = matched.filter { Self.strictStatisticalDay($0.statisticalDay) }
            let start = max(offset, 0)
            let end = min(start + limit, strict.count)
            let page: [ListeningSession] = start < end ? Array(strict[start..<end]) : []
            return .success(page.map { ListeningSessionRecord(from: $0) })
        } catch {
            return .failure(.fetchFailed(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")))
        }
    }

    /// Counts valid statistical days in a year; invalid prefixes succeed with zero, while storage failures remain errors.
    func countSessions(statisticalDayPrefix prefix: String) -> Result<Int, PlaybackPersistenceError> {
        guard let container else { return .failure(.unavailable) }
        guard let year = Self.validatedYearPrefix(prefix) else { return .success(0) }
        let context = ModelContext(container)
        let lo = "\(year)-01-01"
        let hi = "\(year)-12-31"
        let descriptor = FetchDescriptor<ListeningSession>(
            predicate: #Predicate { $0.statisticalDay >= lo && $0.statisticalDay <= hi }
        )
        do {
            let matched = try context.fetch(descriptor)
            let strict = matched.filter { Self.strictStatisticalDay($0.statisticalDay) }
            return .success(strict.count)
        } catch {
            return .failure(.fetchFailed(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")))
        }
    }

    /// Returns valid statistical-day years descending, always including the reference date’s year.
    func availableSessionYears(referenceDate: Date,
                               calendar: Calendar) -> Result<[Int], PlaybackPersistenceError> {
        guard let container else { return .failure(.unavailable) }
        let context = ModelContext(container)
        let descriptor = FetchDescriptor<ListeningSession>()
        var years = Set<Int>()
        do {
            let sessions = try context.fetch(descriptor)
            for s in sessions {
                guard Self.strictStatisticalDay(s.statisticalDay) else { continue }
                let yearStr = String(s.statisticalDay.prefix(4))
                guard let y = Int(yearStr), y > 0 else { continue }
                years.insert(y)
            }
        } catch {
            return .failure(.fetchFailed(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")))
        }
        let currentYear = calendar.component(.year, from: referenceDate)
        years.insert(currentYear)
        return .success(years.sorted(by: >))
    }

    // MARK: - 备份还原

    /// 备份还原历史条目，避免跨 actor 传递带标签元组。
    struct RestoredHistoryItem: Sendable {
        let snapshot: PlaybackHistorySnapshot
        let at: Date
    }

    /// 备份还原专用：合并单条历史（不以更小的累计值覆盖本地已有记录），绕过旧删除墓碑。
    func applyRestoredHistorySnapshot(workID: Int,
                                      snapshot: PlaybackHistorySnapshot,
                                      at: Date) async -> Bool {
        guard workID == snapshot.workID else { return false }
        let restored = await applyRestoredHistorySnapshots([RestoredHistoryItem(snapshot: snapshot, at: at)])
        return restored > 0
    }

    /// 批量还原历史记录：单次 `ModelContext.save()` 提交，绕过旧墓碑，保留更大的累计时长与播放次数。
    func applyRestoredHistorySnapshots(_ items: [RestoredHistoryItem]) async -> Int {
        guard let container, tombstonesReady, !items.isEmpty else { return 0 }
        let context = ModelContext(container)
        context.autosaveEnabled = false
        do {
            let existingList = try context.fetch(FetchDescriptor<WorkPlaybackHistory>())
            var existingByWorkID: [Int: WorkPlaybackHistory] = [:]
            existingByWorkID.reserveCapacity(existingList.count)
            for item in existingList {
                existingByWorkID[item.workID] = item
            }

            var written = 0
            for item in items {
                let snapshot = item.snapshot
                let at = item.at
                guard snapshot.position.isFinite, snapshot.position >= 0,
                      snapshot.duration.isFinite, snapshot.duration >= 0,
                      isQueueValid(queueIndex: snapshot.queueIndex, queueCount: snapshot.queueCount) else {
                    continue
                }
                let restoredTotalSeconds = snapshot.totalListenSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
                let restoredPlayCount = snapshot.playCount.flatMap { $0 >= 0 ? $0 : nil }
                if let existing = existingByWorkID[snapshot.workID] {
                    if let restoredTotalSeconds {
                        existing.totalListenSeconds = max(existing.totalListenSeconds, restoredTotalSeconds)
                    }
                    if let restoredPlayCount {
                        existing.playCount = max(existing.playCount, restoredPlayCount)
                    }
                    existing.completed = existing.completed || snapshot.completed
                    if snapshot.playedAt >= existing.lastPlayedAt {
                        existing.lastTrackHash = snapshot.trackHash
                        existing.lastTrackTitle = snapshot.trackTitle
                        existing.lastPosition = snapshot.position
                        existing.lastDuration = snapshot.duration
                        existing.lastPlayedAt = snapshot.playedAt
                        existing.workTitle = snapshot.workTitle
                        existing.circleName = snapshot.circleName
                        existing.sourceID = snapshot.sourceID
                        existing.queueIndex = snapshot.queueIndex
                        existing.queueCount = snapshot.queueCount
                    } else {
                        if existing.workTitle.isEmpty { existing.workTitle = snapshot.workTitle }
                        if existing.circleName.isEmpty { existing.circleName = snapshot.circleName }
                        if existing.sourceID.isEmpty { existing.sourceID = snapshot.sourceID }
                    }
                    existing.updatedAt = max(existing.updatedAt, at)
                } else {
                    let record = WorkPlaybackHistory(
                        workID: snapshot.workID,
                        totalListenSeconds: restoredTotalSeconds ?? 0,
                        playCount: restoredPlayCount ?? 0,
                        lastTrackHash: snapshot.trackHash,
                        lastTrackTitle: snapshot.trackTitle,
                        lastPosition: snapshot.position,
                        lastDuration: snapshot.duration,
                        lastPlayedAt: snapshot.playedAt,
                        workTitle: snapshot.workTitle,
                        circleName: snapshot.circleName,
                        sourceID: snapshot.sourceID,
                        queueIndex: snapshot.queueIndex,
                        queueCount: snapshot.queueCount,
                        completed: snapshot.completed,
                        createdAt: at,
                        updatedAt: at
                    )
                    context.insert(record)
                    existingByWorkID[snapshot.workID] = record
                }
                written += 1
            }

            guard written > 0 else { return 0 }
            try context.save()
            return written
        } catch {
            context.rollback()
            diagnostics = "还原历史保存失败：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))"
            return 0
        }
    }

    /// 批量还原收听会话：单次 `ModelContext.save()` 提交，绕过旧墓碑，按 `sessionID` 去重并返回实际写入数。
    func applyRestoredSessions(_ records: [BackupSessionRecord]) async -> Int {
        guard let container, tombstonesReady, !records.isEmpty else { return 0 }
        let context = ModelContext(container)
        context.autosaveEnabled = false
        do {
            let existingList = try context.fetch(FetchDescriptor<ListeningSession>())
            var seenIDs = Set(existingList.map(\.sessionID))
            var written = 0
            for s in records {
                guard !s.sessionID.isEmpty,
                      s.listenSeconds.isFinite, s.listenSeconds >= 0,
                      seenIDs.insert(s.sessionID).inserted else {
                    continue
                }
                let session = ListeningSession(
                    sessionID: s.sessionID,
                    workID: s.workID,
                    trackHash: s.trackHash,
                    trackTitle: s.trackTitle,
                    startedAt: s.startedAt,
                    endedAt: s.endedAt,
                    listenSeconds: s.listenSeconds,
                    isClosed: s.isClosed,
                    revision: max(0, s.revision),
                    createdAt: s.createdAt,
                    updatedAt: s.updatedAt,
                    workTitle: s.workTitle,
                    circleName: s.circleName,
                    sourceID: s.sourceID,
                    lastActiveAt: s.lastActiveAt,
                    trackCount: max(1, s.trackCount),
                    completed: s.completed,
                    statisticalDay: s.statisticalDay,
                    artworkURL: s.artworkURL
                )
                context.insert(session)
                written += 1
            }

            guard written > 0 else { return 0 }
            try context.save()
            return written
        } catch {
            context.rollback()
            diagnostics = "还原会话保存失败：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))"
            return 0
        }
    }

    /// 批量还原播放断点：单次 `ModelContext.save()` 提交，绕过旧墓碑，按 `workID|trackHash` 合并并返回实际写入数。
    func applyRestoredCheckpoints(_ records: [BackupCheckpointRecord]) async -> Int {
        guard let container, tombstonesReady, !records.isEmpty else { return 0 }
        let context = ModelContext(container)
        context.autosaveEnabled = false
        do {
            let existingList = try context.fetch(FetchDescriptor<PlaybackCheckpoint>())
            var existingByKey: [String: PlaybackCheckpoint] = [:]
            existingByKey.reserveCapacity(existingList.count)
            for cp in existingList {
                existingByKey[cp.key] = cp
            }

            let now = Date()
            var written = 0
            for cp in records {
                guard !cp.trackHash.isEmpty,
                      cp.position.isFinite, cp.position >= 0,
                      cp.duration.isFinite, cp.duration >= 0 else {
                    continue
                }
                let key = "\(cp.workID)|\(cp.trackHash)"
                if let existing = existingByKey[key] {
                    existing.trackTitle = cp.trackTitle
                    existing.position = cp.position
                    existing.duration = cp.duration
                    existing.queueIndex = cp.queueIndex
                    existing.updatedAt = now
                } else {
                    let created = PlaybackCheckpoint(
                        key: key,
                        workID: cp.workID,
                        trackHash: cp.trackHash,
                        trackTitle: cp.trackTitle,
                        position: cp.position,
                        duration: cp.duration,
                        queueIndex: cp.queueIndex,
                        updatedAt: now
                    )
                    context.insert(created)
                    existingByKey[key] = created
                }
                written += 1
            }

            guard written > 0 else { return 0 }
            try context.save()
            return written
        } catch {
            context.rollback()
            diagnostics = "还原断点保存失败：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))"
            return 0
        }
    }

    // MARK: - Deletion and checkpoint persistence

    private var checkpointLatestRevision: [String: Int] = [:]
    private var checkpointKeyTombstone: [String: Int] = [:]

    /// 仅删除正数 workID 下带有 `local/` 音轨前缀的历史记录与断点，保留主站收听会话与全局墓碑。
    func clearLegacyLocalArtifacts(workID: Int, revision: Int) async -> (history: PersistenceOpStatus, checkpoint: PersistenceOpStatus, diagnostics: String?) {
        guard let container else {
            return (.failed, .failed, "清理失败：持久化存储未初始化")
        }
        guard tombstonesReady else {
            return (.failed, .failed, tombstoneLoadFailed ? "清理失败：tombstone 加载失败" : "清理失败：tombstone 未就绪")
        }
        guard revision >= 0 else {
            return (.failed, .failed, "清理输入无效：revision 为负")
        }
        let context = ModelContext(container)
        var histStatus: PersistenceOpStatus = .noop
        var cpStatus: PersistenceOpStatus = .noop
        var clearedCheckpointKeys: [String] = []
        do {
            let histItems = try context.fetch(FetchDescriptor<WorkPlaybackHistory>(
                predicate: #Predicate { $0.workID == workID }))
            for item in histItems where (item.lastTrackHash ?? "").hasPrefix("local/") {
                context.delete(item)
                histStatus = .applied
            }
            let cpItems = try context.fetch(FetchDescriptor<PlaybackCheckpoint>(
                predicate: #Predicate { $0.workID == workID }))
            for item in cpItems where item.trackHash.hasPrefix("local/") {
                clearedCheckpointKeys.append(item.key)
                context.delete(item)
                cpStatus = .applied
            }
            if histStatus == .applied || cpStatus == .applied {
                try context.save()
            }
        } catch {
            context.rollback()
            return (.failed, .failed, "清理保存失败：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))")
        }
        if histStatus == .applied {
            deltaLatestRevision.removeValue(forKey: workID)
            snapshotLatestRevision.removeValue(forKey: workID)
        }
        for key in clearedCheckpointKeys {
            checkpointLatestRevision.removeValue(forKey: key)
            checkpointKeyTombstone[key] = max(checkpointKeyTombstone[key] ?? 0, revision)
        }
        return (histStatus, cpStatus, nil)
    }

    /// 同事务清理单部作品的历史、会话和断点，并持久化三类墓碑；墓碑未就绪时拒绝清理。
    func clearWorkData(workID: Int, revision: Int) async -> (history: PersistenceOpStatus, session: PersistenceOpStatus, checkpoint: PersistenceOpStatus, diagnostics: String?) {
        guard let container else {
            return (.failed, .failed, .failed, "清理失败：持久化存储未初始化")
        }
        guard tombstonesReady else {
            return (.failed, .failed, .failed, tombstoneLoadFailed ? "清理失败：tombstone 加载失败" : "清理失败：tombstone 未就绪")
        }
        guard revision >= 0 else {
            return (.failed, .failed, .failed, "清理输入无效：revision 为负")
        }
        let context = ModelContext(container)
        // noop 仅表示没有对应数据行可删；墓碑仍须提交，阻止迟到写入。
        var histStatus: PersistenceOpStatus = .noop
        var sessStatus: PersistenceOpStatus = .noop
        var cpStatus: PersistenceOpStatus = .noop
        do {
            let histItems = try context.fetch(FetchDescriptor<WorkPlaybackHistory>(
                predicate: #Predicate { $0.workID == workID }))
            let sessItems = try context.fetch(FetchDescriptor<ListeningSession>(
                predicate: #Predicate { $0.workID == workID }))
            let cpItems = try context.fetch(FetchDescriptor<PlaybackCheckpoint>(
                predicate: #Predicate { $0.workID == workID }))
            if !histItems.isEmpty {
                for item in histItems { context.delete(item) }
                histStatus = .applied
            }
            if !sessItems.isEmpty {
                for item in sessItems { context.delete(item) }
                sessStatus = .applied
            }
            if !cpItems.isEmpty {
                for item in cpItems { context.delete(item) }
                cpStatus = .applied
            }
            try upsertTombstone(in: context, scope: "history", workID: workID, revision: revision)
            try upsertTombstone(in: context, scope: "session", workID: workID, revision: revision)
            try upsertTombstone(in: context, scope: "checkpoint", workID: workID, revision: revision)
            try context.save()
        } catch {
            context.rollback()
            return (.failed, .failed, .failed, "清理保存失败：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))")
        }
        deltaLatestRevision.removeValue(forKey: workID)
        snapshotLatestRevision.removeValue(forKey: workID)
        historyTombstoneRevision.removeValue(forKey: workID)
        // 先复制待删键，再修改字典，避免遍历 Keys 时改动集合。
        let cpKeyPrefix = "\(workID)|"
        let latestKeys = Array(checkpointLatestRevision.keys.filter { $0.hasPrefix(cpKeyPrefix) })
        for key in latestKeys {
            checkpointLatestRevision.removeValue(forKey: key)
        }
        let tombKeys = Array(checkpointKeyTombstone.keys.filter { $0.hasPrefix(cpKeyPrefix) })
        for key in tombKeys {
            checkpointKeyTombstone.removeValue(forKey: key)
        }
        historyWorkTombstone[workID] = max(historyWorkTombstone[workID] ?? 0, revision)
        sessionWorkTombstone[workID] = max(sessionWorkTombstone[workID] ?? 0, revision)
        checkpointWorkTombstone[workID] = max(checkpointWorkTombstone[workID] ?? 0, revision)
        return (histStatus, sessStatus, cpStatus, nil)
    }

    /// 仅移除指定作品的继续收听历史与断点，保留已记录的收听会话统计。
    func clearContinueListeningWork(workID: Int, revision: Int) async -> (history: PersistenceOpStatus, checkpoint: PersistenceOpStatus, diagnostics: String?) {
        guard let container else {
            return (.failed, .failed, "清理失败：持久化存储未初始化")
        }
        guard tombstonesReady else {
            return (.failed, .failed, tombstoneLoadFailed ? "清理失败：tombstone 加载失败" : "清理失败：tombstone 未就绪")
        }
        guard revision >= 0 else {
            return (.failed, .failed, "清理输入无效：revision 为负")
        }
        let context = ModelContext(container)
        var histStatus: PersistenceOpStatus = .noop
        var cpStatus: PersistenceOpStatus = .noop
        do {
            let histItems = try context.fetch(FetchDescriptor<WorkPlaybackHistory>(
                predicate: #Predicate { $0.workID == workID }))
            let cpItems = try context.fetch(FetchDescriptor<PlaybackCheckpoint>(
                predicate: #Predicate { $0.workID == workID }))
            if !histItems.isEmpty {
                for item in histItems { context.delete(item) }
                histStatus = .applied
            }
            if !cpItems.isEmpty {
                for item in cpItems { context.delete(item) }
                cpStatus = .applied
            }
            try upsertTombstone(in: context, scope: "history", workID: workID, revision: revision)
            try upsertTombstone(in: context, scope: "checkpoint", workID: workID, revision: revision)
            try context.save()
        } catch {
            context.rollback()
            return (.failed, .failed, "清理保存失败：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))")
        }
        deltaLatestRevision.removeValue(forKey: workID)
        snapshotLatestRevision.removeValue(forKey: workID)
        historyTombstoneRevision.removeValue(forKey: workID)
        let cpKeyPrefix = "\(workID)|"
        for key in Array(checkpointLatestRevision.keys.filter { $0.hasPrefix(cpKeyPrefix) }) {
            checkpointLatestRevision.removeValue(forKey: key)
        }
        for key in Array(checkpointKeyTombstone.keys.filter { $0.hasPrefix(cpKeyPrefix) }) {
            checkpointKeyTombstone.removeValue(forKey: key)
        }
        historyWorkTombstone[workID] = max(historyWorkTombstone[workID] ?? 0, revision)
        checkpointWorkTombstone[workID] = max(checkpointWorkTombstone[workID] ?? 0, revision)
        return (histStatus, cpStatus, nil)
    }

    /// 清理全部本机数据 + 三层全局 PrivacyTombstone，同事务，并回收已被全局墓碑覆盖的细粒度墓碑与空闲页。
    func clearAllData(revision: Int) async -> (history: PersistenceOpStatus, session: PersistenceOpStatus, checkpoint: PersistenceOpStatus, diagnostics: String?) {
        guard let container else {
            return (.failed, .failed, .failed, "清理失败：持久化存储未初始化")
        }
        guard tombstonesReady else {
            return (.failed, .failed, .failed, tombstoneLoadFailed ? "清理失败：tombstone 加载失败" : "清理失败：tombstone 未就绪")
        }
        guard revision >= 0 else {
            return (.failed, .failed, .failed, "清理输入无效：revision 为负")
        }
        let context = ModelContext(container)
        var histStatus: PersistenceOpStatus = .noop
        var sessStatus: PersistenceOpStatus = .noop
        var cpStatus: PersistenceOpStatus = .noop
        do {
            let histItems = try context.fetch(FetchDescriptor<WorkPlaybackHistory>())
            let sessItems = try context.fetch(FetchDescriptor<ListeningSession>())
            let cpItems = try context.fetch(FetchDescriptor<PlaybackCheckpoint>())
            if !histItems.isEmpty {
                for item in histItems { context.delete(item) }
                histStatus = .applied
            }
            if !sessItems.isEmpty {
                for item in sessItems { context.delete(item) }
                sessStatus = .applied
            }
            if !cpItems.isEmpty {
                for item in cpItems { context.delete(item) }
                cpStatus = .applied
            }
            // 三层全局墓碑覆盖所有 revision <= revision 的逐作品与逐会话墓碑，可同事务清理。
            let globalKeys: Set<String> = ["history:global", "session:global", "checkpoint:global"]
            let existingTombstones = try context.fetch(FetchDescriptor<PrivacyTombstone>())
            for tombstone in existingTombstones where !globalKeys.contains(tombstone.key) && tombstone.revision <= revision {
                context.delete(tombstone)
            }
            try upsertTombstone(in: context, scope: "history", workID: nil, revision: revision)
            try upsertTombstone(in: context, scope: "session", workID: nil, revision: revision)
            try upsertTombstone(in: context, scope: "checkpoint", workID: nil, revision: revision)
            try context.save()
        } catch {
            context.rollback()
            return (.failed, .failed, .failed, "清理保存失败：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))")
        }
        // 清除旧的逐键门禁以允许新写入；全局墓碑继续阻止清理前的旧写入。
        deltaLatestRevision.removeAll()
        snapshotLatestRevision.removeAll()
        historyTombstoneRevision.removeAll()
        checkpointLatestRevision.removeAll()
        checkpointKeyTombstone.removeAll()
        historyWorkTombstone = historyWorkTombstone.filter { $0.value > revision }
        sessionWorkTombstone = sessionWorkTombstone.filter { $0.value > revision }
        checkpointWorkTombstone = checkpointWorkTombstone.filter { $0.value > revision }
        sessionIDTombstoneRevisions = sessionIDTombstoneRevisions.filter { $0.value > revision }
        historyGlobalTombstone = max(historyGlobalTombstone ?? 0, revision)
        sessionGlobalTombstone = max(sessionGlobalTombstone ?? 0, revision)
        checkpointGlobalTombstone = max(checkpointGlobalTombstone ?? 0, revision)
        #if canImport(SQLite3)
        Self.compactSQLiteStoreIfOnDisk(container: container)
        #endif
        return (histStatus, sessStatus, cpStatus, nil)
    }

    #if canImport(SQLite3)
    /// 全量清理提交后归并 WAL 并尝试 VACUUM 回收 SQLite 磁盘页；数据库正忙时静默跳过。
    private static func compactSQLiteStoreIfOnDisk(container: ModelContainer) {
        guard let config = container.configurations.first,
              !config.isStoredInMemoryOnly else { return }
        compactSQLiteStore(at: config.url, performVacuum: true)
    }

    private static func compactSQLiteStore(at url: URL, performVacuum: Bool = false) {
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else { return }
        var db: OpaquePointer?
        let openRC = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil)
        defer {
            if let db { sqlite3_close(db) }
        }
        guard openRC == SQLITE_OK, let db else { return }
        sqlite3_busy_timeout(db, 1000)
        guard sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil) == SQLITE_OK else { return }
        if performVacuum, sqlite3_exec(db, "VACUUM;", nil, nil, nil) == SQLITE_OK {
            _ = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
        }
    }
    #endif

    private func upsertTombstone(in context: ModelContext, scope: String, workID: Int?, revision: Int) throws {
        let key: String
        if let workID {
            key = "\(scope):work:\(workID)"
        } else {
            key = "\(scope):global"
        }
        try upsertTombstoneByKey(in: context, key: key, scope: scope, workID: workID, sessionID: nil, revision: revision)
    }

    private func upsertSessionIDTombstone(in context: ModelContext, sessionID: String, revision: Int) throws {
        let key = "session-id:session:\(sessionID)"
        try upsertTombstoneByKey(in: context, key: key, scope: "session-id", workID: nil, sessionID: sessionID, revision: revision)
    }

    private func upsertTombstoneByKey(in context: ModelContext, key: String, scope: String,
                                      workID: Int?, sessionID: String?, revision: Int) throws {
        let desc = FetchDescriptor<PrivacyTombstone>(predicate: #Predicate { $0.key == key })
        if let existing = try context.fetch(desc).first {
            existing.revision = max(existing.revision, revision)
            existing.createdAt = Date()
        } else {
            context.insert(PrivacyTombstone(scope: scope, workID: workID, revision: revision,
                                             createdAt: Date(), sessionID: sessionID))
        }
    }

    /// 写入精确断点数据。
    func applyCheckpointWrite(snapshot: PlaybackCheckpointSnapshot) async -> PersistenceOpStatus {
        guard let container else { return .failed }
        guard tombstonesReady else { return .failed }
        guard !snapshot.trackHash.isEmpty else { return .noop }
        let key = "\(snapshot.workID)|\(snapshot.trackHash)"
        if let kt = checkpointKeyTombstone[key], snapshot.revision <= kt { return .noop }
        if tombstoneBlocks(scope: "checkpoint", workID: snapshot.workID, revision: snapshot.revision) { return .noop }
        if let applied = checkpointLatestRevision[key], snapshot.revision <= applied { return .noop }
        let context = ModelContext(container)
        let now = Date()
        var desc = FetchDescriptor<PlaybackCheckpoint>(predicate: #Predicate { $0.key == key })
        desc.fetchLimit = 1
        let fetched: [PlaybackCheckpoint]
        do {
            fetched = try context.fetch(desc)
        } catch {
            return .failed
        }
        if let existing = fetched.first {
            existing.trackTitle = snapshot.trackTitle
            existing.position = snapshot.position
            existing.duration = snapshot.duration
            existing.queueIndex = snapshot.queueIndex
            existing.updatedAt = now
        } else {
            context.insert(PlaybackCheckpoint(
                key: key,
                workID: snapshot.workID,
                trackHash: snapshot.trackHash,
                trackTitle: snapshot.trackTitle,
                position: snapshot.position,
                duration: snapshot.duration,
                queueIndex: snapshot.queueIndex,
                updatedAt: now))
        }
        do {
            try context.save()
        } catch {
            return .failed
        }
        checkpointLatestRevision[key] = snapshot.revision
        checkpointKeyTombstone.removeValue(forKey: key)
        return .applied
    }

    /// 按更新时间倒序查询最近的精确断点记录（供数据备份导出）。
    func fetchRecentCheckpoints(limit: Int = 10000) async -> [PlaybackCheckpointSnapshot] {
        guard let container else { return [] }
        let context = ModelContext(container)
        var desc = FetchDescriptor<PlaybackCheckpoint>(sortBy: [.init(\.updatedAt, order: .reverse)])
        desc.fetchLimit = limit
        do {
            let list = try context.fetch(desc)
            return list.map {
                PlaybackCheckpointSnapshot(
                    workID: $0.workID,
                    trackHash: $0.trackHash,
                    trackTitle: $0.trackTitle,
                    position: $0.position,
                    duration: $0.duration,
                    queueIndex: $0.queueIndex,
                    revision: 1,
                    capturedAt: $0.updatedAt
                )
            }
        } catch {
            return []
        }
    }

    /// 全量分页导出播放断点，避免大库受 10,000 条上限截断。
    func fetchAllCheckpointsForBackup(batchSize: Int = 2000) async -> [PlaybackCheckpointSnapshot] {
        guard let container, batchSize > 0 else { return [] }
        let context = ModelContext(container)
        var offset = 0
        var all: [PlaybackCheckpointSnapshot] = []
        while true {
            var desc = FetchDescriptor<PlaybackCheckpoint>(sortBy: [.init(\.updatedAt, order: .reverse)])
            desc.fetchOffset = offset
            desc.fetchLimit = batchSize
            guard let list = try? context.fetch(desc), !list.isEmpty else { break }
            all.append(contentsOf: list.map {
                PlaybackCheckpointSnapshot(
                    workID: $0.workID,
                    trackHash: $0.trackHash,
                    trackTitle: $0.trackTitle,
                    position: $0.position,
                    duration: $0.duration,
                    queueIndex: $0.queueIndex,
                    revision: 1,
                    capturedAt: $0.updatedAt
                )
            })
            if list.count < batchSize { break }
            offset += list.count
        }
        return all
    }

    /// 清除精确断点并设置进程内逐键墓碑；比已写 revision 更旧的清理返回 noop。
    func applyCheckpointClear(workID: Int, trackHash: String, revision: Int) async -> PersistenceOpStatus {
        guard let container else { return .failed }
        guard tombstonesReady else { return .failed }
        guard !trackHash.isEmpty else { return .noop }
        let key = "\(workID)|\(trackHash)"
        if let applied = checkpointLatestRevision[key], applied > revision { return .noop }
        let context = ModelContext(container)
        let desc = FetchDescriptor<PlaybackCheckpoint>(predicate: #Predicate { $0.key == key })
        guard let items = try? context.fetch(desc) else { return .failed }
        for item in items { context.delete(item) }
        do {
            try context.save()
        } catch {
            return .failed
        }
        checkpointKeyTombstone[key] = max(checkpointKeyTombstone[key] ?? 0, revision)
        checkpointLatestRevision[key] = max(checkpointLatestRevision[key] ?? 0, revision)
        return .applied
    }

    // MARK: - 辅助

    // queueCount 为零表示队列总数未知，此时不要求索引小于总数。
    private func isQueueValid(queueIndex: Int, queueCount: Int) -> Bool {
        guard queueIndex >= 0, queueCount >= 0 else { return false }
        return queueCount == 0 || queueIndex < queueCount
    }

    private func save(_ context: ModelContext) -> Bool {
        do {
            try context.save()
            return true
        } catch {
            return false
        }
    }

    // MARK: - 会话删除与元数据回填

    /// 同事务删除会话、记录墓碑并重算历史，保留断点；目标不存在时返回 noop。
    /// 当前活跃会话由协调器保护，存储层允许删除尚未标记关闭的遗留会话。
    func deleteListeningSession(sessionID: String, revision: Int) async -> (status: PersistenceOpStatus, workID: Int?, diagnostics: String?) {
        let result = await deleteListeningSessions(sessionIDs: [sessionID], revision: revision)
        return (result.status, result.workIDs.first, result.diagnostics)
    }

    /// 先验证完整目标集合，再在一次保存中提交删除、墓碑和各作品历史重算。
    /// 全部目标已不存在时可幂等重试；部分缺失必须刷新列表后重试，不能悄悄半删。
    func deleteListeningSessions(sessionIDs: [String], revision: Int) async -> (status: PersistenceOpStatus, workIDs: [Int], diagnostics: String?) {
        guard let container else { return (.failed, [], "删除失败：持久化存储未初始化") }
        guard tombstonesReady else {
            return (.failed, [], tombstoneLoadFailed ? "删除失败：tombstone 加载失败" : "删除失败：tombstone 未就绪")
        }
        guard revision >= 0, sessionIDs.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            return (.failed, [], "删除输入无效：sessionID 为空或 revision 为负")
        }
        let uniqueIDs = Array(Set(sessionIDs)).sorted()
        guard !uniqueIDs.isEmpty else { return (.noop, [], nil) }
        let context = ModelContext(container)
        context.autosaveEnabled = false
        do {
            var sessions: [ListeningSession] = []
            for sessionID in uniqueIDs {
                var descriptor = FetchDescriptor<ListeningSession>(
                    predicate: #Predicate { $0.sessionID == sessionID })
                descriptor.fetchLimit = 1
                if let session = try context.fetch(descriptor).first {
                    sessions.append(session)
                }
            }
            guard !sessions.isEmpty else { return (.noop, [], "所选收听记录已不存在") }
            guard sessions.count == uniqueIDs.count else {
                return (.failed, [], "收听记录已发生变化，本次未删除任何记录，请刷新后重试")
            }
            if uniqueIDs.contains(where: { sessionIDTombstoneBlocks(sessionID: $0, revision: revision) }) {
                return (.noop, [], "删除请求已过期，本次未删除任何记录")
            }
            let workIDs = Array(Set(sessions.map(\.workID))).sorted()
            for session in sessions {
                let sessionID = session.sessionID
                context.delete(session)
                try upsertSessionIDTombstone(in: context, sessionID: sessionID, revision: revision)
            }
            let now = Date()
            for workID in workIDs {
                try recomputeHistoryInContext(in: context, workID: workID, now: now)
            }
            try context.save()
            for sessionID in uniqueIDs {
                sessionIDTombstoneRevisions[sessionID] = max(sessionIDTombstoneRevisions[sessionID] ?? 0, revision)
            }
            return (.applied, workIDs, nil)
        } catch {
            context.rollback()
            return (.failed, [], "删除保存失败：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))")
        }
    }

    // 用剩余会话重算历史；无剩余会话则删历史，保留断点。
    // completed 汇总任一完成会话，不能仅取最近会话的状态。
    private func recomputeHistoryInContext(in context: ModelContext, workID: Int, now: Date) throws {
        let sessDesc = FetchDescriptor<ListeningSession>(
            predicate: #Predicate { $0.workID == workID })
        let remaining = try context.fetch(sessDesc)
        let histDesc = FetchDescriptor<WorkPlaybackHistory>(
            predicate: #Predicate { $0.workID == workID })
        let histItems = try context.fetch(histDesc)
        if remaining.isEmpty {
            for h in histItems { context.delete(h) }
            return
        }
        guard let mostRecent = remaining.max(by: { $0.lastActiveAt < $1.lastActiveAt }) else {
            for h in histItems { context.delete(h) }
            return
        }
        // 选最新且匹配剩余会话的断点；最新断点若属于被删轨道，应继续查找较旧的匹配项。
        let remainingHashes = Set(remaining.compactMap { $0.trackHash })
        var cpDesc = FetchDescriptor<PlaybackCheckpoint>(
            predicate: #Predicate { $0.workID == workID },
            sortBy: [.init(\.updatedAt, order: .reverse)])
        let allCheckpoints = try context.fetch(cpDesc)
        let cpUsable: PlaybackCheckpoint? = allCheckpoints.first { cp in
            let h = cp.trackHash.isEmpty ? nil : cp.trackHash
            guard let h = h else { return false }
            return remainingHashes.contains(h)
        }

        let totalSeconds = remaining.reduce(0.0) { acc, s in
            let v = s.listenSeconds
            if v.isFinite && v > 0 { return acc + v }
            return acc
        }
        let playCount = remaining.count
        let lastPlayedAt = mostRecent.lastActiveAt
        let anyCompleted = remaining.contains { $0.completed }
        if let h = histItems.first {
            let originalTrackHash = h.lastTrackHash
            h.totalListenSeconds = totalSeconds
            h.playCount = playCount
            h.lastPlayedAt = lastPlayedAt
            h.workTitle = mostRecent.workTitle
            h.circleName = mostRecent.circleName
            h.sourceID = mostRecent.sourceID
            h.completed = anyCompleted
            if let cp = cpUsable {
                h.lastTrackHash = cp.trackHash.isEmpty ? nil : cp.trackHash
                h.lastTrackTitle = cp.trackTitle
                h.lastPosition = cp.position
                h.lastDuration = cp.duration
                h.queueIndex = cp.queueIndex
                // queueCount 无来源，保留原值
            } else {
                h.lastTrackHash = mostRecent.trackHash
                h.lastTrackTitle = mostRecent.trackTitle
                // 没有匹配断点时不能沿用被删轨道的位置。
                h.lastPosition = 0
                h.lastDuration = 0
            }
            h.updatedAt = now
        } else {
            if let cp = cpUsable {
                let h = WorkPlaybackHistory(
                    workID: workID,
                    totalListenSeconds: totalSeconds,
                    playCount: playCount,
                    lastTrackHash: cp.trackHash.isEmpty ? nil : cp.trackHash,
                    lastTrackTitle: cp.trackTitle,
                    lastPosition: cp.position,
                    lastDuration: cp.duration,
                    lastPlayedAt: lastPlayedAt,
                    workTitle: mostRecent.workTitle,
                    circleName: mostRecent.circleName,
                    sourceID: mostRecent.sourceID,
                    queueIndex: cp.queueIndex,
                    queueCount: 0,
                    completed: anyCompleted,
                    createdAt: now,
                    updatedAt: now)
                context.insert(h)
            } else {
                let h = WorkPlaybackHistory(
                    workID: workID,
                    totalListenSeconds: totalSeconds,
                    playCount: playCount,
                    lastTrackHash: mostRecent.trackHash,
                    lastTrackTitle: mostRecent.trackTitle,
                    lastPosition: 0,
                    lastDuration: 0,
                    lastPlayedAt: lastPlayedAt,
                    workTitle: mostRecent.workTitle,
                    circleName: mostRecent.circleName,
                    sourceID: mostRecent.sourceID,
                    queueIndex: 0,
                    queueCount: 0,
                    completed: anyCompleted,
                    createdAt: now,
                    updatedAt: now)
                context.insert(h)
            }
        }
    }

    /// 仅用非空值补全历史与会话的空字段；已有内容不覆盖，封面只写入会话。
    /// 实际变更并保存才返回 applied，无变化返回 noop。
    func backfillWorkMetadata(workID: Int, workTitle: String?, circleName: String?,
                              sourceID: String?, artworkURL: String?) async -> PersistenceOpStatus {
        guard let container else { return .failed }
        guard tombstonesReady else { return .failed }
        let context = ModelContext(container)
        var changed = false
        let now = Date()
        do {
            let histDesc = FetchDescriptor<WorkPlaybackHistory>(
                predicate: #Predicate { $0.workID == workID })
            for h in try context.fetch(histDesc) {
                var hChanged = false
                if let wt = workTitle, !wt.isEmpty, h.workTitle.isEmpty { h.workTitle = wt; hChanged = true }
                if let cn = circleName, !cn.isEmpty, h.circleName.isEmpty { h.circleName = cn; hChanged = true }
                if let sid = sourceID, !sid.isEmpty, h.sourceID.isEmpty { h.sourceID = sid; hChanged = true }
                if hChanged { h.updatedAt = now; changed = true }
            }
            let sessDesc = FetchDescriptor<ListeningSession>(
                predicate: #Predicate { $0.workID == workID })
            for s in try context.fetch(sessDesc) {
                var sChanged = false
                if let wt = workTitle, !wt.isEmpty, s.workTitle.isEmpty { s.workTitle = wt; sChanged = true }
                if let cn = circleName, !cn.isEmpty, s.circleName.isEmpty { s.circleName = cn; sChanged = true }
                if let sid = sourceID, !sid.isEmpty, s.sourceID.isEmpty { s.sourceID = sid; sChanged = true }
                if let art = artworkURL, !art.isEmpty, s.artworkURL.isEmpty { s.artworkURL = art; sChanged = true }
                if sChanged { s.updatedAt = now; changed = true }
            }
            if !changed { return .noop }
            try context.save()
        } catch {
            context.rollback()
            return .failed
        }
        return .applied
    }
}

// MARK: - 复合写入操作与结果

/// 区分实际生效、正常跳过和失败；需要确认状态转换时不能只判断是否非 failed。
public enum PersistenceOpStatus: Sendable, Equatable {
    /// 操作实际生效；复合操作内部仍须等待外层事务提交。
    case applied
    /// 过期、重复或无目标等正常跳过；不表示本次发生写入。
    case noop
    /// 输入、查询或保存失败。
    case failed
}

/// 在同一事务提交历史、会话与可选断点操作；生命周期断点写入由协调器另行调用同一存储。
struct CompoundPersistenceOperation: Sendable, Equatable {
    enum HistoryOp: Sendable, Equatable {
        case delta(workID: Int, deltaSeconds: Double, deltaPlays: Int, track: PlaybackTrackRef, revision: Int, at: Date)
        case snapshot(workID: Int, snapshot: PlaybackHistorySnapshot, revision: Int, at: Date)
        /// 增量和快照共用 revision，在同一事务中结算。
        case deltaAndSnapshot(workID: Int, deltaSeconds: Double, deltaPlays: Int, track: PlaybackTrackRef, snapshot: PlaybackHistorySnapshot, revision: Int, at: Date)
        case clear(workID: Int, revision: Int, at: Date)
        case none
    }
    enum SessionOp: Sendable, Equatable {
        indirect case batch([SessionOp])
        case start(workID: Int, track: PlaybackTrackRef, sessionID: String, startedAt: Date, statisticalDay: String, initialTrackCount: Int, revision: Int)
        case tick(sessionID: String, deltaSeconds: Double, revision: Int, at: Date)
        /// 结算末段后关闭；closeRevision 必须大于 tickRevision 才能通过更新后的会话门禁。
        case tickAndClose(sessionID: String, deltaSeconds: Double, tickRevision: Int, closeRevision: Int, endedAt: Date, completed: Bool?)
        case close(sessionID: String, endedAt: Date, revision: Int, completed: Bool?)
        case none
    }
    enum CheckpointOp: Sendable, Equatable {
        case write(PlaybackCheckpointSnapshot)
        case clear(workID: Int, trackHash: String, revision: Int)
        case none

        static func == (lhs: CheckpointOp, rhs: CheckpointOp) -> Bool {
            switch (lhs, rhs) {
            case (.none, .none):
                return true
            case let (.write(a), .write(b)):
                return a.workID == b.workID &&
                    a.trackHash == b.trackHash &&
                    a.trackTitle == b.trackTitle &&
                    a.position == b.position &&
                    a.duration == b.duration &&
                    a.queueIndex == b.queueIndex &&
                    a.revision == b.revision &&
                    a.capturedAt == b.capturedAt
            case let (.clear(w1, h1, r1), .clear(w2, h2, r2)):
                return w1 == w2 && h1 == h2 && r1 == r2
            default:
                return false
            }
        }
    }
    let history: HistoryOp
    let session: SessionOp
    let checkpoint: CheckpointOp

    init(history: HistoryOp = .none,
         session: SessionOp = .none,
         checkpoint: CheckpointOp = .none) {
        self.history = history
        self.session = session
        self.checkpoint = checkpoint
    }
}

/// 历史、会话与可选断点事务的状态；布尔属性将 noop 视为无错误，精确状态判断须使用 Status 字段。
struct PersistenceWriteOutcome: Sendable, Equatable {
    let historyStatus: PersistenceOpStatus
    let sessionStatus: PersistenceOpStatus
    let checkpointStatus: PersistenceOpStatus
    let diagnostics: String?

    init(historyStatus: PersistenceOpStatus,
         sessionStatus: PersistenceOpStatus,
         checkpointStatus: PersistenceOpStatus = .noop,
         diagnostics: String?) {
        self.historyStatus = historyStatus
        self.sessionStatus = sessionStatus
        self.checkpointStatus = checkpointStatus
        self.diagnostics = diagnostics
    }

    var historyApplied: Bool { historyStatus != .failed }
    var sessionApplied: Bool { sessionStatus != .failed }
    var checkpointApplied: Bool { checkpointStatus != .failed }
    /// 历史与会话均无错误，包含 noop；不含断点状态以保持既有契约兼容。
    var isFullySuccessful: Bool { historyStatus != .failed && sessionStatus != .failed }
}

// MARK: - 查询错误

/// 区分存储不可用、查询失败与成功的空结果。
enum PlaybackPersistenceError: Sendable, Equatable, Error {
    case unavailable
    case fetchFailed(String)
}

// MARK: - 环境键

private struct PlaybackPersistenceStoreKey: EnvironmentKey {
    static let defaultValue: PlaybackPersistenceStore? = nil
}

extension EnvironmentValues {
    /// 统一播放持久化 Store 注入。nil 表示未注入（UI 应隐藏历史/继续收听）。
    var playbackPersistenceStore: PlaybackPersistenceStore? {
        get { self[PlaybackPersistenceStoreKey.self] }
        set { self[PlaybackPersistenceStoreKey.self] = newValue }
    }
}
