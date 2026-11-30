import AVFoundation
import Foundation

// MARK: - 播放恢复决策
// 错误按 loader、URLError、底层错误链依次分类；未知 AVError 保守放弃，不猜测错误语义。

/// 提供与墙钟调整无关的单调时间，单位为秒。
protocol PlaybackRecoveryClock: Sendable {
    /// 异常的非有限时间会使本次恢复放弃，不写入预算窗口。
    func now() -> TimeInterval
}

/// 使用系统运行时间度量恢复预算，避免用户改表影响。
struct PlaybackRecoveryMonotonicClock: PlaybackRecoveryClock {
    func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
}

/// 为恢复请求提供附加延迟，单位为秒。
protocol PlaybackRecoveryJitterProvider: Sendable {
    /// attempt 从 1 起；返回值由策略按配置钳制。
    func jitter(forAttempt attempt: Int) -> TimeInterval
}

/// 固定映射 jitter（测试用）：按 attempt 返回预设值，缺省返回 0。
struct PlaybackRecoveryFixedJitter: PlaybackRecoveryJitterProvider {
    private let values: [Int: TimeInterval]
    init(_ values: [Int: TimeInterval] = [:]) { self.values = values }
    func jitter(forAttempt attempt: Int) -> TimeInterval { values[attempt] ?? 0 }
}

/// 限定重建次数、总预算与延迟；时间字段均以秒计，零次重建表示禁用。
struct PlaybackRecoveryPolicyConfig: Sendable, Equatable {
    let maxAutoRebuilds: Int
    let totalBudgetSeconds: TimeInterval
    let baseDelaySeconds: TimeInterval
    let maxJitterSeconds: TimeInterval

    static let `default` = PlaybackRecoveryPolicyConfig(
        maxAutoRebuilds: 1,
        totalBudgetSeconds: 15,
        baseDelaySeconds: 1.5,
        maxJitterSeconds: 5)

    /// 各字段独立规范化：次数钳制到合法范围，非法预算取 15 秒，非法延迟归零。
    init(maxAutoRebuilds: Int,
         totalBudgetSeconds: TimeInterval,
         baseDelaySeconds: TimeInterval,
         maxJitterSeconds: TimeInterval) {
        let safeMax = (0...10).contains(maxAutoRebuilds) ? maxAutoRebuilds
            : (maxAutoRebuilds < 0 ? 0 : 10)
        self.maxAutoRebuilds = safeMax
        self.totalBudgetSeconds = Self.isPositiveFinite(totalBudgetSeconds) ? totalBudgetSeconds : 15
        self.baseDelaySeconds = Self.isNonNegativeFinite(baseDelaySeconds) ? baseDelaySeconds : 0
        self.maxJitterSeconds = Self.isNonNegativeFinite(maxJitterSeconds) ? maxJitterSeconds : 0
    }

    /// 钳制注入 jitter 到 [0, maxJitterSeconds]；非有限（NaN/infinity）或负值视为 0。
    func clampJitter(_ value: TimeInterval) -> TimeInterval {
        guard value.isFinite, value > 0 else { return 0 }
        return Swift.min(value, maxJitterSeconds)
    }

    private static func isPositiveFinite(_ x: TimeInterval) -> Bool { x.isFinite && x > 0 }
    private static func isNonNegativeFinite(_ x: TimeInterval) -> Bool { x.isFinite && x >= 0 }
}

/// 错误可观测分类（仅基于可靠类型，不猜测）。
enum PlaybackRecoveryErrorClass: Sendable, Equatable {
    /// typed loader 错误中已知可恢复者（5xx/transport/格式等）。
    case recoverableLoader
    /// typed loader 错误中明确不可恢复者（鉴权/非法 URL/取消等）。
    case nonRecoverableLoader
    /// 白名单内的瞬态 URLError，可尝试重建。
    case network
    /// 未识别原因不尝试恢复；不从日志或未知 AVError 猜测可恢复性。
    case unknown
}

/// 重建决策结果：策略只产出此值，不执行真实重建。
enum PlaybackRecoveryDecision: Sendable, Equatable {
    /// 放弃自动重建（不可恢复错误 / 次数耗尽 / 预算耗尽 / 已取消）。
    case giveUp
    /// 规划一次重建：attempt 为本次重建序号（从 1 起），delaySeconds = 基础 + jitter。
    case scheduleRebuild(attempt: Int, delaySeconds: TimeInterval)
}

/// 保存失败时的轨道身份、播放位置和意图，供延迟重建前重新校验。
/// generation 与跨镜像稳定键均为值快照，不保证延迟结束后仍有效。
struct PlaybackRecoveryRequest: Sendable, Equatable {
    /// 缓存/恢复身份（跨镜像稳定）；同时作为 policy 窗口隔离键。
    let trackKey: AudioCacheKey
    /// 轨道稳定 id（AudioTrack.id）：重建前二次校验当前轨与失败轨一致，防迟到误配。
    let trackID: String
    /// 失败时刻的播放位置（秒），重建后恢复 seek 目标。构造时规范化：非 finite 或负数归 0。
    let position: Double
    let wantsToPlay: Bool
    /// 失败时刻的 playbackGeneration 值快照（非引用）；重建前与当前 generation 比对守卫。
    let generationSnapshot: Int

    /// 构造并规范化 position：非 finite 或负数归 0，防 NaN/负 seek 目标污染重建。
    init(trackKey: AudioCacheKey,
         trackID: String,
         position: Double,
         wantsToPlay: Bool,
         generationSnapshot: Int) {
        self.trackKey = trackKey
        self.trackID = trackID
        self.position = (position.isFinite && position >= 0) ? position : 0
        self.wantsToPlay = wantsToPlay
        self.generationSnapshot = generationSnapshot
    }
}

/// 单个 trackKey 的累计窗口（按 AudioCacheKey 隔离）。
struct PlaybackRecoveryTrackWindow: Sendable, Equatable {
    let trackKey: AudioCacheKey
    /// 已规划的自动重建次数（成功提报 scheduleRebuild 即递增）。
    var rebuildsUsed: Int
    /// 窗口起点时间戳（首次评估该 track 时以 clock.now 记录），用于**真实经过时间**预算判定。
    var startedAt: TimeInterval

    init(trackKey: AudioCacheKey, startedAt: TimeInterval) {
        self.trackKey = trackKey
        self.rebuildsUsed = 0
        self.startedAt = startedAt
    }
}

/// 按轨道隔离恢复预算，只产生决策，由调用方执行重建。
/// 时钟与抖动提供者在锁内调用，不得阻塞或重入策略。
// SAFETY: 可变 windows 与 cancelled 全部在同一锁内访问；配置只读，抖动提供者遵守 Sendable 契约。
final class PlaybackRecoveryPolicy: @unchecked Sendable {

    /// underlying 递归剥离最大深度，防恶意/环状 NSError 自引用无限递归。
    static let maxUnderlyingDepth = 8

    private let config: PlaybackRecoveryPolicyConfig
    private let jitterProvider: PlaybackRecoveryJitterProvider
    private let lock = NSLock()
    private var windows: [AudioCacheKey: PlaybackRecoveryTrackWindow] = [:]
    private var cancelled = false

    init(config: PlaybackRecoveryPolicyConfig = .default,
         jitterProvider: PlaybackRecoveryJitterProvider = PlaybackRecoveryFixedJitter()) {
        self.config = config
        self.jitterProvider = jitterProvider
    }

    // MARK: - 错误分类（纯函数，仅基于可靠可观测类型）

    /// 把任意错误分类为可观测类别。严格类型匹配：不解析日志、不猜测 HTTP 状态。
    /// underlying 递归带深度上限与访问集，防 NSError 自引用无限递归。
    static func classify(error: Error) -> PlaybackRecoveryErrorClass {
        classify(error: error, depth: 0, visited: [])
    }

    private static func classify(error: Error,
                                 depth: Int,
                                 visited: Set<ObjectIdentifier>) -> PlaybackRecoveryErrorClass {
        if let loaderError = error as? AudioCacheResourceLoaderError {
            return AudioResourceHTTPPolicy.shouldRetry(loaderError)
                ? .recoverableLoader
                : .nonRecoverableLoader
        }
        if let urlError = error as? URLError {
            return classifyURLError(urlError)
        }
        // 先检查底层错误，避免 AVError 包装的可恢复网络原因被当作未知错误。
        if depth < maxUnderlyingDepth {
            let nsError = error as NSError
            let identity = ObjectIdentifier(nsError)
            if !visited.contains(identity),
               let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
                var nextVisited = visited
                nextVisited.insert(identity)
                return classify(error: underlying, depth: depth + 1, visited: nextVisited)
            }
        }
        // 没有可识别底层原因的 AVError 不推测为可恢复。
        if error is AVError {
            return .unknown
        }
        return .unknown
    }

    /// URLError 分类：只把**明确瞬态、再试可能恢复**的网络错误归为可恢复；
    /// 取消/非法 URL/文件不存在等归 unknown（不触发自动重建）。不臆造 code。
    private static func classifyURLError(_ error: URLError) -> PlaybackRecoveryErrorClass {
        switch error.code {
        case .timedOut,
             .cannotFindHost,
             .cannotConnectToHost,
             .networkConnectionLost,
             .notConnectedToInternet,
             .dnsLookupFailed:
            return .network
        case .cancelled,
             .badURL,
             .unsupportedURL,
             .fileDoesNotExist:
            return .unknown
        default:
            return .unknown
        }
    }

    // MARK: - 决策（核心，真实经过时间预算）

    /// 按真实经过时间与候选延迟之和检查预算，等于边界时仍允许重建。
    /// 只累计重建次数，不把计划等待时长当作真实经过时间。
    func evaluate(trackKey: AudioCacheKey,
                  error: Error,
                  clock: PlaybackRecoveryClock) -> PlaybackRecoveryDecision {
        let errorClass = Self.classify(error: error)

        lock.lock()
        defer { lock.unlock() }

        if cancelled { return .giveUp }

        // 不可恢复类别（含 unknown）直接放弃，不创建/不消耗窗口。
        switch errorClass {
        case .nonRecoverableLoader, .unknown:
            return .giveUp
        case .recoverableLoader, .network:
            break
        }

        // 读取时钟。now 非 finite（NaN/infinity）时无法可靠度量经过时间，保守放弃，
        // 且不以非 finite 值污染窗口 startedAt。
        let now = clock.now()
        guard now.isFinite else { return .giveUp }

        var window = windows[trackKey] ?? PlaybackRecoveryTrackWindow(trackKey: trackKey, startedAt: now)

        guard window.rebuildsUsed < config.maxAutoRebuilds else {
            windows[trackKey] = window
            return .giveUp
        }

        // 异常时钟回退按零经过时间处理，避免负值扩大预算。
        let realElapsed = Swift.max(0, now - window.startedAt)

        let attempt = window.rebuildsUsed + 1
        let jitter = config.clampJitter(jitterProvider.jitter(forAttempt: attempt))
        let candidateDelay = config.baseDelaySeconds + jitter

        guard realElapsed + candidateDelay <= config.totalBudgetSeconds else {
            windows[trackKey] = window
            return .giveUp
        }

        window.rebuildsUsed = attempt
        windows[trackKey] = window

        return .scheduleRebuild(attempt: attempt, delaySeconds: candidateDelay)
    }

    /// 策略仅使用轨道键隔离预算，其他快照由调用方用于重建守卫和恢复。
    func evaluate(request: PlaybackRecoveryRequest,
                  error: Error,
                  clock: PlaybackRecoveryClock) -> PlaybackRecoveryDecision {
        evaluate(trackKey: request.trackKey, error: error, clock: clock)
    }

    // MARK: - 取消 / 重置

    /// 幂等取消：取消后所有 trackKey 的后续提报一律 giveUp。
    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    /// 清除该轨道的次数与起点，不解除全局取消状态。
    func resetWindow(for trackKey: AudioCacheKey) {
        lock.lock()
        windows.removeValue(forKey: trackKey)
        lock.unlock()
    }

    /// 清空全部 track 窗口并解除取消状态，回到初始。
    func reset() {
        lock.lock()
        windows.removeAll()
        cancelled = false
        lock.unlock()
    }

    func window(for trackKey: AudioCacheKey) -> PlaybackRecoveryTrackWindow? {
        lock.lock()
        defer { lock.unlock() }
        return windows[trackKey]
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

// MARK: - 重建守卫纯决策（可单测，不依赖播放器私有状态）

/// 延迟重建前核对任务 token、播放代次、轨道身份与队列索引，失配即放弃。
/// 取消由当前 token 判定，不能用失败时捕获的播放意图代替任务有效性。
enum RecoveryRebuildGuard {
    /// 守卫输入（均为失败时刻快照或当前可观测值）。
    struct Input: Equatable {
        /// 调度时捕获的 token；与当前 token 比对，失配说明已被取消/被新任务取代。
        let scheduledToken: UInt64
        let currentToken: UInt64
        let generationSnapshot: Int
        let currentGeneration: Int
        let trackID: String
        /// 当前 trackID（nil 表示当前无轨）。
        let currentTrackID: String?
        let trackKey: AudioCacheKey
        /// 当前 AudioCacheKey（nil 表示当前轨无缓存身份）。
        let currentTrackKey: AudioCacheKey?
        let queueIndexValid: Bool
    }

    static func shouldRebuild(_ input: Input) -> Bool {
        guard input.scheduledToken == input.currentToken else { return false }
        guard input.generationSnapshot == input.currentGeneration else { return false }
        guard input.currentTrackID == input.trackID else { return false }
        guard input.currentTrackKey == input.trackKey else { return false }
        guard input.queueIndexValid else { return false }
        return true
    }
}
