import Foundation

enum SubtitleWorkLookup {
    struct SearchPage: Sendable {
        let works: [SubtitleWorkReference]
        let hasNextPage: Bool
    }

    typealias Search = @MainActor @Sendable (String) async throws -> SearchPage
    typealias Progress = @MainActor @Sendable (String) -> Void
    typealias RoutedSearch = @MainActor @Sendable (String, APIEndpoint) async throws -> SearchPage

    /// 直查结果：found 由调用方复核 sourceId；notFound 表示该端点没有此番号。
    enum DirectOutcome: Sendable {
        case found(Work)
        case notFound
        case unsupported
    }

    typealias DirectLookup = @MainActor @Sendable (Int, APIEndpoint) async throws -> DirectOutcome

    /// 匹配通道。`authoritativeEndpoint` 是番号权威端点：只有它的"未找到"才构成确定性未收录，
    /// 镜像的未找到一律进入复核队列，防止镜像库不完整造成误杀。
    struct Channels: Sendable {
        var direct: DirectLookup?
        var search: RoutedSearch
        var authoritativeEndpoint: APIEndpoint?
    }

    /// 全局 AIMD 调速器：所有 lane 共享的第二道闸门。
    /// 单 lane 限速只约束自己，聚合速率会随 lane 数放大；任一 429 必须联动全体退避并错峰恢复，
    /// 否则其余 lane 继续全速触发连环限流。
    @MainActor
    private final class GlobalPacer {
        private let policy: Policy
        private var interval: TimeInterval
        private var nextAt: TimeInterval = -Double.infinity
        private var cooldownUntil: TimeInterval = -Double.infinity
        private var successes = 0
        private var throttled = false
        private var permits = 0

        init(policy: Policy) {
            self.policy = policy
            self.interval = policy.initialRequestInterval ?? policy.minimumRequestInterval
        }

        /// 申请一次全局发令；返回需要等待的秒数（0 = 立即放行并占位）。
        func admit(now: TimeInterval) -> TimeInterval {
            let earliest = max(nextAt, cooldownUntil)
            guard earliest <= now else { return earliest - now }
            nextAt = now + interval
            permits += 1
            return 0
        }

        func succeeded() {
            successes += 1
            guard successes >= 8 else { return }
            successes = 0
            interval = max(policy.minimumRequestInterval, interval * 0.9)
        }

        /// 任一 lane 被限流：全局间隔 AIMD 上调，冷却期统一对齐 Retry-After。
        func throttledUntil(until deadline: TimeInterval, now: TimeInterval) {
            throttled = true
            interval = min(30, max(interval * 2, 1.0))
            cooldownUntil = max(cooldownUntil, deadline)
        }

        /// 冷却结束后各 lane 错峰的偏移量；未发生限流时为 0。
        func staggerOffset(laneIndex: Int) -> TimeInterval {
            throttled ? Double(laneIndex % 4) * 0.4 : 0
        }

        var currentInterval: TimeInterval { interval }
    }

    struct Policy: Sendable {
        var minimumRequestInterval: TimeInterval = 0.5
        // 按可调速策略逐步放行；nil 表示固定请求间隔。
        var initialRequestInterval: TimeInterval? = nil
        var maximumConcurrentRequests = 4
        var maximumRateLimitRetries = 3
        /// 单 lane 传输/服务错误的重试上限，超过即熔断该 lane 并把任务交还其他 lane。
        var laneRetryLimit = 2
        var checkpointSize = 1000
        var fallbackRetryDelay: TimeInterval = 5
        var now: @MainActor @Sendable () -> Date = { Date() }
        var sleep: @MainActor @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        }

        var isValid: Bool {
            minimumRequestInterval.isFinite && minimumRequestInterval >= 0
                && (initialRequestInterval.map { $0.isFinite && $0 >= minimumRequestInterval && $0 <= 30 } ?? true)
                && (1...4).contains(maximumConcurrentRequests)
                && (0...3).contains(maximumRateLimitRetries) && (0...5).contains(laneRetryLimit)
                && checkpointSize > 0
                && fallbackRetryDelay.isFinite && fallbackRetryDelay > 0 && fallbackRetryDelay <= 60
        }
    }

    private enum Outcome: Sendable {
        case verified(SubtitleWorkReference)
        case unresolved(String)
        case confirmedMiss(String)
        case tentativeMiss(String)
        case failed(identifier: String, message: String)
        case cancelled
    }

    /// lane 熔断时排队等待者的确定性失败；与用户取消（CancellationError）严格区分。
    private struct GateStopped: Error {}

    /// 单端点并发 lane：独立限速闸门 + 全局 AIMD 调速器，任一 lane 被限流全体联动退避。
    @MainActor
    private final class Lane {
        let endpoint: APIEndpoint
        let index: Int
        let policy: Policy
        let gate: RequestGate
        /// 多 lane 时共享全局调速器；单 lane 为 nil，保持既有节奏不叠加。
        let pacer: GlobalPacer?
        var isAlive = true

        init(endpoint: APIEndpoint, index: Int, policy: Policy, progress: Progress?, pacer: GlobalPacer?) {
            self.endpoint = endpoint
            self.index = index
            self.policy = policy
            self.gate = RequestGate(policy: policy, progress: progress)
            self.pacer = pacer
        }

        /// 过本 lane 闸门后再过全局闸，冷却结束附错峰偏移。
        func waitForPermit() async throws {
            guard isAlive else { throw GateStopped() }
            try await gate.waitForPermit()
            guard let pacer else { return }
            while true {
                try Task.checkCancellation()
                guard isAlive else { throw GateStopped() }
                let now = policy.now().timeIntervalSince1970
                let wait = pacer.admit(now: now)
                guard wait > 0 else { return }
                try await policy.sleep(min(wait + pacer.staggerOffset(laneIndex: index), 30))
            }
        }

        func succeeded() {
            gate.succeeded()
            pacer?.succeeded()
        }

        func throttled(retryAfter: Date?, attempt: Int) {
            gate.rateLimited(retryAfter: retryAfter, attempt: attempt)
            guard let pacer else { return }
            let now = policy.now().timeIntervalSince1970
            let deadline: TimeInterval
            if let retryAfter, retryAfter.timeIntervalSince1970.isFinite {
                deadline = max(now, retryAfter.timeIntervalSince1970)
            } else {
                deadline = now + policy.fallbackRetryDelay * pow(2, Double(attempt))
            }
            pacer.throttledUntil(until: deadline, now: now)
        }
    }

    static func canResolve(_ group: SubtitleWorkGroup) -> Bool {
        group.resolvedWork == nil && group.recognitionIssue == nil
            && group.associationIssue == nil && group.detectedSourceID != nil
            && !group.lookupMissed
    }

    @MainActor
    static func resolvePending(in library: SubtitleLibraryStore, api: AsmrAPI,
                               policy: Policy = Policy(minimumRequestInterval: 0.25,
                                                       initialRequestInterval: 0.35,
                                                       maximumConcurrentRequests: 2,
                                                       maximumRateLimitRetries: 2,
                                                       checkpointSize: 25),
                               localWorks: [SubtitleWorkReference]? = nil,
                               progress: Progress? = nil) async -> [String] {
        // 先利用本机已缓存作品做零耗时离线匹配，显著减少远端请求次数。
        let cachedCandidates = localWorks ?? CachedWorkMetadataStore.shared.snapshots.values.map {
            SubtitleWorkReference(workID: $0.workID, sourceID: $0.sourceID, title: $0.title)
        }
        if !cachedCandidates.isEmpty {
            let pendingIDs = Set(library.snapshot.groups.filter(canResolve).compactMap(\.detectedSourceID))
            if !pendingIDs.isEmpty {
                let matchedLocally = cachedCandidates.filter {
                    if let rj = SubtitleRJ.normalized($0.sourceID) { return pendingIDs.contains(rj) }
                    return false
                }
                if !matchedLocally.isEmpty {
                    try? await library.registerVerifiedWorks(matchedLocally)
                }
            }
        }

        let endpoints = api.lookupEndpoints
        let channels = Channels(
            direct: { digits, endpoint in
                do {
                    return .found(try await api.getWork(id: digits, endpoint: endpoint))
                } catch let error as AsmrAPIError {
                    if case .httpStatus(let code, _) = error, code == 404 { return .notFound }
                    throw error
                }
            },
            search: { identifier, endpoint in
                let expression = searchExpression(for: identifier)
                let result = try await api.search(expression: expression, pageSize: 100,
                                                  includeTranslation: false, endpoint: endpoint)
                return SearchPage(works: result.works.map(reference(for:)),
                                  hasNextPage: result.pagination.hasNextPage)
            },
            authoritativeEndpoint: authoritativeEndpoint(in: endpoints))
        return await resolvePending(in: library, policy: policy, progress: progress,
                                    channels: channels, endpoints: endpoints)
    }

    /// 番号权威端点：主站在 lane 清单中时优先；手动固定镜像时以固定端点为权威。
    static func authoritativeEndpoint(in endpoints: [APIEndpoint]) -> APIEndpoint? {
        let official = EndpointID.official.endpoint
        return endpoints.contains(official) ? official : endpoints.first
    }

    static func searchExpression(for input: String) -> String {
        guard let normalized = SubtitleRJ.normalized(input) else { return input }
        let digits = normalized.dropFirst(2)
        // 库内恒定保存 8 位规范 RJ，旧作检索接口需剥去前导双零。
        return digits.hasPrefix("00") ? "RJ" + String(digits.dropFirst(2)) : normalized
    }

    @MainActor
    static func resolvePending(in library: SubtitleLibraryStore, policy: Policy = Policy(),
                               progress: Progress? = nil, search: @escaping Search) async -> [String] {
        await resolvePending(in: library, policy: policy, progress: progress, channels: Channels(
            direct: nil,
            search: { identifier, _ in try await search(identifier) },
            authoritativeEndpoint: nil), endpoints: nil)
    }

    @MainActor
    static func resolvePending(in library: SubtitleLibraryStore, policy: Policy,
                               progress: Progress? = nil, channels: Channels,
                               endpoints: [APIEndpoint]?) async -> [String] {
        guard policy.isValid else { return ["作品匹配的请求间隔或重试配置无效。"] }
        let identifiers = Set(library.snapshot.groups.filter(canResolve).compactMap(\.detectedSourceID)).sorted()
        guard !identifiers.isEmpty, !Task.isCancelled else { return [] }
        var verified: [SubtitleWorkReference] = []
        var issues: [String] = []
        var unresolvedCount = 0
        var unresolvedExamples: [String] = []
        var confirmedMisses: Set<String> = []
        var tentativeMisses: Set<String> = []
        var completed = 0
        var stopped = false
        var saveError: String?
        var pausedForSaving = false
        let laneEndpoints: [APIEndpoint]
        if let endpoints, !endpoints.isEmpty {
            laneEndpoints = endpoints
        } else {
            laneEndpoints = [EndpointID.official.endpoint]
        }
        let pacer = laneEndpoints.count > 1 ? GlobalPacer(policy: policy) : nil
        let lanes = laneEndpoints.enumerated().map { index, endpoint in
            Lane(endpoint: endpoint, index: index, policy: policy, progress: progress, pacer: pacer)
        }
        var queue = identifiers
        var queueIndex = 0
        var rotation = 0
        progress?("匹配进度 0/\(identifiers.count)")

        @MainActor func persistConfirmed() async -> Bool {
            guard !verified.isEmpty else { return true }
            let batch = verified
            // 用户取消仅中止网络请求，已核验结果仍落库保留。
            let commit = Task { @MainActor in try await library.registerVerifiedWorks(batch) }
            do {
                try await commit.value
                verified.removeAll(keepingCapacity: true)
                saveError = nil
                return true
            } catch {
                saveError = "作品匹配结果未保存，字幕仍在本机。\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))"
                return false
            }
        }

        @MainActor func nextIdentifier() -> String? {
            guard queueIndex < queue.count else { return nil }
            let identifier = queue[queueIndex]
            queueIndex += 1
            return identifier
        }

        @MainActor func selectLane() -> Lane? {
            let alive = lanes.filter(\.isAlive)
            guard let earliest = alive.map(\.gate.nextAvailableAt).min() else { return nil }
            // 最早空闲的 lane 优先；并列时轮转发号，避免并列空闲偏向固定 lane。
            let candidates = alive.filter { $0.gate.nextAvailableAt == earliest }
            let lane = candidates[rotation % candidates.count]
            rotation += 1
            return lane
        }

        await withTaskGroup(of: Outcome.self) { tasks in
            @MainActor func spawn() {
                guard !stopped, let identifier = nextIdentifier() else { return }
                guard let lane = selectLane() else {
                    stopped = true
                    tasks.cancelAll()
                    return
                }
                tasks.addTask { await Self.lookup(identifier, channels: channels, lane: lane, policy: policy) }
            }

            for _ in 0..<min(policy.maximumConcurrentRequests, identifiers.count) { spawn() }
            while let outcome = await tasks.next() {
                switch outcome {
                case .verified(let work):
                    verified.append(work)
                    completed += 1
                case .unresolved(let identifier):
                    completed += 1
                    unresolvedCount += 1
                    if unresolvedExamples.count < 3 { unresolvedExamples.append(identifier) }
                case .confirmedMiss(let identifier):
                    completed += 1
                    confirmedMisses.insert(identifier)
                case .tentativeMiss(let identifier):
                    completed += 1
                    tentativeMisses.insert(identifier)
                case .failed(let identifier, let message):
                    if lanes.contains(where: \.isAlive) {
                        // 该 lane 已熔断且仍有可用 lane：任务重新排队，不计完成数。
                        queue.append(identifier)
                    } else {
                        stopped = true
                        if issues.isEmpty { issues.append(message) }
                        tasks.cancelAll()
                    }
                case .cancelled:
                    stopped = true
                    tasks.cancelAll()
                }
                progress?(stopped
                          ? "匹配已暂停 · 匹配进度 \(completed)/\(identifiers.count)"
                          : "匹配进度 \(completed)/\(identifiers.count)")
                if Task.isCancelled { stopped = true; tasks.cancelAll() }
                if !stopped, verified.count >= policy.checkpointSize, !(await persistConfirmed()) {
                    pausedForSaving = true
                    stopped = true
                    tasks.cancelAll()
                }
                if Task.isCancelled { stopped = true; tasks.cancelAll() }
                if !stopped { spawn() }
            }
        }

        // 复核复用主匹配的闸门、退避与错误分类，不另起不受冷却约束的请求。
        if !stopped, !tentativeMisses.isEmpty, let authoritative = channels.authoritativeEndpoint, !Task.isCancelled {
            let lane = lanes.first { $0.endpoint == authoritative }
                ?? Lane(endpoint: authoritative, index: lanes.count, policy: policy, progress: progress, pacer: pacer)
            let pending = tentativeMisses.sorted()
            for (index, identifier) in pending.enumerated() {
                guard !Task.isCancelled else { stopped = true; break }
                guard lane.isAlive else {
                    issues.append(NeiroLocalization.string("权威端点暂不可用，复核已暂停；请稍后继续匹配。"))
                    stopped = true
                    break
                }
                progress?(String(format: NeiroLocalization.string("复核未收录作品 %lld/%lld"), index, pending.count))
                let outcome = await lookup(identifier, channels: channels, lane: lane, policy: policy)
                switch outcome {
                case .verified(let work): verified.append(work)
                case .confirmedMiss(let identifier): confirmedMisses.insert(identifier)
                case .unresolved(let identifier), .tentativeMiss(let identifier):
                    unresolvedCount += 1
                    if unresolvedExamples.count < 3 { unresolvedExamples.append(identifier) }
                case .failed(_, let message):
                    issues.append(message)
                    stopped = true
                case .cancelled:
                    stopped = true
                }
                if verified.count >= policy.checkpointSize, !(await persistConfirmed()) {
                    pausedForSaving = true
                    stopped = true
                }
                if stopped { break }
            }
        }

        if !stopped { progress?("匹配进度 \(completed)/\(identifiers.count)") }
        if !confirmedMisses.isEmpty, !Task.isCancelled {
            do {
                try await library.markLookupMisses(sourceIDs: confirmedMisses)
            } catch {
                issues.append("未收录标记未保存：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))")
            }
        }
        _ = await persistConfirmed()
        if let saveError { issues.append(saveError) }
        else if pausedForSaving {
            issues.append("保存时暂停了后续匹配，已确认结果现已保存；可继续匹配其余作品。")
        }
        if unresolvedCount > 0 {
            issues.append("\(unresolvedCount) 个作品尚待手动关联 \(unresolvedExamples.sorted().joined(separator: " "))")
        }
        if confirmedMisses.count > 0 {
            issues.append(String(format: NeiroLocalization.string("%lld 个作品未在目录中找到，已跳过，可重试或手动关联。"),
                                 confirmedMisses.count))
        }
        if stopped { progress?("匹配已暂停 · 匹配进度 \(completed)/\(identifiers.count)") }
        return issues
    }

    /// 规范 RJ 的 8 位数字正文；直查用它作为目录数字 ID。
    static func directIdentifier(_ identifier: String) -> Int? {
        guard identifier.hasPrefix("RJ"), identifier.count == 10 else { return nil }
        return Int(identifier.dropFirst(2))
    }

    @MainActor
    private static func lookup(_ identifier: String, channels: Channels,
                               lane: Lane, policy: Policy) async -> Outcome {
        var attempt = 0
        while true {
            do {
                try await lane.waitForPermit()
                if let direct = channels.direct, let digits = directIdentifier(identifier) {
                    let outcome = try await direct(digits, lane.endpoint)
                    switch outcome {
                    case .found(let work):
                        try Task.checkCancellation()
                        lane.succeeded()
                        if SubtitleRJ.normalized(work.sourceId) == identifier {
                            return .verified(reference(for: work))
                        }
                        // 作品数字 ID 与 RJ 不一致时改走 RJ 搜索复核。
                        try await lane.waitForPermit()
                    case .notFound:
                        try Task.checkCancellation()
                        lane.succeeded()
                        // 数字 ID 返回 404 时改走 RJ 搜索，避免仅在搜索索引下可见的作品漏匹配。
                        try await lane.waitForPermit()
                    case .unsupported:
                        try await lane.waitForPermit()
                    }
                }
                let page = try await channels.search(identifier, lane.endpoint)
                try Task.checkCancellation()
                lane.succeeded()
                let exact = page.works.filter { SubtitleRJ.normalized($0.sourceID) == identifier }
                // RJ 是唯一番号：唯一精确命中即为确认结果，翻页的模糊匹配不影响。
                if exact.count == 1, let work = exact.first { return .verified(work) }
                if exact.isEmpty, !page.hasNextPage {
                    if let authoritative = channels.authoritativeEndpoint {
                        return lane.endpoint == authoritative
                            ? .confirmedMiss(identifier) : .tentativeMiss(identifier)
                    }
                    return .unresolved(identifier)
                }
                return .unresolved(identifier)
            } catch is GateStopped {
                // 本 lane 已在排队期间熔断：任务原样交还，由其余 lane 继续或整体暂停。
                return .failed(identifier: identifier,
                               message: "\(identifier)：作品匹配已暂停，已导入字幕和待关联作品会保留。")
            } catch {
                if Task.isCancelled || error is CancellationError { return .cancelled }
                if let apiError = error as? AsmrAPIError, case .rateLimited(let retryAfter) = apiError {
                    lane.throttled(retryAfter: retryAfter, attempt: attempt)
                    if attempt < policy.maximumRateLimitRetries { attempt += 1; continue }
                    lane.gate.stop()
                    lane.isAlive = false
                    return .failed(identifier: identifier,
                                   message: "\(identifier)：服务持续限流，已重试 \(policy.maximumRateLimitRetries) 次，匹配已暂停；已确认结果会保留，可稍后继续匹配。")
                }
                // 固定端点请求不做镜像回退：仅传输与 5xx 视为瞬态并快速重试，
                // 其余（认证、解码、业务异常）立即熔断本 lane，任务交还其他 lane。
                let transient: Bool
                if let apiError = error as? AsmrAPIError {
                    switch apiError {
                    case .transport: transient = true
                    case .httpStatus(let code, _) where (500..<600).contains(code): transient = true
                    default: transient = false
                    }
                } else {
                    transient = false
                }
                if transient, attempt < policy.laneRetryLimit {
                    attempt += 1
                    try? await policy.sleep(min(Double(attempt), 2))
                    continue
                }
                lane.gate.stop()
                lane.isAlive = false
                return .failed(identifier: identifier,
                               message: "\(identifier)：作品匹配已暂停，已导入字幕和待关联作品会保留。\(NetworkErrorText.message(for: error, fallback: "操作失败，请稍后重试"))")
            }
        }
    }

    @MainActor
    private final class RequestGate {
        private let policy: Policy
        private let progress: Progress?
        private var requestInterval: TimeInterval
        private var lastRequestAt = Date.distantPast
        private var nextRequestAt = Date.distantPast
        private var cooldownUntil = Date.distantPast
        private var lastWaitMessage: String?
        private var successfulRequests = 0
        private var hasBeenRateLimited = false

        init(policy: Policy, progress: Progress?) {
            self.policy = policy
            self.progress = progress
            requestInterval = policy.initialRequestInterval ?? policy.minimumRequestInterval
        }

        var nextAvailableAt: Date { max(nextRequestAt, cooldownUntil) }

        func waitForPermit() async throws {
            while true {
                guard !stopped else { throw GateStopped() }
                try Task.checkCancellation()
                let now = policy.now()
                let remaining = max(nextRequestAt, cooldownUntil).timeIntervalSince(now)
                guard remaining > 0 else {
                    lastRequestAt = now
                    nextRequestAt = now.addingTimeInterval(requestInterval)
                    lastWaitMessage = nil
                    return
                }
                if cooldownUntil > now {
                    let message = "服务限流，等待 \(String(format: "%.0f", ceil(cooldownUntil.timeIntervalSince(now)))) 秒后继续匹配…"
                    if message != lastWaitMessage { progress?(message); lastWaitMessage = message }
                }
                // 唤醒后重新核对共享截止时间，防止并发限流已将其延后。
                try await policy.sleep(min(remaining, 30))
            }
        }

        private var stopped = false

        /// 熔断本 lane：排队等待者立即确定性失败，任务重新排队给其余 lane。
        func stop() { stopped = true }

        func succeeded() {
            guard policy.initialRequestInterval != nil, !hasBeenRateLimited else { return }
            successfulRequests += 1
            guard successfulRequests >= 8 else { return }
            successfulRequests = 0
            requestInterval = max(policy.minimumRequestInterval, requestInterval * 0.8)
            nextRequestAt = min(nextRequestAt, lastRequestAt.addingTimeInterval(requestInterval))
        }

        func rateLimited(retryAfter: Date?, attempt: Int) {
            if let initialInterval = policy.initialRequestInterval {
                // 一旦出现限流响应即结束本轮加速，涵盖在途请求。
                hasBeenRateLimited = true
                requestInterval = min(30, max(initialInterval, requestInterval * 2))
                nextRequestAt = max(nextRequestAt, lastRequestAt.addingTimeInterval(requestInterval))
            }
            let now = policy.now()
            let deadline: Date
            if let retryAfter, retryAfter.timeIntervalSince1970.isFinite { deadline = max(now, retryAfter) }
            else { deadline = now.addingTimeInterval(policy.fallbackRetryDelay * pow(2, Double(attempt))) }
            cooldownUntil = max(cooldownUntil, deadline)
        }
    }

    static func reference(for work: Work) -> SubtitleWorkReference {
        SubtitleWorkReference(workID: work.id, sourceID: work.sourceId, title: work.title)
    }
}
