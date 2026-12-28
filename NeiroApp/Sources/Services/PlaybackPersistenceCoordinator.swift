import Foundation

/// Coordinates playback events with history, sessions, and checkpoints (tick checkpoints share the transaction; lifecycle ones stay separate).
/// Listening duration uses monotonic uptime, while wall time determines persisted dates and statistical days.
actor PlaybackPersistenceCoordinator {

    // MARK: - Dependencies

    private let store: PlaybackPersistenceStore
    private let checkpointStore: PlaybackCheckpointStore?
    private let statisticsDayPolicy: StatisticsDayPolicy
    private let splitPolicy: SessionSplitPolicy

    // MARK: - State

    private enum State: Sendable, Equatable {
        case idle
        case active(workID: Int, sessionID: String?, trackID: String, trackHash: String?, statisticalDay: String, persistsSession: Bool)
    }
    private var state: State = .idle

    /// Latest accepted playback generation; older events are discarded.
    private var currentGeneration: Int = 0
    /// Monotonic uptime at the last successful settlement.
    private var monotonicBaselineMs: Int64 = 0
    /// Wall-clock time of the previous event, used for silence and split policies.
    private var lastEventWallDate: Date?
    private var lastEventUptimeMs: Int64?
    private var sessionRevisionCounter: Int = 0
    private var revisionAllocator: PersistentRevisionAllocator?
    private var historyRevisionCounter: Int = 0

    /// Creates a coordinator with a persistent revision allocator shared by history, sessions, and checkpoints.
    /// The checkpointStore argument is retained by the initializer; checkpoint writes use store directly.
    init(store: PlaybackPersistenceStore,
         checkpointStore: PlaybackCheckpointStore? = nil,
         statisticsDayPolicy: StatisticsDayPolicy = .init(),
         splitPolicy: SessionSplitPolicy = .init(),
         revisionAllocator: PersistentRevisionAllocator,
         initialSessionRevision: Int) {
        self.store = store
        self.checkpointStore = checkpointStore
        self.statisticsDayPolicy = statisticsDayPolicy
        self.splitPolicy = splitPolicy
        self.revisionAllocator = revisionAllocator
        self.historyRevisionCounter = 0
        self.sessionRevisionCounter = initialSessionRevision
    }

    /// Creates a coordinator with process-local revision counters for tests; ordering does not survive relaunch.
    init(store: PlaybackPersistenceStore,
         checkpointStore: PlaybackCheckpointStore? = nil,
         statisticsDayPolicy: StatisticsDayPolicy = .init(),
         splitPolicy: SessionSplitPolicy = .init(),
         initialHistoryRevision: Int = 0,
         initialSessionRevision: Int = 0) {
        self.store = store
        self.checkpointStore = checkpointStore
        self.statisticsDayPolicy = statisticsDayPolicy
        self.splitPolicy = splitPolicy
        self.revisionAllocator = nil
        self.historyRevisionCounter = initialHistoryRevision
        self.sessionRevisionCounter = initialSessionRevision
    }

    func fetchHistory(workID: Int) async -> WorkPlaybackHistoryRecord? {
        await store.fetchHistory(workID: workID)
    }

    var currentSessionID: String? {
        if case let .active(_, sessionID, _, _, _, _) = state { return sessionID }
        return nil
    }

    var isActive: Bool {
        if case .active = state { return true }
        return false
    }

    // MARK: - Event entry point

    /// Applies a playback event and reports history, session, and checkpoint outcomes independently.
    func apply(_ event: PlaybackCoordinatorEvent) async -> CoordinatorApplyOutcome {
        let s = event.snapshot

        if s.generation < currentGeneration {
            return CoordinatorApplyOutcome(
                historyApplied: true,
                sessionApplied: true,
                checkpointApplied: nil,
                diagnostics: "迟到事件丢弃：generation=\(s.generation) < current=\(currentGeneration)",
                dropped: true)
        }
        currentGeneration = max(currentGeneration, s.generation)

        switch event {
        case .prepared:
            return await handlePrepared(s)
        case .started:
            return await handleStarted(s)
        case .tick:
            if let failure = await splitStatisticalDayIfNeeded(s) { return failure }
            return await handleTick(s)
        case .seekCommitted:
            return await handleSeekCommitted(s)
        case .paused:
            if let failure = await splitStatisticalDayIfNeeded(s) { return failure }
            return await handlePaused(s)
        case .stopped:
            if let failure = await splitStatisticalDayIfNeeded(s) { return failure }
            return await handleStopped(s)
        case .trackWillChange:
            if let failure = await splitStatisticalDayIfNeeded(s) { return failure }
            return await handleTrackWillChange(s)
        case .trackEnded:
            if let failure = await splitStatisticalDayIfNeeded(s) { return failure }
            return await handleTrackEnded(s)
        case .background, .interruption, .routeChange:
            if let failure = await splitStatisticalDayIfNeeded(s) { return failure }
            return await handleFlush(s)
        }
    }

    // MARK: - Event handling

    private func handlePrepared(_ s: PlaybackPlayerSnapshot) async -> CoordinatorApplyOutcome {
        if case .idle = state {
            lastEventWallDate = s.wallDate
            lastEventUptimeMs = s.monotonicUptimeMs
        }
        return CoordinatorApplyOutcome(historyApplied: true,
                                       sessionApplied: true,
                                       checkpointApplied: nil,
                                       diagnostics: nil,
                                       dropped: false)
    }

    private func handleStarted(_ s: PlaybackPlayerSnapshot) async -> CoordinatorApplyOutcome {
        let currentStatDay = statisticalDayString(for: s.wallDate)

        let needSplit: Bool
        if case let .active(workID, _, trackID, trackHash, prevStatDay, prevPersistsSession) = state {
            let policySplit = splitPolicy.shouldSplit(
                previousWorkID: workID,
                currentWorkID: s.workID,
                previousStatisticalDay: prevStatDay,
                currentStatisticalDay: currentStatDay,
                lastEventAt: lastEventWallDate,
                currentAt: s.wallDate)
            let trackChanged = !isSameIdentity(s, stateWorkID: workID, stateTrackID: trackID, stateTrackHash: trackHash)
            needSplit = policySplit || prevPersistsSession != s.persistsSession || trackChanged
        } else {
            needSplit = true
        }

        // Keep the timing baseline on duplicate starts so elapsed playback is not lost.
        if case .active = state, !needSplit {
            let writeRev = nextWriteRevision()
            let cpApplied = await flushCheckpoint(s, revision: writeRev)
            return CoordinatorApplyOutcome(historyApplied: true,
                                           sessionApplied: true,
                                           checkpointApplied: cpApplied,
                                           diagnostics: nil,
                                           dropped: false)
        }

        var msgs: [String] = []
        var historyOK = true

        var sessionOperations: [CompoundPersistenceOperation.SessionOp] = []
        if case let .active(_, oldSessionID, _, _, _, _) = state, let oldSessionID {
            sessionOperations.append(.close(sessionID: oldSessionID, endedAt: s.wallDate,
                                             revision: nextSessionRevision(), completed: nil))
        }

        let writeRev = nextWriteRevision()
        let track = makeTrackRef(from: s)
        let newSessionID: String?
        let historyOp: CompoundPersistenceOperation.HistoryOp
        if s.persistsSession {
            let createdSessionID = UUID().uuidString
            newSessionID = createdSessionID
            let startRev = nextSessionRevision()
            sessionOperations.append(.start(workID: s.workID, track: track, sessionID: createdSessionID,
                startedAt: s.wallDate, statisticalDay: currentStatDay, initialTrackCount: 1, revision: startRev))
            historyOp = s.persistsHistory
                ? .delta(workID: s.workID, deltaSeconds: 0, deltaPlays: 1,
                         track: track, revision: writeRev, at: s.wallDate)
                : .none
        } else {
            newSessionID = nil
            historyOp = s.persistsHistory
                ? .snapshot(workID: s.workID,
                            snapshot: makeHistorySnapshot(from: s, completed: false),
                            revision: writeRev,
                            at: s.wallDate)
                : .none
        }
        let sessionBatch: CompoundPersistenceOperation.SessionOp
        if sessionOperations.isEmpty {
            sessionBatch = .none
        } else if sessionOperations.count == 1 {
            sessionBatch = sessionOperations[0]
        } else {
            sessionBatch = .batch(sessionOperations)
        }
        let startOp = CompoundPersistenceOperation(
            history: historyOp,
            session: sessionBatch)
        let r2 = await store.applyCompound(startOp)
        if r2.historyStatus == .failed {
            historyOK = false
            if let d = r2.diagnostics { msgs.append(d) }
        }

        let cpApplied = await flushCheckpoint(s, revision: writeRev)

        // Advance the in-memory session only after the store confirms that the start was applied.
        let sessionOK: Bool
        if s.persistsSession || !sessionOperations.isEmpty {
            sessionOK = r2.sessionStatus == .applied
            if !sessionOK, r2.sessionStatus == .failed, let d = r2.diagnostics { msgs.append(d) }
        } else {
            sessionOK = true
        }
        if sessionOK {
            state = .active(workID: s.workID,
                            sessionID: newSessionID,
                            trackID: s.trackID,
                            trackHash: s.trackHash,
                            statisticalDay: currentStatDay,
                            persistsSession: s.persistsSession)
            monotonicBaselineMs = s.monotonicUptimeMs
            lastEventWallDate = s.wallDate
            lastEventUptimeMs = s.monotonicUptimeMs
        }

        return CoordinatorApplyOutcome(historyApplied: historyOK,
                                       sessionApplied: sessionOK,
                                       checkpointApplied: cpApplied,
                                       diagnostics: msgs.isEmpty ? nil : msgs.joined(separator: "；"),
                                       dropped: false)
    }

    /// Settles elapsed time and splits sessions at statistical-day boundaries in one transaction.
    private func splitStatisticalDayIfNeeded(_ s: PlaybackPlayerSnapshot) async -> CoordinatorApplyOutcome? {
        guard s.isActuallyPlaying,
              case let .active(workID, initialID?, trackID, trackHash, oldDay, true) = state,
              isSameIdentity(s, stateWorkID: workID, stateTrackID: trackID, stateTrackHash: trackHash),
              oldDay != statisticalDayString(for: s.wallDate) else { return nil }
        let start = lastEventWallDate ?? s.wallDate
        // Ignore reversed wall-clock boundaries; monotonic ticks remain the source of elapsed time.
        guard s.wallDate >= start else { return nil }
        let elapsed = settlePendingDelta(s)
        let wallDuration = s.wallDate.timeIntervalSince(start)
        let track = makeTrackRef(from: s)
        var operations: [CompoundPersistenceOperation.SessionOp] = []
        var sessionID = initialID
        var day = oldDay
        var cursor = start
        var allocated: Double = 0
        var splitCount = 0

        while day != statisticalDayString(for: s.wallDate) {
            guard splitCount < 366 else {
                return CoordinatorApplyOutcome(historyApplied: false, sessionApplied: false,
                    checkpointApplied: nil, diagnostics: "统计日跨度异常，未提交跨日结算", dropped: false)
            }
            let boundary: Date
            if statisticalDayString(for: cursor) != day {
                // Resume from a new boundary so paused time is not attributed to the previous day.
                boundary = cursor
            } else {
                var components = DateComponents()
                components.hour = statisticsDayPolicy.dayBoundaryHour
                components.minute = 0
                components.second = 0
                guard let next = statisticsDayPolicy.calendar.nextDate(after: cursor,
                    matching: components, matchingPolicy: .nextTime, repeatedTimePolicy: .first),
                    next <= s.wallDate else {
                    return CoordinatorApplyOutcome(historyApplied: false, sessionApplied: false,
                        checkpointApplied: nil, diagnostics: "无法计算统计日边界，未提交结算", dropped: false)
                }
                boundary = next
            }
            let fraction = wallDuration > 0 ? boundary.timeIntervalSince(cursor) / wallDuration : 0
            let seconds = min(max(0, elapsed * fraction), max(0, elapsed - allocated))
            operations.append(.tickAndClose(sessionID: sessionID, deltaSeconds: seconds,
                tickRevision: nextSessionRevision(), closeRevision: nextSessionRevision(),
                endedAt: boundary, completed: nil))
            allocated += seconds
            sessionID = UUID().uuidString
            day = statisticalDayString(for: boundary)
            operations.append(.start(workID: workID, track: track, sessionID: sessionID,
                startedAt: boundary, statisticalDay: day, initialTrackCount: 1,
                revision: nextSessionRevision()))
            cursor = boundary
            splitCount += 1
        }
        operations.append(.tick(sessionID: sessionID, deltaSeconds: max(0, elapsed - allocated),
                                 revision: nextSessionRevision(), at: s.wallDate))
        let writeRevision = nextWriteRevision()
        let splitHistoryOp: CompoundPersistenceOperation.HistoryOp = s.persistsHistory
            ? .delta(workID: workID, deltaSeconds: elapsed, deltaPlays: 0, track: track,
                     revision: writeRevision, at: s.wallDate)
            : .none
        let result = await store.applyCompound(.init(
            history: splitHistoryOp,
            session: .batch(operations)))
        guard (!s.persistsHistory || result.historyStatus == .applied), result.sessionStatus == .applied else {
            return CoordinatorApplyOutcome(historyApplied: result.historyApplied,
                sessionApplied: false, checkpointApplied: nil,
                diagnostics: result.diagnostics ?? "跨日结算未提交", dropped: false)
        }
        state = .active(workID: workID, sessionID: sessionID, trackID: trackID,
                        trackHash: trackHash, statisticalDay: day, persistsSession: true)
        monotonicBaselineMs = s.monotonicUptimeMs
        lastEventWallDate = s.wallDate
        lastEventUptimeMs = s.monotonicUptimeMs
        return nil
    }

    private func handleTick(_ s: PlaybackPlayerSnapshot) async -> CoordinatorApplyOutcome {
        guard case let .active(workID, sessionID, trackID, trackHash, _, persistsSession) = state else {
            lastEventWallDate = s.wallDate
            lastEventUptimeMs = s.monotonicUptimeMs
            return CoordinatorApplyOutcome(historyApplied: true,
                                           sessionApplied: true,
                                           checkpointApplied: nil,
                                           diagnostics: "tick 在 idle 状态忽略",
                                           dropped: false)
        }

        let deltaMs: Int64
        if persistsSession && s.isActuallyPlaying && isSameIdentity(s, stateWorkID: workID, stateTrackID: trackID, stateTrackHash: trackHash) {
            deltaMs = max(0, s.monotonicUptimeMs - monotonicBaselineMs)
        } else {
            deltaMs = 0
        }
        let deltaSeconds = Double(deltaMs) / 1000.0

        let track = makeTrackRef(from: s)
        let writeRev = nextWriteRevision()
        let hasTrackHash = !(s.trackHash ?? "").isEmpty
        let checkpointOp: CompoundPersistenceOperation.CheckpointOp = (s.persistsHistory && hasTrackHash)
            ? .write(makeCheckpointSnapshot(from: s, revision: writeRev))
            : .none
        let historyOp: CompoundPersistenceOperation.HistoryOp
        let sessionOp: CompoundPersistenceOperation.SessionOp
        if persistsSession, let sessionID {
            let sessionRev = nextSessionRevision()
            historyOp = s.persistsHistory
                ? .delta(workID: workID,
                         deltaSeconds: deltaSeconds,
                         deltaPlays: 0,
                         track: track,
                         revision: writeRev,
                         at: s.wallDate)
                : .none
            sessionOp = .tick(sessionID: sessionID,
                              deltaSeconds: deltaSeconds,
                              revision: sessionRev,
                              at: s.wallDate)
        } else {
            historyOp = s.persistsHistory
                ? .snapshot(workID: workID,
                            snapshot: makeHistorySnapshot(from: s, completed: false),
                            revision: writeRev,
                            at: s.wallDate)
                : .none
            sessionOp = .none
        }
        let op = CompoundPersistenceOperation(
            history: historyOp,
            session: sessionOp,
            checkpoint: checkpointOp)
        let r = await store.applyCompound(op)
        let cpApplied: Bool? = (s.persistsHistory && hasTrackHash) ? (r.checkpointStatus != .failed) : nil

        // Preserve the baseline after failure so the uncommitted interval can be retried.
        if r.historyStatus != .failed && r.sessionStatus != .failed {
            monotonicBaselineMs = s.monotonicUptimeMs
            lastEventWallDate = s.wallDate
            lastEventUptimeMs = s.monotonicUptimeMs
        }

        return CoordinatorApplyOutcome(historyApplied: r.historyStatus != .failed,
                                       sessionApplied: r.sessionStatus != .failed,
                                       checkpointApplied: cpApplied,
                                       diagnostics: r.diagnostics,
                                       dropped: false)
    }

    /// Persists the post-seek snapshot and resets the baseline without counting seek time.
    /// The caller settles playback before seeking; this event deliberately does not settle it again.
    private func handleSeekCommitted(_ s: PlaybackPlayerSnapshot) async -> CoordinatorApplyOutcome {
        guard case .active = state else {
            lastEventWallDate = s.wallDate
            lastEventUptimeMs = s.monotonicUptimeMs
            return CoordinatorApplyOutcome(historyApplied: true,
                                           sessionApplied: true,
                                           checkpointApplied: nil,
                                           diagnostics: "seekCommitted 在 idle 状态忽略",
                                           dropped: false)
        }
        let snap = makeHistorySnapshot(from: s)
        let writeRev = nextWriteRevision()
        let op = CompoundPersistenceOperation(
            history: s.persistsHistory
                ? .snapshot(workID: s.workID,
                            snapshot: snap,
                            revision: writeRev,
                            at: s.wallDate)
                : .none,
            session: .none)
        let r = await store.applyCompound(op)
        let cpApplied = await flushCheckpoint(s, revision: writeRev)
        monotonicBaselineMs = s.monotonicUptimeMs
        lastEventWallDate = s.wallDate
        lastEventUptimeMs = s.monotonicUptimeMs
        return CoordinatorApplyOutcome(historyApplied: r.historyStatus != .failed,
                                       sessionApplied: true,
                                       checkpointApplied: cpApplied,
                                       diagnostics: r.diagnostics,
                                       dropped: false)
    }

    /// Settles the final playing interval and persists a snapshot without closing the session.
    private func handlePaused(_ s: PlaybackPlayerSnapshot) async -> CoordinatorApplyOutcome {
        guard case .active = state else {
            lastEventWallDate = s.wallDate
            lastEventUptimeMs = s.monotonicUptimeMs
            return CoordinatorApplyOutcome(historyApplied: true,
                                           sessionApplied: true,
                                           checkpointApplied: nil,
                                           diagnostics: "paused 在 idle 状态忽略",
                                           dropped: false)
        }
        return await flushAndPersist(s, closeSession: false, completed: nil)
    }

    private func handleStopped(_ s: PlaybackPlayerSnapshot) async -> CoordinatorApplyOutcome {
        guard case .active = state else {
            lastEventWallDate = s.wallDate
            lastEventUptimeMs = s.monotonicUptimeMs
            return CoordinatorApplyOutcome(historyApplied: true,
                                           sessionApplied: true,
                                           checkpointApplied: nil,
                                           diagnostics: "stopped 在 idle 状态忽略",
                                           dropped: false)
        }
        return await flushAndPersist(s, closeSession: true, completed: nil)
    }

    private func handleTrackWillChange(_ s: PlaybackPlayerSnapshot) async -> CoordinatorApplyOutcome {
        guard case .active = state else {
            lastEventWallDate = s.wallDate
            lastEventUptimeMs = s.monotonicUptimeMs
            return CoordinatorApplyOutcome(historyApplied: true,
                                           sessionApplied: true,
                                           checkpointApplied: nil,
                                           diagnostics: "trackWillChange 在 idle 状态忽略",
                                           dropped: false)
        }
        return await flushAndPersist(s, closeSession: true, completed: nil)
    }

    /// Marks the track complete, settles its final interval, closes the session, and clears its checkpoint.
    private func handleTrackEnded(_ s: PlaybackPlayerSnapshot) async -> CoordinatorApplyOutcome {
        guard case let .active(workID, _, trackID, trackHash, _, _) = state else {
            lastEventWallDate = s.wallDate
            lastEventUptimeMs = s.monotonicUptimeMs
            return CoordinatorApplyOutcome(historyApplied: true,
                                           sessionApplied: true,
                                           checkpointApplied: nil,
                                           diagnostics: "trackEnded 在 idle 状态忽略",
                                           dropped: false)
        }
        guard isSameIdentity(s, stateWorkID: workID, stateTrackID: trackID, stateTrackHash: trackHash) else {
            return CoordinatorApplyOutcome(historyApplied: true,
                                           sessionApplied: true,
                                           checkpointApplied: nil,
                                           diagnostics: "trackEnded 与当前活跃曲目身份不匹配，已忽略",
                                           dropped: false)
        }
        return await flushAndPersist(s, closeSession: true, completed: true)
    }

    private func handleFlush(_ s: PlaybackPlayerSnapshot) async -> CoordinatorApplyOutcome {
        guard case .active = state else {
            lastEventWallDate = s.wallDate
            lastEventUptimeMs = s.monotonicUptimeMs
            return CoordinatorApplyOutcome(historyApplied: true,
                                           sessionApplied: true,
                                           checkpointApplied: nil,
                                           diagnostics: nil,
                                           dropped: false)
        }
        return await flushAndPersist(s, closeSession: false, completed: nil)
    }

    // MARK: - Persistence flush

    // Settle history and sessions together; only an applied close may end the in-memory session.
    // Checkpoints are written separately, so their failure cannot roll back the completed transaction.
    private func flushAndPersist(_ s: PlaybackPlayerSnapshot,
                                 closeSession: Bool,
                                 completed: Bool?) async -> CoordinatorApplyOutcome {
        let delta = settlePendingDelta(s)
        let snap = makeHistorySnapshot(from: s, completed: completed ?? false)
        let writeRev = nextWriteRevision()
        let track = makeTrackRef(from: s)

        let closingSessionID: String?
        let persistsSessionInState: Bool
        let sessionOp: CompoundPersistenceOperation.SessionOp
        if case let .active(_, maybeSessionID, _, _, _, persistsSession) = state {
            persistsSessionInState = persistsSession
            if let sessionID = maybeSessionID, persistsSession {
                closingSessionID = sessionID
                if closeSession {
                    let tickRev = nextSessionRevision()
                    let closeRev = nextSessionRevision()
                    sessionOp = .tickAndClose(sessionID: sessionID,
                                              deltaSeconds: delta,
                                              tickRevision: tickRev,
                                              closeRevision: closeRev,
                                              endedAt: s.wallDate,
                                              completed: completed)
                } else {
                    let tickRev = nextSessionRevision()
                    sessionOp = .tick(sessionID: sessionID,
                                      deltaSeconds: delta,
                                      revision: tickRev,
                                      at: s.wallDate)
                }
            } else {
                closingSessionID = nil
                sessionOp = .none
            }
        } else {
            closingSessionID = nil
            persistsSessionInState = false
            sessionOp = .none
        }

        let historyOp: CompoundPersistenceOperation.HistoryOp
        if !s.persistsHistory {
            historyOp = .none
        } else if persistsSessionInState, delta > 0 {
            historyOp = .deltaAndSnapshot(workID: s.workID,
                                           deltaSeconds: delta,
                                           deltaPlays: 0,
                                           track: track,
                                           snapshot: snap,
                                           revision: writeRev,
                                           at: s.wallDate)
        } else {
            historyOp = .snapshot(workID: s.workID,
                                  snapshot: snap,
                                  revision: writeRev,
                                  at: s.wallDate)
        }

        let op = CompoundPersistenceOperation(history: historyOp, session: sessionOp)
        let r = await store.applyCompound(op)

        let cpApplied: Bool?
        if closeSession && completed == true {
            cpApplied = await clearCheckpoint(s, revision: writeRev)
        } else {
            cpApplied = await flushCheckpoint(s, revision: writeRev)
        }

        let historySuccess = r.historyStatus != .failed
        let sessionSuccess = r.sessionStatus != .failed
        // A no-op close is not proof of success; keep the session active for retry.
        // Only transition to idle if no newer session started during suspension.
        var diag = r.diagnostics
        let sessionApplied: Bool
        if closeSession {
            if !persistsSessionInState && closingSessionID == nil {
                if historySuccess {
                    if case let .active(_, currentSessionID, currentTrackID, _, _, currentPersists) = state,
                       currentSessionID == nil, !currentPersists, currentTrackID == s.trackID {
                        state = .idle
                    }
                    sessionApplied = true
                } else {
                    sessionApplied = false
                }
            } else if r.sessionStatus == .applied {
                if case let .active(_, currentSessionID, _, _, _, _) = state,
                   currentSessionID == closingSessionID {
                    state = .idle
                }
                sessionApplied = true
            } else {
                sessionApplied = false
                let extra = "close no-op（session 已关闭/missing/revision 拒绝/时间回拨），保持 active 供重试"
                diag = diag.map { $0 + "；" + extra } ?? extra
            }
        } else {
            sessionApplied = sessionSuccess
        }
        if historySuccess && sessionSuccess {
            let supersededByNewSession: Bool
            if case let .active(_, currentSessionID, currentTrackID, _, _, _) = state,
               currentSessionID != closingSessionID || currentTrackID != s.trackID {
                supersededByNewSession = true
            } else {
                supersededByNewSession = false
            }
            if !supersededByNewSession {
                monotonicBaselineMs = s.monotonicUptimeMs
                lastEventWallDate = s.wallDate
                lastEventUptimeMs = s.monotonicUptimeMs
            }
        }

        return CoordinatorApplyOutcome(historyApplied: historySuccess,
                                       sessionApplied: sessionApplied,
                                       checkpointApplied: cpApplied,
                                       diagnostics: diag,
                                       dropped: false)
    }

    // MARK: - Active session recovery

    struct ActiveSessionHandoff: Sendable, Equatable {
        let workID: Int
        let sessionID: String?
        let trackID: String
        let trackHash: String?
        let statisticalDay: String
        let persistsSession: Bool
        let generation: Int
        let monotonicBaselineMs: Int64
        let lastEventWallDate: Date?
        let lastEventUptimeMs: Int64?
    }

    /// Closes sessions inactive beyond the threshold, returning only IDs whose close was applied.
    /// More recent sessions remain open for recovery.
    func recoverActiveSessions(
        now: Date,
        silenceThreshold: TimeInterval = 1800,
        excludingSessionIDs: Set<String> = []
    ) async -> [String] {
        let active = await store.fetchActiveSessions()
        // Seed from stored revisions so recovery writes cannot be rejected as stale.
        let maxRev = active.map { $0.revision }.max() ?? 0
        sessionRevisionCounter = max(sessionRevisionCounter, maxRev)
        revisionAllocator?.advanceFloor(atLeast: maxRev)
        var closed: [String] = []
        for session in active {
            if excludingSessionIDs.contains(session.sessionID) {
                continue
            }
            if now.timeIntervalSince(session.lastActiveAt) > silenceThreshold {
                let rev = nextSessionRevision()
                let op = CompoundPersistenceOperation(
                    history: .none,
                    session: .close(sessionID: session.sessionID,
                                    endedAt: now,
                                    revision: rev,
                                    completed: nil))
                let r = await store.applyCompound(op)
                if r.sessionStatus == .applied {
                    closed.append(session.sessionID)
                }
            }
        }
        return closed
    }

    /// 跨站浏览切换时导出当前内存活跃会话身份与计时基线（不关闭数据库会话），供新作用域协调器无缝接力。
    func exportActiveSessionHandoff() -> ActiveSessionHandoff? {
        guard case let .active(workID, sessionID, trackID, trackHash, statisticalDay, persistsSession) = state else {
            return nil
        }
        let handoff = ActiveSessionHandoff(
            workID: workID,
            sessionID: sessionID,
            trackID: trackID,
            trackHash: trackHash,
            statisticalDay: statisticalDay,
            persistsSession: persistsSession,
            generation: currentGeneration,
            monotonicBaselineMs: monotonicBaselineMs,
            lastEventWallDate: lastEventWallDate,
            lastEventUptimeMs: lastEventUptimeMs
        )
        state = .idle
        monotonicBaselineMs = 0
        lastEventWallDate = nil
        lastEventUptimeMs = nil
        return handoff
    }

    /// 在作用域切换完成后把未中断的活跃会话接回协调器，保留原会话 UUID、计时起点与播放次数。
    func importActiveSessionHandoff(_ handoff: ActiveSessionHandoff, minimumGeneration: Int) {
        currentGeneration = max(currentGeneration, max(handoff.generation, minimumGeneration))
        guard case .idle = state else { return }
        state = .active(
            workID: handoff.workID,
            sessionID: handoff.sessionID,
            trackID: handoff.trackID,
            trackHash: handoff.trackHash,
            statisticalDay: handoff.statisticalDay,
            persistsSession: handoff.persistsSession
        )
        monotonicBaselineMs = handoff.monotonicBaselineMs
        lastEventWallDate = handoff.lastEventWallDate
        lastEventUptimeMs = handoff.lastEventUptimeMs
    }

    /// 账号切换后重置协调器会话状态并同步新容器的最大会话修订号，避免沿用旧账号的活跃会话。
    @discardableResult
    func resetForAccountSwitch(initialSessionRevision: Int, minimumGeneration: Int? = nil) -> Int {
        state = .idle
        currentGeneration = max(currentGeneration + 1, minimumGeneration ?? 0)
        monotonicBaselineMs = 0
        lastEventWallDate = nil
        lastEventUptimeMs = nil
        sessionRevisionCounter = max(sessionRevisionCounter, initialSessionRevision)
        revisionAllocator?.advanceFloor(atLeast: initialSessionRevision)
        return currentGeneration
    }

    /// 按新容器内既有最大会话修订号对齐修订底线，不推进播放代次。
    func syncInitialSessionRevision(_ revision: Int) {
        sessionRevisionCounter = max(sessionRevisionCounter, revision)
        revisionAllocator?.advanceFloor(atLeast: revision)
    }

    // MARK: - Helpers

    // Count only uncommitted monotonic time from the same, actually playing track.
    private func settlePendingDelta(_ s: PlaybackPlayerSnapshot) -> Double {
        guard case let .active(workID, _, trackID, trackHash, _, true) = state else { return 0 }
        guard s.isActuallyPlaying else { return 0 }
        guard isSameIdentity(s, stateWorkID: workID, stateTrackID: trackID, stateTrackHash: trackHash) else { return 0 }
        let deltaMs = max(0, s.monotonicUptimeMs - monotonicBaselineMs)
        return Double(deltaMs) / 1000.0
    }

    private func isSameIdentity(_ s: PlaybackPlayerSnapshot,
                                stateWorkID: Int,
                                stateTrackID: String,
                                stateTrackHash: String?) -> Bool {
        guard s.workID == stateWorkID else { return false }
        if let h = stateTrackHash, !h.isEmpty {
            return s.trackHash == h
        }
        return s.trackID == stateTrackID
    }

    private func makeTrackRef(from s: PlaybackPlayerSnapshot) -> PlaybackTrackRef {
        PlaybackTrackRef(workID: s.workID,
                         trackHash: s.trackHash,
                         trackTitle: s.trackTitle,
                         workTitle: s.workTitle,
                         circleName: s.circleName,
                         sourceID: s.sourceID,
                         artworkURL: s.artworkURL,
                         queueIndex: s.queueIndex,
                         queueCount: s.queueCount,
                         completed: false)
    }

    private func makeHistorySnapshot(from s: PlaybackPlayerSnapshot, completed: Bool = false) -> PlaybackHistorySnapshot {
        PlaybackHistorySnapshot(workID: s.workID,
                                trackHash: s.trackHash,
                                trackTitle: s.trackTitle,
                                position: s.position,
                                duration: s.duration,
                                playedAt: s.wallDate,
                                workTitle: s.workTitle,
                                circleName: s.circleName,
                                sourceID: s.sourceID,
                                artworkURL: s.artworkURL,
                                queueIndex: s.queueIndex,
                                queueCount: s.queueCount,
                                completed: completed)
    }

    private func makeCheckpointSnapshot(from s: PlaybackPlayerSnapshot, revision: Int) -> PlaybackCheckpointSnapshot {
        PlaybackCheckpointSnapshot(workID: s.workID,
                                   trackHash: s.trackHash ?? "",
                                   trackTitle: s.trackTitle,
                                   position: s.position,
                                   duration: s.duration,
                                   queueIndex: s.queueIndex,
                                   revision: revision,
                                   capturedAt: s.wallDate)
    }

    private func statisticalDayString(for date: Date) -> String {
        let day = statisticsDayPolicy.statisticsDay(for: date)
        let comps = statisticsDayPolicy.calendar.dateComponents([.year, .month, .day], from: day)
        let y = comps.year ?? 0
        let m = comps.month ?? 0
        let d = comps.day ?? 0
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    /// Allocates a session revision in the same ordering space as privacy-clear tombstones.
    /// The persistent allocator is shared with history writes; tests use an in-memory counter.
    private func nextSessionRevision() -> Int {
        if let allocator = revisionAllocator {
            let allocated = allocator.nextRevision(atLeastFloor: sessionRevisionCounter)
            sessionRevisionCounter = allocated
            return allocated
        }
        sessionRevisionCounter += 1
        return sessionRevisionCounter
    }

    /// Allocates the next history or checkpoint revision, independently of playback generation.
    private func nextWriteRevision() -> Int {
        if let allocator = revisionAllocator {
            return allocator.nextRevision()
        }
        historyRevisionCounter += 1
        return historyRevisionCounter
    }

    // A stale checkpoint write is a successful no-op; only a missing hash or failure returns false.
    private func flushCheckpoint(_ s: PlaybackPlayerSnapshot, revision: Int) async -> Bool? {
        guard s.persistsHistory else { return nil }
        guard let hash = s.trackHash, !hash.isEmpty else { return false }
        let snap = makeCheckpointSnapshot(from: s, revision: revision)
        let status = await store.applyCheckpointWrite(snapshot: snap)
        return status != .failed
    }

    // A stale checkpoint clear is a successful no-op; only a missing hash or failure returns false.
    private func clearCheckpoint(_ s: PlaybackPlayerSnapshot, revision: Int) async -> Bool? {
        guard s.persistsHistory else { return nil }
        guard let hash = s.trackHash, !hash.isEmpty else { return false }
        let status = await store.applyCheckpointClear(workID: s.workID, trackHash: hash, revision: revision)
        return status != .failed
    }

    /// 仅删除指定正数 workID 下的 `local/` 音轨历史与断点，保留主站 `ListeningSession` 与墓碑态。
    func clearLegacyLocalArtifacts(workID: Int, barrierContext: PrivacyClearBarrierContext) async -> ClearOutcome {
        currentGeneration = max(currentGeneration, barrierContext.generation)
        let savedState = state
        let clearRev = nextWriteRevision()
        let (h, cp, diag) = await store.clearLegacyLocalArtifacts(workID: workID, revision: clearRev)
        let success = (h != .failed && cp != .failed)
        if success,
           state == savedState,
           case let .active(w, sessionID, _, _, _, _) = savedState,
           w == workID,
           sessionID == nil {
            state = .idle
            monotonicBaselineMs = 0
            lastEventWallDate = nil
            lastEventUptimeMs = nil
        }
        if revisionAllocator == nil && success {
            sessionRevisionCounter = max(sessionRevisionCounter, clearRev)
        }
        return ClearOutcome(historyStatus: h, sessionStatus: .noop, checkpointStatus: cp, diagnostics: diag)
    }

    /// 仅移除指定作品的继续收听历史与断点，保留已统计的 `ListeningSession`。
    func clearContinueListeningWork(workID: Int, barrierContext: PrivacyClearBarrierContext) async -> ClearOutcome {
        currentGeneration = max(currentGeneration, barrierContext.generation)
        let savedState = state
        let clearRev = nextWriteRevision()
        let (h, cp, diag) = await store.clearContinueListeningWork(workID: workID, revision: clearRev)
        let success = (h != .failed && cp != .failed)
        if success,
           state == savedState,
           case let .active(w, sessionID, _, _, _, _) = savedState,
           w == workID,
           sessionID == nil {
            state = .idle
            monotonicBaselineMs = 0
            lastEventWallDate = nil
            lastEventUptimeMs = nil
        }
        if revisionAllocator == nil && success {
            sessionRevisionCounter = max(sessionRevisionCounter, clearRev)
        }
        return ClearOutcome(historyStatus: h, sessionStatus: .noop, checkpointStatus: cp, diagnostics: diag)
    }

    // MARK: - Privacy clearing

    /// Clears a work’s history, sessions, and checkpoints while persisting deletion gates in one transaction.
    /// Failure restores the prior session; an active session restarts timing at the supplied clear barrier.
    func clearWorkAllData(workID: Int, barrierContext: PrivacyClearBarrierContext) async -> ClearOutcome {
        // Advance the generation barrier before awaiting storage so older events cannot re-enter.
        currentGeneration = max(currentGeneration, barrierContext.generation)
        let savedState = state
        let savedBaseline = monotonicBaselineMs
        let savedLastWallDate = lastEventWallDate
        let savedLastUptime = lastEventUptimeMs
        let clearRev = nextWriteRevision()
        let (h, s, cp, diag) = await store.clearWorkData(workID: workID, revision: clearRev)
        let success = (h != .failed && s != .failed && cp != .failed)
        let stateChangedDuringClear = (state != savedState)
        if success {
            // Clearing another work or a clear racing with a newer session must not interrupt active state.
            if !stateChangedDuringClear,
               case let .active(w, _, _, _, _, _) = savedState, w == workID {
                state = .idle
                monotonicBaselineMs = 0
                lastEventWallDate = nil
                lastEventUptimeMs = nil
            }
            // Keep test revisions above the tombstone; the persistent allocator already guarantees this.
            if revisionAllocator == nil {
                sessionRevisionCounter = max(sessionRevisionCounter, clearRev)
            }
            let userInfo: [AnyHashable: Any] = ["workID": workID, "revision": clearRev]
            await MainActor.run {
                NotificationCenter.default.post(name: .playbackDataCleared, object: nil, userInfo: userInfo)
            }
        } else if !stateChangedDuringClear {
            state = savedState
            lastEventWallDate = savedLastWallDate
            lastEventUptimeMs = savedLastUptime
            if case .active = savedState {
                monotonicBaselineMs = barrierContext.monotonicUptimeMs
            } else {
                monotonicBaselineMs = savedBaseline
            }
        }
        return ClearOutcome(historyStatus: h, sessionStatus: s, checkpointStatus: cp, diagnostics: diag)
    }

    /// Clears all local playback data and moves any active session to idle only after success.
    func clearAll(barrierContext: PrivacyClearBarrierContext) async -> ClearOutcome {
        currentGeneration = max(currentGeneration, barrierContext.generation)
        let savedState = state
        let savedBaseline = monotonicBaselineMs
        let savedLastWallDate = lastEventWallDate
        let savedLastUptime = lastEventUptimeMs
        let clearRev = nextWriteRevision()
        let (h, s, cp, diag) = await store.clearAllData(revision: clearRev)
        let success = (h != .failed && s != .failed && cp != .failed)
        let stateChangedDuringClear = (state != savedState)
        if success {
            if !stateChangedDuringClear {
                state = .idle
                monotonicBaselineMs = 0
                lastEventWallDate = nil
                lastEventUptimeMs = nil
            }
            // Keep test session revisions above the clear tombstone.
            if revisionAllocator == nil {
                sessionRevisionCounter = max(sessionRevisionCounter, clearRev)
            }
            let userInfo: [AnyHashable: Any] = ["revision": clearRev]
            await MainActor.run {
                NotificationCenter.default.post(name: .playbackDataCleared, object: nil, userInfo: userInfo)
            }
        } else if !stateChangedDuringClear {
            state = savedState
            lastEventWallDate = savedLastWallDate
            lastEventUptimeMs = savedLastUptime
            if case .active = savedState {
                monotonicBaselineMs = barrierContext.monotonicUptimeMs
            } else {
                monotonicBaselineMs = savedBaseline
            }
        }
        return ClearOutcome(historyStatus: h, sessionStatus: s, checkpointStatus: cp, diagnostics: diag)
    }

    // MARK: - Session deletion

    /// Deletes an inactive session and recomputes history while keeping checkpoints.
    /// Persists a session tombstone so late writes stay rejected across app restarts.
    func deleteListeningSession(sessionID: String) async -> SessionDeletionOutcome {
        await deleteListeningSessions(sessionIDs: [sessionID])
    }

    /// 删除请求中的全部会话；活跃保护在进入存储事务前检查，拒绝时不部分删除。
    func deleteListeningSessions(sessionIDs: [String]) async -> SessionDeletionOutcome {
        let uniqueIDs = Array(Set(sessionIDs)).sorted()
        if let active = currentSessionID, uniqueIDs.contains(active) {
            return SessionDeletionOutcome(status: .blocked, diagnostics: "这些记录包含当前播放会话，请结束当前播放后重试")
        }
        let clearRev = nextWriteRevision()
        let (storeStatus, workIDs, diag) = await store.deleteListeningSessions(sessionIDs: uniqueIDs, revision: clearRev)
        let status: SessionDeletionStatus
        switch storeStatus {
        case .applied: status = .applied
        case .noop: status = .noop
        case .failed: status = .failed
        }
        let outcome = SessionDeletionOutcome(status: status, diagnostics: diag)
        // Notify only for an applied deletion; a no-op does not imply new data for observers.
        if status == .applied {
            var userInfo: [AnyHashable: Any] = [
                "sessionIDs": uniqueIDs,
                "workIDs": workIDs,
                "revision": clearRev
            ]
            // 单条请求保留旧通知字段；批量观察者使用数组字段并只刷新一次。
            if uniqueIDs.count == 1 { userInfo["sessionID"] = uniqueIDs[0] }
            if workIDs.count == 1 { userInfo["workID"] = workIDs[0] }
            await MainActor.run {
                NotificationCenter.default.post(name: .listeningSessionDeleted, object: nil, userInfo: userInfo)
            }
        }
        return outcome
    }
}

extension PlaybackCoordinatorEvent {
    var snapshot: PlaybackPlayerSnapshot {
        switch self {
        case let .prepared(s):
            return s
        case let .started(s):
            return s
        case let .tick(s):
            return s
        case let .seekCommitted(s):
            return s
        case let .paused(s):
            return s
        case let .stopped(s):
            return s
        case let .trackWillChange(s):
            return s
        case let .trackEnded(s):
            return s
        case let .background(s):
            return s
        case let .interruption(s):
            return s
        case let .routeChange(s):
            return s
        }
    }
}

// MARK: - Apply outcome

/// Reports history/session and checkpoint outcomes separately; checkpoints do not share their transaction.
/// Success flags include accepted no-ops, so state transitions may require the store’s precise status.
struct CoordinatorApplyOutcome: Sendable, Equatable {
    let historyApplied: Bool
    let sessionApplied: Bool
    let checkpointApplied: Bool?
    let diagnostics: String?
    let dropped: Bool

    /// Whether history and session succeeded without dropping the event; excludes checkpoints.
    var isFullySuccessful: Bool { historyApplied && sessionApplied && !dropped }

    /// Includes checkpoint status and rejects dropped events; nil means no checkpoint outcome was reported.
    var isAllStoresSuccessful: Bool {
        historyApplied && sessionApplied && !dropped && checkpointApplied != false
    }
}

// MARK: - Persistent revision allocation

/// Allocates revisions across launches from persisted values and epoch milliseconds.
/// A lock protects concurrent allocation; playback duration must still use monotonic uptime.
final class PersistentRevisionAllocator: @unchecked Sendable {
    private let defaults: UserDefaults
    private let key: String
    private let lock = NSLock()
    private var inMemoryLast: Int

    init(suiteName: String, key: String = "p4b0.lastIssuedRevision") {
        self.defaults = UserDefaults(suiteName: suiteName) ?? .standard
        self.key = key
        self.inMemoryLast = defaults.object(forKey: key) as? Int ?? 0
    }

    /// Returns a value greater than the last revision, the floor, and current epoch milliseconds.
    @discardableResult
    func nextRevision(atLeastFloor floor: Int = 0) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let persisted = defaults.object(forKey: key) as? Int ?? 0
        let basis = max(max(inMemoryLast, persisted), floor)
        let epochMs = Int(Date().timeIntervalSince1970 * 1000)
        let next = max(basis + 1, epochMs)
        inMemoryLast = next
        defaults.set(next, forKey: key)
        return next
    }

    /// Raises the persisted revision floor so subsequent allocations exceed recovered revisions.
    func advanceFloor(atLeast minimum: Int) {
        lock.lock()
        defer { lock.unlock() }
        let persisted = defaults.object(forKey: key) as? Int ?? 0
        let raised = max(max(inMemoryLast, persisted), minimum)
        inMemoryLast = raised
        defaults.set(raised, forKey: key)
    }

    /// Greatest revision visible to this allocator or persisted in its defaults suite.
    var currentLastIssued: Int {
        lock.lock()
        defer { lock.unlock() }
        let persisted = defaults.object(forKey: key) as? Int ?? 0
        return max(inMemoryLast, persisted)
    }
}

// MARK: - Clear outcome and notifications

/// Results of clearing playback data from history, sessions, and checkpoints.
struct ClearOutcome: Sendable, Equatable {
    let historyStatus: PersistenceOpStatus
    let sessionStatus: PersistenceOpStatus
    let checkpointStatus: PersistenceOpStatus
    let diagnostics: String?

    var isFullySuccessful: Bool {
        historyStatus != .failed && sessionStatus != .failed && checkpointStatus != .failed
    }
}

/// Playback-data clearing notification; successful clears include a revision and optionally a work ID.
extension Notification.Name {
    static let playbackDataCleared = Notification.Name("neiro.playbackDataCleared")
    /// Posted on the main actor after a listening-session deletion succeeds.
    static let listeningSessionDeleted = Notification.Name("neiro.listeningSessionDeleted")
    /// 自建服务器手动刷新目录或作品列表后广播，触发「继续收听」等本地记录按最新服务端状态复核。
    static let selfHostedCatalogRefreshed = Notification.Name("neiro.selfHostedCatalogRefreshed")
}

// MARK: - Session deletion outcome

/// Distinguishes an active-session refusal, no-op, applied deletion, and failure.
enum SessionDeletionStatus: Sendable, Equatable {
    case blocked
    case noop
    case applied
    case failed
}

struct SessionDeletionOutcome: Sendable, Equatable {
    let status: SessionDeletionStatus
    let diagnostics: String?
}
