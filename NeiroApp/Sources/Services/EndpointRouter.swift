import Foundation


// MARK: - 探针结果

/// 连通性探测的状态码与耗时；传输错误和取消由探针抛出。
struct ConnectivityProbeOutcome: Sendable, Equatable {
    /// 探测耗时（秒）。有限且非负。
    let latency: TimeInterval
    /// HTTP 状态码；0 表示未收到有效 HTTP 响应。
    let httpStatus: Int
}

/// 业务探测的状态码、有效性与耗时；传输错误和取消由探针抛出。
struct BusinessProbeOutcome: Sendable, Equatable {
    /// 探测耗时（秒）。有限且非负。
    let latency: TimeInterval
    /// HTTP 状态码；0 表示未收到有效 HTTP 响应。
    let httpStatus: Int
    /// 业务是否可解析且可用（如 works 非空）。
    let businessValid: Bool
}

// MARK: - 探针闭包类型

/// 接收端点与超时秒数的连通探针。
/// 必须及时响应 Task 取消，否则超时竞速仍会等待子任务退出，导致探测挂起。
typealias ConnectivityProbe = @Sendable (APIEndpoint, TimeInterval) async throws -> ConnectivityProbeOutcome

/// 接收端点与超时秒数的业务探针；须遵循 ConnectivityProbe 的协作取消契约。
typealias BusinessProbe = @Sendable (APIEndpoint, TimeInterval) async throws -> BusinessProbeOutcome


/// 健康快照与有效期判定使用的参考时钟。
typealias EndpointClock = @Sendable () -> Date

// MARK: - 路由配置

/// 端点探测预算、健康有效期与切换阈值，单位均为秒；公开初始化器拒绝非法数值。
struct EndpointRouterConfig: Sendable, Equatable {
    let connectivityTimeout: TimeInterval
    let businessTimeout: TimeInterval
    /// 健康有效期从探测完成时开始计算。
    let validityDuration: TimeInterval
    /// 当前端点与最快端点的延迟差在阈值内时保持当前，避免频繁切换。
    let nearThreshold: TimeInterval

    /// 限制秒转纳秒的范围，避免 UInt64 转换溢出。
    static let maxTimeoutSeconds: TimeInterval = 3_600_000
    /// 限制有效期范围，避免生成无意义的极远日期。
    static let maxValidityDuration: TimeInterval = 31_536_000

    /// 参数须有限，超时与有效期须为正且不超过各自上限，近延迟阈值可为零；非法值抛 invalidConfig。
    init(connectivityTimeout: TimeInterval,
         businessTimeout: TimeInterval,
         validityDuration: TimeInterval,
         nearThreshold: TimeInterval) throws {
        guard connectivityTimeout.isFinite, connectivityTimeout > 0, connectivityTimeout <= Self.maxTimeoutSeconds,
              businessTimeout.isFinite, businessTimeout > 0, businessTimeout <= Self.maxTimeoutSeconds,
              validityDuration.isFinite, validityDuration > 0, validityDuration <= Self.maxValidityDuration,
              nearThreshold.isFinite, nearThreshold >= 0 else {
            throw EndpointRouterError.invalidConfig
        }
        self.connectivityTimeout = connectivityTimeout
        self.businessTimeout = businessTimeout
        self.validityDuration = validityDuration
        self.nearThreshold = nearThreshold
    }

    static let `default` = EndpointRouterConfig(
        preset: 8, businessTimeout: 10, validityDuration: 600, nearThreshold: 0.3
    )

    /// 仅用于已知合法的常量；此入口不执行数值校验。
    private init(preset connectivityTimeout: TimeInterval, businessTimeout: TimeInterval,
                 validityDuration: TimeInterval, nearThreshold: TimeInterval) {
        self.connectivityTimeout = connectivityTimeout
        self.businessTimeout = businessTimeout
        self.validityDuration = validityDuration
        self.nearThreshold = nearThreshold
    }
}


/// 端点路由错误。
enum EndpointRouterError: Error, Equatable, Sendable {
    case invalidConfig
}

// MARK: - 端点选择结果

/// 端点选择结果。绑定被选端点与其健康快照。
struct EndpointSelection: Sendable, Equatable {
    let endpoint: APIEndpoint
    let snapshot: EndpointHealthSnapshot
}


/// 并发探测端点的连通性与业务可用性，并从有效健康快照中选择端点。
/// 两层探测分别保留失败阶段，避免把业务故障当成连通故障。
struct EndpointRouter: Sendable {
    let config: EndpointRouterConfig
    let connectivityProbe: ConnectivityProbe
    let businessProbe: BusinessProbe
    let clock: EndpointClock

    init(config: EndpointRouterConfig = .default,
         connectivityProbe: @escaping ConnectivityProbe,
         businessProbe: @escaping BusinessProbe,
         clock: @escaping EndpointClock = { Date() }) {
        self.config = config
        self.connectivityProbe = connectivityProbe
        self.businessProbe = businessProbe
        self.clock = clock
    }

    // MARK: - 单探针超时 race

    /// 探针与超时竞速；超时返回标记，取消和其他错误向上传播。
    /// 任务组退出仍须等待子任务结束，注入探针必须及时响应取消。
    private func raceProbe<T: Sendable>(
        _ endpoint: APIEndpoint,
        timeout: TimeInterval,
        probe: @escaping @Sendable (APIEndpoint, TimeInterval) async throws -> T
    ) async throws -> (result: T?, timedOut: Bool) {
        try await withThrowingTaskGroup(of: ProbeRaceResult<T>.self) { group in
            group.addTask {
                do {
                    let r = try await probe(endpoint, timeout)
                    return .result(r)
                } catch is CancellationError {
                    return .cancelled
                } catch let error as URLError where error.code == .cancelled {
                    return .cancelled
                } catch {
                    throw error
                }
            }
            group.addTask {
                do {
                    try await EndpointRouter.sleep(seconds: timeout)
                    return .timedOut
                } catch {
                    return .cancelled
                }
            }

            let first: ProbeRaceResult<T>
            do {
                guard let result = try await group.next() else {
                    group.cancelAll()
                    throw CancellationError()
                }
                first = result
            } catch is CancellationError {
                group.cancelAll()
                throw CancellationError()
            } catch {
                group.cancelAll()
                throw error
            }
            group.cancelAll()

            switch first {
            case .result(let r):
                return (result: r, timedOut: false)
            case .timedOut:
                return (result: nil, timedOut: true)
            case .cancelled:
                throw CancellationError()
            }
        }
    }

    /// 探针竞速终态；取消作为值传递，避免败方取消错误覆盖胜方结果。
    private enum ProbeRaceResult<T: Sendable>: Sendable {
        case result(T)
        case timedOut
        case cancelled
    }

    // MARK: - 单端点探测

    /// 依次验证连通性与业务可用性，业务失败保留已通过的连通结果。
    /// 认证失败不生成健康快照，取消直接传播；快照有效期从探测完成时起算。
    func probeEndpoint(_ endpoint: APIEndpoint) async throws -> EndpointHealthSnapshot? {
        let connOutcome: ConnectivityProbeOutcome?
        let connTimedOut: Bool
        do {
            let race = try await raceProbe(endpoint, timeout: config.connectivityTimeout, probe: connectivityProbe)
            connOutcome = race.result
            connTimedOut = race.timedOut
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let category = EndpointFailureCategory(error: error)
            if category.isEndpointHealthFailure {
                let completion = clock()
                return EndpointHealthSnapshot.connectionProbeFailure(
                    endpoint: endpoint,
                    failure: category,
                    measuredAt: completion,
                    validUntil: completion.addingTimeInterval(config.validityDuration),
                    latency: 0
                )
            }
            return nil
        }

        if connTimedOut {
            let completion = clock()
            return EndpointHealthSnapshot.connectionProbeFailure(
                endpoint: endpoint,
                failure: .timeout,
                measuredAt: completion,
                validUntil: completion.addingTimeInterval(config.validityDuration),
                latency: config.connectivityTimeout
            )
        }

        guard let connOutcome = connOutcome else {
            return nil
        }

        // 无效或超预算计时生成失败快照，避免端点静默消失。
        guard connOutcome.latency.isFinite, connOutcome.latency >= 0,
              connOutcome.latency <= config.connectivityTimeout else {
            let completion = clock()
            return EndpointHealthSnapshot.connectionProbeFailure(
                endpoint: endpoint,
                failure: .decode,
                measuredAt: completion,
                validUntil: completion.addingTimeInterval(config.validityDuration),
                latency: 0
            )
        }
        let connLatency = connOutcome.latency

        let connCategory = EndpointFailureCategory(httpStatus: connOutcome.httpStatus, businessValid: true)
        switch connCategory {
        case .none:
            break
        case .unauthorized, .cancelled:
            return nil
        default:
            let completion = clock()
            return EndpointHealthSnapshot.connectionProbeFailure(
                endpoint: endpoint,
                failure: connCategory,
                measuredAt: completion,
                validUntil: completion.addingTimeInterval(config.validityDuration),
                latency: connLatency
            )
        }

        let bizOutcome: BusinessProbeOutcome?
        let bizTimedOut: Bool
        do {
            let race = try await raceProbe(endpoint, timeout: config.businessTimeout, probe: businessProbe)
            bizOutcome = race.result
            bizTimedOut = race.timedOut
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let category = EndpointFailureCategory(error: error)
            if category.isEndpointHealthFailure {
                let completion = clock()
                return EndpointHealthSnapshot.businessProbeFailure(
                    endpoint: endpoint,
                    failure: category,
                    measuredAt: completion,
                    validUntil: completion.addingTimeInterval(config.validityDuration),
                    latency: connLatency
                )
            }
            return nil
        }

        if bizTimedOut {
            // 业务超时只知道耗时下界，因此记录已完成的连通耗时加业务预算。
            let completion = clock()
            return EndpointHealthSnapshot.businessProbeFailure(
                endpoint: endpoint,
                failure: .timeout,
                measuredAt: completion,
                validUntil: completion.addingTimeInterval(config.validityDuration),
                latency: connLatency + config.businessTimeout
            )
        }

        guard let bizOutcome = bizOutcome else {
            return nil
        }

        // 业务计时无效时仍保留已通过的连通结果。
        guard bizOutcome.latency.isFinite, bizOutcome.latency >= 0,
              bizOutcome.latency <= config.businessTimeout else {
            let completion = clock()
            return EndpointHealthSnapshot.businessProbeFailure(
                endpoint: endpoint,
                failure: .decode,
                measuredAt: completion,
                validUntil: completion.addingTimeInterval(config.validityDuration),
                latency: connLatency
            )
        }

        let bizCategory = EndpointFailureCategory(httpStatus: bizOutcome.httpStatus, businessValid: bizOutcome.businessValid)
        switch bizCategory {
        case .none:
            guard let totalLatency = Self.safeProbeLatencySum(connLatency, bizOutcome.latency) else {
                let completion = clock()
                return EndpointHealthSnapshot.businessProbeFailure(
                    endpoint: endpoint,
                    failure: .decode,
                    measuredAt: completion,
                    validUntil: completion.addingTimeInterval(config.validityDuration),
                    latency: connLatency
                )
            }
            let completion = clock()
            return EndpointHealthSnapshot.healthy(
                endpoint: endpoint,
                latency: totalLatency,
                measuredAt: completion,
                validUntil: completion.addingTimeInterval(config.validityDuration)
            )
        case .unauthorized, .cancelled:
            return nil
        default:
            // 总耗时溢出时保留已知连通耗时，避免快照因 Infinity 被拒收。
            let totalLatency = Self.safeProbeLatencySum(connLatency, bizOutcome.latency) ?? connLatency
            let completion = clock()
            return EndpointHealthSnapshot.businessProbeFailure(
                endpoint: endpoint,
                failure: bizCategory,
                measuredAt: completion,
                validUntil: completion.addingTimeInterval(config.validityDuration),
                latency: totalLatency
            )
        }
    }

    // MARK: - 并发探测全部端点

    /// 并发探测全部规范端点；返回健康与失败快照，省略认证失败等非健康故障。
    /// 任一探针取消会取消整组并向上传播。
    func probeAll() async throws -> [EndpointHealthSnapshot] {
        let endpoints = EndpointID.allEndpoints
        return try await withThrowingTaskGroup(of: EndpointHealthSnapshot?.self) { group in
            for endpoint in endpoints {
                group.addTask { [self] in
                    try await self.probeEndpoint(endpoint)
                }
            }
            var snapshots: [EndpointHealthSnapshot] = []
            for try await result in group {
                if let snapshot = result {
                    snapshots.append(snapshot)
                }
            }
            return snapshots
        }
    }

    // MARK: - 选择算法

    /// 选择未过期的最快健康端点；延迟相同按规范端点顺序裁决。
    /// 当前端点与最快端点延迟接近时保持当前，无可用端点时返回 nil。
    func select(
        snapshots: [EndpointHealthSnapshot],
        at referenceDate: Date,
        current: EndpointSelection?
    ) -> EndpointSelection? {
        let usable = snapshots.filter { $0.isUsable(at: referenceDate) }

        // 重复端点先去重，再排序，避免输入顺序影响选择。
        var bestByEndpoint: [APIEndpoint: EndpointHealthSnapshot] = [:]
        for snapshot in usable {
            if let existing = bestByEndpoint[snapshot.endpoint] {
                bestByEndpoint[snapshot.endpoint] = Self.preferredDuplicate(existing, snapshot)
            } else {
                bestByEndpoint[snapshot.endpoint] = snapshot
            }
        }

        let ranked = bestByEndpoint.values.sorted { lhs, rhs in
            if lhs.latency != rhs.latency { return lhs.latency < rhs.latency }
            return Self.canonicalOrder(lhs.endpoint) < Self.canonicalOrder(rhs.endpoint)
        }

        guard let fastest = ranked.first else {
            return nil
        }

        if let current = current,
           let currentSnapshot = bestByEndpoint[current.endpoint] {
            // 直接比较上界，避免浮点减法把恰好位于阈值的端点判到界外。
            if currentSnapshot.latency <= fastest.latency + config.nearThreshold {
                return EndpointSelection(endpoint: currentSnapshot.endpoint, snapshot: currentSnapshot)
            }
        }

        return EndpointSelection(endpoint: fastest.endpoint, snapshot: fastest)
    }

    private static func canonicalOrder(_ endpoint: APIEndpoint) -> Int {
        guard let id = EndpointID.id(for: endpoint) else { return Int.max }
        return EndpointID.allCases.firstIndex(of: id) ?? Int.max
    }

    /// 拒绝非有限总耗时，避免快照工厂拒收后使端点从结果中消失。
    static func safeProbeLatencySum(_ a: TimeInterval, _ b: TimeInterval) -> TimeInterval? {
        let sum = a + b
        return sum.isFinite ? sum : nil
    }

    /// 重复健康快照依次比较延迟、测量时间与有效期，避免输入乱序影响选择。
    private static func preferredDuplicate(
        _ existing: EndpointHealthSnapshot,
        _ candidate: EndpointHealthSnapshot
    ) -> EndpointHealthSnapshot {
        if existing.latency != candidate.latency { return existing.latency < candidate.latency ? existing : candidate }
        if existing.measuredAt != candidate.measuredAt { return existing.measuredAt > candidate.measuredAt ? existing : candidate }
        if existing.validUntil != candidate.validUntil { return existing.validUntil > candidate.validUntil ? existing : candidate }
        return existing
    }

    // MARK: - 探测并选择

    /// 探测后选择端点；未指定 referenceDate 时在探测完成后读取时钟，避免慢探测消耗有效期。
    func probeAndSelect(
        at referenceDate: Date? = nil,
        current: EndpointSelection?
    ) async throws -> EndpointSelection? {
        let snapshots = try await probeAll()
        let reference = referenceDate ?? clock()
        return select(snapshots: snapshots, at: reference, current: current)
    }

    // MARK: - 私有静态辅助

    /// 限制秒转纳秒的结果；UInt64.max 转为浮点会舍入到 2^64，因此使用更低上限避免转换陷阱。
    private static func sleep(seconds: TimeInterval) async throws {
        let maxNanos = TimeInterval(UInt64.max / 2)
        let clamped = min(max(seconds, 0) * 1_000_000_000, maxNanos)
        try await Task<Never, Never>.sleep(nanoseconds: UInt64(clamped))
    }
}
