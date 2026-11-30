import Foundation
import Observation

// MARK: - 端点设置

/// 端点测速的界面状态。
enum EndpointSettingsState: Equatable, Sendable {
    case idle
    case measuring
    case loaded
    case error
}

/// 为端点设置状态机提供探测和选择能力，允许注入不同的路由实现。
protocol EndpointRouting: Sendable {
    /// 并发探测所有端点，返回健康/失败快照（unauthorized 等非健康故障返回 nil 被过滤）。
    func probeAll() async throws -> [EndpointHealthSnapshot]
    /// 从快照中选择最佳端点（仅 isUsable；近延迟保持当前；全不可用返回 nil）。
    func select(snapshots: [EndpointHealthSnapshot], at referenceDate: Date, current: EndpointSelection?) -> EndpointSelection?
}

/// 管理端点测速与持久化选择模式，并将路由状态投影给 APIClient。
/// 取消时恢复稳定终态；空响应或探测错误保留旧快照，自动测速不覆盖手动绑定。
@MainActor
@Observable
final class EndpointSettingsStore {
    private(set) var selectionMode: EndpointSelectionMode
    private(set) var snapshots: [EndpointID: EndpointHealthSnapshot]
    /// 最近的自动选择；全部不可用时清空，手动模式通过固定选择决定有效端点。
    private(set) var selectedEndpointID: EndpointID?
    private(set) var state: EndpointSettingsState
    /// 最近存在可用端点的测速时间；后续失败不清除。
    private(set) var lastSuccessAt: Date?
    /// 各端点最近成功时间；后续失败不清除。
    private(set) var lastSuccessAtByEndpoint: [EndpointID: Date]
    private(set) var measureError: String?

    private let router: any EndpointRouting
    private let defaults: UserDefaults
    private let clock: @Sendable () -> Date
    private let policy: EndpointRoutingPolicy?
    private let isPureOfflineMode: @Sendable () -> Bool
    private var requestGeneration: Int = 0
    /// 仅匹配此代次的任务可清理引用，防止旧任务清除新任务。
    private var activeTaskGeneration: Int?
    /// 取消时恢复的终态，不记录 measuring。
    private var stableState: EndpointSettingsState = .idle
    private var stableMeasureError: String?
    @ObservationIgnored private var measurementTask: Task<Void, Never>?
    private var lastMeasurementAttempt: Date?

    static let persistentModeKey = "neiro.endpointSettings.selectionMode"

    /// 注入探测器、模式存储、时钟和可选路由投影；默认构造健康探测路由器。
    init(
        router: (any EndpointRouting)? = nil,
        defaults: UserDefaults = .standard,
        clock: @escaping @Sendable () -> Date = { Date() },
        policy: EndpointRoutingPolicy? = nil,
        isPureOfflineMode: @escaping @Sendable () -> Bool = { APIClient.isPureOfflineMode }
    ) {
        self.defaults = defaults
        self.clock = clock
        self.router = router ?? Self.makeDefaultRouter(clock: clock)
        self.policy = policy
        self.isPureOfflineMode = isPureOfflineMode
        self.snapshots = [:]
        self.state = .idle
        self.selectionMode = Self.loadMode(from: defaults)
        self.selectedEndpointID = nil
        self.lastSuccessAtByEndpoint = [:]
        pushPolicySnapshot(now: clock())
    }

    private static func makeDefaultRouter(clock: @escaping @Sendable () -> Date) -> any EndpointRouting {
        let prober = EndpointHealthProber()
        return EndpointRouter(
            connectivityProbe: prober.connectivityProbe,
            businessProbe: prober.businessProbe,
            clock: clock
        )
    }

    // MARK: - 路由状态投影

    /// 将选择模式和仍有效的健康快照投影给请求路由策略。
    private func pushPolicySnapshot(now: Date) {
        guard let policy else { return }
        // 相同延迟使用固定端点顺序，避免路由排序抖动。
        let usableSorted = snapshots
            .compactMap { (id, snap) -> (EndpointID, TimeInterval)? in
                guard snap.isUsable(at: now) else { return nil }
                return (id, snap.latency)
            }
            .sorted { a, b in
                if a.1 != b.1 { return a.1 < b.1 }
                let orderA = EndpointID.allCases.firstIndex(of: a.0) ?? Int.max
                let orderB = EndpointID.allCases.firstIndex(of: b.0) ?? Int.max
                return orderA < orderB
            }
            .map { $0.0 }
        // 附带快照有效期，让路由层在解析候选时排除过期端点。
        let validUntilByEndpoint: [EndpointID: Date] = Dictionary(
            uniqueKeysWithValues: snapshots.map { ($0.key, $0.value.validUntil) }
        )
        let measuredAt = snapshots.isEmpty ? nil : now
        policy.update(EndpointRoutingSnapshot(
            selectionMode: selectionMode,
            autoSelectedEndpointID: selectedEndpointID,
            usableEndpoints: usableSorted,
            validUntilByEndpoint: validUntilByEndpoint,
            measuredAt: measuredAt
        ))
    }

    // MARK: - 测速与选择

    /// 探测端点，并在自动模式下按路由策略选择可用端点。
    func measure() async {
        guard !isPureOfflineMode() else { return }
        let gen = beginGeneration()
        await runMeasurement(generation: gen)
    }

    /// 自动路由首次使用/过期时共享一次探测，全失败时限频，手动选择不被覆盖。
    func refreshForRoutingIfNeeded() async {
        guard !isPureOfflineMode() else { return }
        guard selectionMode.pinnedEndpointID == nil else { return }
        if let measurementTask {
            await measurementTask.value
            return
        }
        let now = clock()
        guard !snapshots.values.contains(where: { $0.isUsable(at: now) }) else { return }
        if let lastMeasurementAttempt {
            let sinceAttempt = now.timeIntervalSince(lastMeasurementAttempt)
            if sinceAttempt >= 0 && sinceAttempt < 30 { return }
        }
        startMeasurement()
        await measurementTask?.value
    }

    /// 路由专用：**不等待**探测结果，只保证最终会探测一次。
    ///
    /// 冷启动时首个业务请求不应卡在 4 端点探测后面（最多 8 次往返，单端点最坏 8s+10s，
    /// 且 probeAll 要等全部端点）。探测结果从不持久化，所以旧实现等于每次冷启动都重罚一次。
    ///
    /// 这里只触发后台探测就返回：候选端点此时为空，
    /// `EndpointRoutingPolicy.resolveCandidates` 按规范顺序返回全部端点（主站首位，镜像作灾备），
    /// 首请求因此立刻发出；探测结果在下一次请求或页面刷新时自然生效。
    /// 手动指定端点时本方法同样不探测（与 await 版本一致）。
    func startRoutingMeasurementIfNeeded() {
        guard !isPureOfflineMode() else { return }
        guard selectionMode.pinnedEndpointID == nil else { return }
        guard measurementTask == nil else { return }
        let now = clock()
        guard !snapshots.values.contains(where: { $0.isUsable(at: now) }) else { return }
        if let lastMeasurementAttempt {
            let sinceAttempt = now.timeIntervalSince(lastMeasurementAttempt)
            if sinceAttempt >= 0 && sinceAttempt < 30 { return }
        }
        startMeasurement()
    }

    /// 当前生效端点 ID。手动模式返回固定端点；自动模式返回测速选择结果（可能 nil）。
    var effectiveEndpointID: EndpointID? {
        selectionMode.pinnedEndpointID ?? selectedEndpointID
    }

    func snapshot(for id: EndpointID) -> EndpointHealthSnapshot? {
        snapshots[id]
    }

    func lastSuccessAt(for id: EndpointID) -> Date? {
        lastSuccessAtByEndpoint[id]
    }

    internal var hasInFlightMeasurement: Bool { measurementTask != nil }

    // MARK: - 任务生命周期

    /// 启动新的测速任务，先取消旧任务并恢复稳定状态，避免任务结果交叉写入。
    func startMeasurement() {
        cancelMeasurement()
        guard !isPureOfflineMode() else { return }
        let gen = beginGeneration()
        activeTaskGeneration = gen
        measurementTask = Task { [weak self] in
            guard let self else { return }
            await self.runMeasurement(generation: gen)
        }
    }

    /// 取消在途测速并立即恢复上次稳定状态；即使底层忽略取消，迟到的结果也不会覆盖当前状态。
    func cancelMeasurement() {
        _ = beginGeneration()
        measurementTask?.cancel()
        measurementTask = nil
        activeTaskGeneration = nil
        state = stableState
        measureError = stableMeasureError
    }

    // MARK: - 模式切换

    /// 恢复自动端点选择并持久化模式，保留最近一次自动结果供后续使用。
    /// 若尚无自动结果，有效端点保持为空，不沿用此前的手动绑定。
    func setAuto() {
        selectionMode = .auto
        saveMode(.auto)
        pushPolicySnapshot(now: clock())
    }

    /// 固定使用指定端点并持久化模式；后续自动测速不会覆盖手动选择。
    /// 保留最近自动结果，供切回自动模式时恢复。
    func setManual(_ id: EndpointID) {
        selectionMode = .manual(id)
        saveMode(.manual(id))
        pushPolicySnapshot(now: clock())
    }

    // MARK: - 内部状态机

    private func beginGeneration() -> Int {
        let gen = requestGeneration &+ 1
        requestGeneration = gen
        return gen
    }

    private func runMeasurement(generation gen: Int) async {
        guard gen == requestGeneration, !Task.isCancelled else { return }
        guard !isPureOfflineMode() else {
            finishTaskIfCurrent(gen: gen)
            return
        }
        lastMeasurementAttempt = clock()
        state = .measuring

        let rawSnapshots: [EndpointHealthSnapshot]
        do {
            rawSnapshots = try await router.probeAll()
        } catch is CancellationError {
            // 仅当前任务可恢复稳定状态；已被新任务取代的结果不再写回或清理任务引用。
            guard gen == requestGeneration else { return }
            state = stableState
            measureError = stableMeasureError
            finishTaskIfCurrent(gen: gen)
            return
        } catch {
            // 测速失败时保留旧快照；已有数据可继续展示，错误仅作非阻断提示。
            guard gen == requestGeneration else { return }
            measureError = "测速失败，请重试"
            let terminal: EndpointSettingsState = snapshots.isEmpty ? .error : .loaded
            applyTerminal(terminal, gen: gen)
            return
        }

        guard gen == requestGeneration else { return }
        let now = clock()

        // 空响应不代表旧快照失效（例如探测被授权要求拒绝），不能用空结果清空缓存。
        if rawSnapshots.isEmpty {
            measureError = "测速失败，请重试"
            let terminal: EndpointSettingsState = snapshots.isEmpty ? .error : .loaded
            applyTerminal(terminal, gen: gen)
            return
        }

        let map = Self.dedupSnapshots(rawSnapshots, at: now)
        self.snapshots = map

        var anyUsable = false
        for (id, snap) in map {
            if snap.isUsable(at: now) {
                lastSuccessAtByEndpoint[id] = now
                anyUsable = true
            }
        }
        if anyUsable {
            lastSuccessAt = now
        }

        if anyUsable {
            measureError = nil
            if selectionMode.allowsAutomaticSwitch {
                let current = currentSelectionForSelect()
                let selection = router.select(snapshots: rawSnapshots, at: now, current: current)
                selectedEndpointID = selection.flatMap { EndpointID.id(for: $0.endpoint) }
            }
            pushPolicySnapshot(now: now)
            applyTerminal(.loaded, gen: gen)
        } else {
            // 清除失效的自动选择，避免切回自动模式时暴露旧结果；手动绑定保持不变。
            measureError = "全部端点暂不可用"
            selectedEndpointID = nil
            pushPolicySnapshot(now: now)
            applyTerminal(.loaded, gen: gen)
        }
    }

    private func applyTerminal(_ terminal: EndpointSettingsState, gen: Int) {
        state = terminal
        stableState = terminal
        stableMeasureError = measureError
        finishTaskIfCurrent(gen: gen)
    }

    private func finishTaskIfCurrent(gen: Int) {
        if activeTaskGeneration == gen {
            measurementTask = nil
            activeTaskGeneration = nil
        }
    }

    private func currentSelectionForSelect() -> EndpointSelection? {
        guard let id = selectedEndpointID, let snap = snapshots[id] else { return nil }
        return EndpointSelection(endpoint: snap.endpoint, snapshot: snap)
    }

    // MARK: - 快照归并

    /// 合并同端点快照，优先健康结果，避免零延迟的失败快照覆盖有效端点。
    /// 健康结果优先低延迟，失败结果优先较新记录，其余指标用于稳定决胜。
    static func dedupSnapshots(_ raw: [EndpointHealthSnapshot], at now: Date) -> [EndpointID: EndpointHealthSnapshot] {
        var best: [EndpointID: EndpointHealthSnapshot] = [:]
        for snap in raw {
            guard let id = EndpointID.id(for: snap.endpoint) else { continue }
            if let existing = best[id] {
                best[id] = preferredSnapshot(existing, snap, at: now)
            } else {
                best[id] = snap
            }
        }
        return best
    }

    private static func preferredSnapshot(
        _ a: EndpointHealthSnapshot,
        _ b: EndpointHealthSnapshot,
        at now: Date
    ) -> EndpointHealthSnapshot {
        let aUsable = a.isUsable(at: now)
        let bUsable = b.isUsable(at: now)
        if aUsable != bUsable { return aUsable ? a : b }
        if aUsable {
            if a.latency != b.latency { return a.latency < b.latency ? a : b }
            if a.measuredAt != b.measuredAt { return a.measuredAt > b.measuredAt ? a : b }
            if a.validUntil != b.validUntil { return a.validUntil > b.validUntil ? a : b }
            return a
        } else {
            if a.measuredAt != b.measuredAt { return a.measuredAt > b.measuredAt ? a : b }
            if a.validUntil != b.validUntil { return a.validUntil > b.validUntil ? a : b }
            if a.latency != b.latency { return a.latency < b.latency ? a : b }
            if a.failure != b.failure { return failureOrder(a.failure) < failureOrder(b.failure) ? a : b }
            return a
        }
    }

    /// 为失败类别提供稳定顺序，以便在其他指标相同时确定快照优先级。
    private static func failureOrder(_ f: EndpointFailureCategory) -> Int {
        switch f {
        case .none: return 0
        case .connectivity: return 1
        case .timeout: return 2
        case .cancelled: return 3
        case .unauthorized: return 4
        case .clientError: return 5
        case .serverError: return 6
        case .decode: return 7
        case .business: return 8
        case .unexpectedHTTP: return 9
        }
    }

    // MARK: - 持久化

    /// 加载选择模式；损坏值回退自动模式并删除，避免每次启动重复解码失败。
    private static func loadMode(from defaults: UserDefaults) -> EndpointSelectionMode {
        guard let data = defaults.data(forKey: persistentModeKey) else { return .auto }
        do {
            return try JSONDecoder().decode(EndpointSelectionMode.self, from: data)
        } catch {
            defaults.removeObject(forKey: persistentModeKey)
            return .auto
        }
    }

    /// 保存选择模式；编码失败仅保留内存中的当前值。
    private func saveMode(_ mode: EndpointSelectionMode) {
        guard let data = try? JSONEncoder().encode(mode) else { return }
        defaults.set(data, forKey: Self.persistentModeKey)
    }
}

// MARK: - 默认路由器适配

extension EndpointRouter: EndpointRouting {}
