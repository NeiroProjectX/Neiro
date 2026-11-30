import AVFoundation
import Foundation
import XCTest
@testable import Neiro

// MARK: - 播放重建策略测试
// 注入时钟与 jitter，验证错误分类、重建预算、窗口隔离与递归防护，不执行播放器重建。
// AVError 保守归 unknown；只对可靠来源和明确瞬态 URLError 自动重建。

/// 可推进的测试时钟，用于验证真实经过时间预算。
private final class MutableClock: PlaybackRecoveryClock, @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval
    init(_ start: TimeInterval) { value = start }
    func now() -> TimeInterval { lock.lock(); defer { lock.unlock() }; return value }
    func advance(by delta: TimeInterval) { lock.lock(); value += delta; lock.unlock() }
    func set(_ v: TimeInterval) { lock.lock(); value = v; lock.unlock() }
}

final class PlaybackRecoveryPolicyTests: XCTestCase {

    private func makeKey(_ id: Int) -> AudioCacheKey {
        AudioCacheKey(workId: id, hash: "100/200")!
    }

    private func makePolicy(jitter: [Int: TimeInterval] = [:]) -> PlaybackRecoveryPolicy {
        PlaybackRecoveryPolicy(
            config: .default,
            jitterProvider: PlaybackRecoveryFixedJitter(jitter))
    }

    // MARK: - 错误分类：可靠来源（typed loader / URLError）

    func testClassifyRecoverableLoader() {
        XCTAssertEqual(
            PlaybackRecoveryPolicy.classify(error: AudioCacheResourceLoaderError.httpStatus(503)),
            .recoverableLoader)
        XCTAssertEqual(
            PlaybackRecoveryPolicy.classify(error: AudioCacheResourceLoaderError.malformedResponse),
            .recoverableLoader)
    }

    func testClassifyNonRecoverableLoader() {
        XCTAssertEqual(
            PlaybackRecoveryPolicy.classify(error: AudioCacheResourceLoaderError.unauthorized(403)),
            .nonRecoverableLoader)
        XCTAssertEqual(
            PlaybackRecoveryPolicy.classify(error: AudioCacheResourceLoaderError.invalidSourceURL),
            .nonRecoverableLoader)
        XCTAssertEqual(
            PlaybackRecoveryPolicy.classify(error: AudioCacheResourceLoaderError.cancelled),
            .nonRecoverableLoader)
    }

    func testClassifyURLErrorRecoverableWhitelist() {
        // 明确瞬态可恢复 → network。
        for code: URLError.Code in [
            .timedOut, .cannotFindHost, .cannotConnectToHost,
            .networkConnectionLost, .notConnectedToInternet, .dnsLookupFailed
        ] {
            XCTAssertEqual(
                PlaybackRecoveryPolicy.classify(error: URLError(code)),
                .network,
                "URLError \(code) 应为可恢复 network")
        }
    }

    func testClassifyURLErrorNonRecoverableAsUnknown() {
        // 取消/非法 URL/本地文件缺失等 → unknown，不触发重建。
        for code: URLError.Code in [
            .cancelled, .badURL, .unsupportedURL, .fileDoesNotExist
        ] {
            XCTAssertEqual(
                PlaybackRecoveryPolicy.classify(error: URLError(code)),
                .unknown,
                "URLError \(code) 不应触发重建")
        }
    }

    /// 未白名单的 URLError code（如 userAuthenticationRequired）→ 保守 unknown。
    func testClassifyURLErrorUnlistedIsUnknown() {
        XCTAssertEqual(
            PlaybackRecoveryPolicy.classify(error: URLError(.userAuthenticationRequired)),
            .unknown)
    }

    // MARK: - 错误分类：unknown 不猜（含 AVError 保守归 unknown）

    func testClassifyUnknownIsConservative() {
        struct MysteryError: Error {}
        XCTAssertEqual(PlaybackRecoveryPolicy.classify(error: MysteryError()), .unknown)
        // 带看似 HTTP 的描述但非 loader/URLError → 仍 unknown，不当 HTTP 状态。
        let fakeStatus = NSError(
            domain: "SomeOtherDomain", code: 999,
            userInfo: [NSLocalizedDescriptionKey: "status 500"])
        XCTAssertEqual(PlaybackRecoveryPolicy.classify(error: fakeStatus), .unknown)
    }

    /// AVError 保守归 unknown，不直接自动重建。
    /// 用真实构造的 AVError 值，不依赖任何具体可恢复 case 名。
    func testClassifyAVErrorIsUnknown() {
        let avError = AVError(.unknown)
        XCTAssertEqual(PlaybackRecoveryPolicy.classify(error: avError), .unknown)
    }

    // MARK: - underlying 递归剥离 + 环路/深度防护

    func testClassifyUnwrapsURLErrorUnderlying() {
        let wrapper = NSError(
            domain: "Wrapper", code: 42,
            userInfo: [NSUnderlyingErrorKey: URLError(.cannotFindHost)])
        XCTAssertEqual(PlaybackRecoveryPolicy.classify(error: wrapper), .network)
    }

    func testClassifyUnwrapsLoaderUnderlying() {
        let wrapper = NSError(
            domain: "Wrapper", code: 7,
            userInfo: [NSUnderlyingErrorKey: AudioCacheResourceLoaderError.httpStatus(502)])
        XCTAssertEqual(PlaybackRecoveryPolicy.classify(error: wrapper), .recoverableLoader)
    }

    /// AVError 包装 URLError：underlying 递归须**先于** AVError 兜底执行，
    /// 剥出内层可恢复 URLError（否则被 AVError→unknown 吞掉）。
    /// 用带 NSUnderlyingErrorKey 的 AVFoundationErrorDomain NSError 模拟 AVError 包装网络错误。
    func testClassifyAVErrorWrappingURLErrorUnwrapsToNetwork() {
        let avWrappingURL = NSError(
            domain: AVFoundationErrorDomain,
            code: AVError.Code.unknown.rawValue,
            userInfo: [NSUnderlyingErrorKey: URLError(.timedOut)])
        // 递归顺序：direct URLError 不命中（顶层是 AVError 域）→ underlying 递归剥出 URLError → network。
        XCTAssertEqual(
            PlaybackRecoveryPolicy.classify(error: avWrappingURL),
            .network,
            "AVError 包装的 URLError 应被 underlying 递归剥出，不被 AVError 分支吞掉")
    }

    func testClassifyUnwrapsNestedUnderlying() {
        let inner = NSError(
            domain: "Inner", code: 1,
            userInfo: [NSUnderlyingErrorKey: URLError(.timedOut)])
        let outer = NSError(
            domain: "Outer", code: 2,
            userInfo: [NSUnderlyingErrorKey: inner])
        XCTAssertEqual(PlaybackRecoveryPolicy.classify(error: outer), .network)
    }

    /// 自引用环状 NSError：underlyingError 指向自身，须靠访问集/深度上限终止，不死循环。
    func testClassifySelfReferentialUnderlyingTerminates() {
        let selfRef = SelfReferentialError()
        selfRef.underlying = selfRef
        // 不崩溃、不挂起，最终归 unknown（无可识别类型）。
        XCTAssertEqual(PlaybackRecoveryPolicy.classify(error: selfRef), .unknown)
    }

    /// 超深链（长度 > maxUnderlyingDepth）：即使末端是 URLError，越过深度上限也停在 unknown，
    /// 不再继续剥离（深度防护优先于可恢复识别，防对抗性构造放大栈）。
    func testClassifyDeepChainStopsAtDepthLimit() {
        var current: Error = URLError(.timedOut)
        // 构造长度 = maxDepth + 2 的包裹链，URLError 埋在最底。
        for i in 0...(PlaybackRecoveryPolicy.maxUnderlyingDepth + 1) {
            current = NSError(domain: "L\(i)", code: i,
                              userInfo: [NSUnderlyingErrorKey: current])
        }
        XCTAssertEqual(PlaybackRecoveryPolicy.classify(error: current), .unknown)
    }

    // MARK: - 次数预算（默认最多 1 次）

    func testFirstRecoverableSchedulesAttempt1() {
        let policy = makePolicy()
        let clock = MutableClock(0)
        XCTAssertEqual(
            policy.evaluate(trackKey: makeKey(1), error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5))
        XCTAssertEqual(policy.window(for: makeKey(1))?.rebuildsUsed, 1)
    }

    func testSecondRecoverableGivesUpAfterMaxUsed() {
        let policy = makePolicy()
        let clock = MutableClock(0)
        let key = makeKey(1)
        _ = policy.evaluate(trackKey: key, error: URLError(.timedOut), clock: clock)
        XCTAssertEqual(
            policy.evaluate(trackKey: key, error: URLError(.timedOut), clock: clock),
            .giveUp)
        XCTAssertEqual(policy.window(for: key)?.rebuildsUsed, 1)
    }

    func testNonRecoverableGivesUpWithoutWindow() {
        let policy = makePolicy()
        let clock = MutableClock(0)
        let key = makeKey(1)
        XCTAssertEqual(
            policy.evaluate(trackKey: key, error: AudioCacheResourceLoaderError.unauthorized(401), clock: clock),
            .giveUp)
        XCTAssertNil(policy.window(for: key), "不可恢复错误不创建窗口")
    }

    func testUnknownGivesUp() {
        let policy = makePolicy()
        let clock = MutableClock(0)
        struct MysteryError: Error {}
        XCTAssertEqual(
            policy.evaluate(trackKey: makeKey(1), error: MysteryError(), clock: clock),
            .giveUp)
    }

    // MARK: - 真实经过时间预算（用可变时钟推进，而非累计 delay）

    /// 时间未耗尽：允许多次重建（放宽次数上限，专测时间维度）。
    func testWithinRealElapsedBudgetAllows() {
        let policy = PlaybackRecoveryPolicy(
            config: PlaybackRecoveryPolicyConfig(
                maxAutoRebuilds: 5, totalBudgetSeconds: 15,
                baseDelaySeconds: 1.5, maxJitterSeconds: 0),
            jitterProvider: PlaybackRecoveryFixedJitter())
        let clock = MutableClock(1000)
        let key = makeKey(1)
        // realElapsed 0 + delay 1.5 <= 15 → schedule。
        XCTAssertEqual(
            policy.evaluate(trackKey: key, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5))
    }

    /// 真实经过时间推进到使 realElapsed + delay > budget → giveUp（时钟驱动，非 delay 累计）。
    func testRealElapsedExhaustsBudgetViaClockAdvance() {
        let policy = PlaybackRecoveryPolicy(
            config: PlaybackRecoveryPolicyConfig(
                maxAutoRebuilds: 5, totalBudgetSeconds: 15,
                baseDelaySeconds: 1.5, maxJitterSeconds: 0),
            jitterProvider: PlaybackRecoveryFixedJitter())
        let clock = MutableClock(1000)
        let key = makeKey(1)
        // 首次：realElapsed 0 + 1.5 <= 15 → schedule。
        XCTAssertEqual(
            policy.evaluate(trackKey: key, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5))
        // 推进真实时间 14s：realElapsed 14 + 1.5 = 15.5 > 15 → giveUp（时间预算耗尽）。
        clock.advance(by: 14)
        XCTAssertEqual(
            policy.evaluate(trackKey: key, error: URLError(.timedOut), clock: clock),
            .giveUp)
    }

    /// 边界：realElapsed + delay 恰好 == budget → 允许（合同：等于允许）。
    func testBudgetBoundaryEqualAllows() {
        let policy = PlaybackRecoveryPolicy(
            config: PlaybackRecoveryPolicyConfig(
                maxAutoRebuilds: 5, totalBudgetSeconds: 15,
                baseDelaySeconds: 1.5, maxJitterSeconds: 0),
            jitterProvider: PlaybackRecoveryFixedJitter())
        let clock = MutableClock(0)
        let key = makeKey(1)
        _ = policy.evaluate(trackKey: key, error: URLError(.timedOut), clock: clock)
        // 推进到 realElapsed 13.5：13.5 + 1.5 = 15.0 == budget → 允许。
        clock.advance(by: 13.5)
        XCTAssertEqual(
            policy.evaluate(trackKey: key, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 2, delaySeconds: 1.5))
    }

    /// 边界：realElapsed + delay 略超 budget → 放弃。
    func testBudgetBoundaryOverGivesUp() {
        let policy = PlaybackRecoveryPolicy(
            config: PlaybackRecoveryPolicyConfig(
                maxAutoRebuilds: 5, totalBudgetSeconds: 15,
                baseDelaySeconds: 1.5, maxJitterSeconds: 0),
            jitterProvider: PlaybackRecoveryFixedJitter())
        let clock = MutableClock(0)
        let key = makeKey(1)
        _ = policy.evaluate(trackKey: key, error: URLError(.timedOut), clock: clock)
        // realElapsed 13.6 + 1.5 = 15.1 > 15 → 放弃。
        clock.advance(by: 13.6)
        XCTAssertEqual(
            policy.evaluate(trackKey: key, error: URLError(.timedOut), clock: clock),
            .giveUp)
    }

    /// 时间倒退：now < startedAt 时 realElapsed clamp 0，不产生负经过时间误判。
    func testClockGoingBackwardClampsElapsedToZero() {
        let policy = PlaybackRecoveryPolicy(
            config: PlaybackRecoveryPolicyConfig(
                maxAutoRebuilds: 5, totalBudgetSeconds: 15,
                baseDelaySeconds: 1.5, maxJitterSeconds: 0),
            jitterProvider: PlaybackRecoveryFixedJitter())
        let clock = MutableClock(1000)
        let key = makeKey(1)
        _ = policy.evaluate(trackKey: key, error: URLError(.timedOut), clock: clock)
        // 时钟倒退到 500（< startedAt 1000）：realElapsed clamp 0 → 0 + 1.5 <= 15 允许。
        clock.set(500)
        XCTAssertEqual(
            policy.evaluate(trackKey: key, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 2, delaySeconds: 1.5))
    }

    /// clock.now() 非 finite（NaN/infinity）：无法可靠度量经过时间，保守 giveUp，
    /// 且不以非 finite 值污染窗口 startedAt（后续正常时钟仍可重建）。
    func testNonFiniteClockGivesUp() {
        let policy = makePolicy()
        let key = makeKey(1)
        // NaN 时钟 → giveUp，不建窗口。
        let nanClock = MutableClock(.nan)
        XCTAssertEqual(
            policy.evaluate(trackKey: key, error: URLError(.timedOut), clock: nanClock),
            .giveUp)
        XCTAssertNil(policy.window(for: key), "非 finite 时钟不建窗口")
        // infinity 时钟 → giveUp。
        let infClock = MutableClock(.infinity)
        XCTAssertEqual(
            policy.evaluate(trackKey: key, error: URLError(.timedOut), clock: infClock),
            .giveUp)
        // 换回正常时钟仍可重建（前面的非 finite 未污染状态）。
        let goodClock = MutableClock(0)
        XCTAssertEqual(
            policy.evaluate(trackKey: key, error: URLError(.timedOut), clock: goodClock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5))
    }

    // MARK: - trackKey 隔离

    func testTrackKeyIsolation() {
        let policy = makePolicy()
        let clock = MutableClock(0)
        let a = makeKey(1)
        let b = makeKey(2)
        _ = policy.evaluate(trackKey: a, error: URLError(.timedOut), clock: clock)  // A attempt1
        XCTAssertEqual(
            policy.evaluate(trackKey: a, error: URLError(.timedOut), clock: clock),
            .giveUp)
        XCTAssertEqual(
            policy.evaluate(trackKey: b, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5))
    }

    func testTrackKeyIsolationByHash() throws {
        let policy = makePolicy()
        let clock = MutableClock(0)
        let a = try XCTUnwrap(AudioCacheKey(workId: 1, hash: "100/200"))
        let b = try XCTUnwrap(AudioCacheKey(workId: 1, hash: "300/400"))
        _ = policy.evaluate(trackKey: a, error: URLError(.timedOut), clock: clock)
        _ = policy.evaluate(trackKey: a, error: URLError(.timedOut), clock: clock)
        XCTAssertEqual(
            policy.evaluate(trackKey: b, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5))
    }

    // MARK: - reset / 取消

    func testResetClearsWindowsAndCancellation() {
        let policy = makePolicy()
        let clock = MutableClock(0)
        let key = makeKey(1)
        _ = policy.evaluate(trackKey: key, error: URLError(.timedOut), clock: clock)
        policy.cancel()
        policy.reset()
        XCTAssertNil(policy.window(for: key))
        XCTAssertFalse(policy.isCancelled)
        XCTAssertEqual(
            policy.evaluate(trackKey: key, error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 1.5))
    }

    func testCancelPreventsRebuildIdempotent() {
        let policy = makePolicy()
        let clock = MutableClock(0)
        policy.cancel()
        policy.cancel()  // 幂等
        XCTAssertTrue(policy.isCancelled)
        XCTAssertEqual(
            policy.evaluate(trackKey: makeKey(1), error: URLError(.timedOut), clock: clock),
            .giveUp)
    }

    // MARK: - 确定 jitter

    func testDeterministicJitterApplied() {
        let policy = makePolicy(jitter: [1: 0.5])
        let clock = MutableClock(0)
        XCTAssertEqual(
            policy.evaluate(trackKey: makeKey(1), error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 2.0))
    }

    func testJitterClampedToMax() {
        let policy = PlaybackRecoveryPolicy(
            config: PlaybackRecoveryPolicyConfig(
                maxAutoRebuilds: 1, totalBudgetSeconds: 15,
                baseDelaySeconds: 1.5, maxJitterSeconds: 5),
            jitterProvider: PlaybackRecoveryFixedJitter([1: 99]))
        let clock = MutableClock(0)
        XCTAssertEqual(
            policy.evaluate(trackKey: makeKey(1), error: URLError(.timedOut), clock: clock),
            .scheduleRebuild(attempt: 1, delaySeconds: 6.5))
    }

    // MARK: - 配置校验（防负数/NaN/越界）

    func testConfigValidation() {
        // maxAutoRebuilds 负数 → 0；越界 → 10。
        XCTAssertEqual(
            PlaybackRecoveryPolicyConfig(maxAutoRebuilds: -5, totalBudgetSeconds: 15,
                                         baseDelaySeconds: 1.5, maxJitterSeconds: 5).maxAutoRebuilds, 0)
        XCTAssertEqual(
            PlaybackRecoveryPolicyConfig(maxAutoRebuilds: 100, totalBudgetSeconds: 15,
                                         baseDelaySeconds: 1.5, maxJitterSeconds: 5).maxAutoRebuilds, 10)
        // budget ≤0 / NaN → 15。
        XCTAssertEqual(
            PlaybackRecoveryPolicyConfig(maxAutoRebuilds: 1, totalBudgetSeconds: 0,
                                         baseDelaySeconds: 1.5, maxJitterSeconds: 5).totalBudgetSeconds, 15)
        XCTAssertEqual(
            PlaybackRecoveryPolicyConfig(maxAutoRebuilds: 1, totalBudgetSeconds: .nan,
                                         baseDelaySeconds: 1.5, maxJitterSeconds: 5).totalBudgetSeconds, 15)
        // base 负数/NaN → 0。
        XCTAssertEqual(
            PlaybackRecoveryPolicyConfig(maxAutoRebuilds: 1, totalBudgetSeconds: 15,
                                         baseDelaySeconds: -3, maxJitterSeconds: 5).baseDelaySeconds, 0)
        // maxJitter 负数/NaN → 0。
        XCTAssertEqual(
            PlaybackRecoveryPolicyConfig(maxAutoRebuilds: 1, totalBudgetSeconds: 15,
                                         baseDelaySeconds: 1.5, maxJitterSeconds: .nan).maxJitterSeconds, 0)
    }

    func testClampJitterBoundaries() {
        let config = PlaybackRecoveryPolicyConfig(
            maxAutoRebuilds: 1, totalBudgetSeconds: 15,
            baseDelaySeconds: 0, maxJitterSeconds: 3)
        XCTAssertEqual(config.clampJitter(-5), 0)
        XCTAssertEqual(config.clampJitter(.nan), 0)
        XCTAssertEqual(config.clampJitter(.infinity), 0)
        XCTAssertEqual(config.clampJitter(10), 3)
        XCTAssertEqual(config.clampJitter(2), 2)
    }

    func testDefaultConfigValues() {
        let d = PlaybackRecoveryPolicyConfig.default
        XCTAssertEqual(d.maxAutoRebuilds, 1)
        XCTAssertEqual(d.totalBudgetSeconds, 15)
        XCTAssertEqual(d.baseDelaySeconds, 1.5)
        XCTAssertEqual(d.maxJitterSeconds, 5)
    }
}

// MARK: - 测试辅助：自引用 Error（构造环路，验证深度上限终止递归）

/// 遵循 CustomNSError 暴露 NSUnderlyingErrorKey，underlying 可指向自身形成环。
/// classify 的深度上限（maxUnderlyingDepth）是终止此类对抗性构造的可靠防线。
private final class SelfReferentialError: NSError, @unchecked Sendable {
    var underlying: Error?
    init() { super.init(domain: "SelfRef", code: 1, userInfo: nil) }
    // 仅为满足必需初始化要求；本测试不经过归档路径。
    required init?(coder: NSCoder) { super.init(coder: coder) }
    override var userInfo: [String: Any] {
        if let underlying { return [NSUnderlyingErrorKey: underlying] }
        return [:]
    }
}
