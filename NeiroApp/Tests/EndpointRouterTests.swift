import XCTest
@testable import Neiro

/// 端点探测与选择测试：路由器超时、取消传播、并发、稳定选择及配置边界。
/// 延迟保留已完成阶段：业务超时使用连通延迟与业务超时之和；测量时间取探测完成时刻。
/// 通过可控门闩与共享计数器验证并发及调用顺序，避免仅凭墙钟推测。
final class EndpointRouterTests: XCTestCase {

    // MARK: - 测试辅助

    private var official: APIEndpoint { EndpointID.official.endpoint }
    private var mirror100: APIEndpoint { EndpointID.mirror100.endpoint }
    private var mirror200: APIEndpoint { EndpointID.mirror200.endpoint }
    private var mirror300: APIEndpoint { EndpointID.mirror300.endpoint }

    private let measuredAt = Date(timeIntervalSince1970: 1_000)
    private let validUntil = Date(timeIntervalSince1970: 1_600)
    /// 有效窗口内的参考时间，用于 select 的 isUsable(at:)。
    private let inWindow = Date(timeIntervalSince1970: 1_200)

    private var allEndpointURLs: Set<URL> {
        Set(EndpointID.allEndpoints.map { $0.baseURL })
    }

    private func healthy(_ endpoint: APIEndpoint, _ latency: TimeInterval) throws -> EndpointHealthSnapshot {
        try XCTUnwrap(EndpointHealthSnapshot.healthy(
            endpoint: endpoint, latency: latency, measuredAt: measuredAt, validUntil: validUntil
        ))
    }

    /// 自定义有效期，用于相同延迟下的稳定选择测试。
    private func healthy(_ endpoint: APIEndpoint, _ latency: TimeInterval,
                         measuredAt: Date, validUntil: Date) throws -> EndpointHealthSnapshot {
        try XCTUnwrap(EndpointHealthSnapshot.healthy(
            endpoint: endpoint, latency: latency, measuredAt: measuredAt, validUntil: validUntil
        ))
    }

    /// 构造用于 select 测试的路由器（探针占位，select 不调用探针）。
    private func routerForSelect(config: EndpointRouterConfig = .default) -> EndpointRouter {
        let referenceDate = measuredAt
        return EndpointRouter(
            config: config,
            connectivityProbe: { _, _ in ConnectivityProbeOutcome(latency: 0, httpStatus: 0) },
            businessProbe: { _, _ in BusinessProbeOutcome(latency: 0, httpStatus: 0, businessValid: false) },
            clock: { referenceDate }
        )
    }

    private func routerWith(probes: MockProbes,
                            config: EndpointRouterConfig = .default,
                            clock: @escaping EndpointClock = { Date(timeIntervalSince1970: 1_000) }) -> EndpointRouter {
        EndpointRouter(
            config: config,
            connectivityProbe: { ep, t in try await probes.connectivity(ep, t) },
            businessProbe: { ep, t in try await probes.business(ep, t) },
            clock: clock
        )
    }

    // MARK: - 第一层连通探针失败（错误映射，探针主动抛）

    func testConnectionProbeFailureOnFirstLayerTimeout() async throws {
        let probes = MockProbes(config: .init(
            connectivityErrors: [official.baseURL: URLError(.timedOut)]
        ))
        let router = routerWith(probes: probes)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.failure, .timeout)
        XCTAssertFalse(snapshot?.connectivityOK ?? true, "第一层 timeout → connectivityOK=false")
        XCTAssertFalse(snapshot?.businessOK ?? true, "第一层失败 → businessOK=false")
    }

    func testConnectionProbeFailureOnFirstLayerConnectivity() async throws {
        let probes = MockProbes(config: .init(
            connectivityErrors: [official.baseURL: URLError(.notConnectedToInternet)]
        ))
        let router = routerWith(probes: probes)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.failure, .connectivity)
        XCTAssertFalse(snapshot?.connectivityOK ?? true)
    }

    func testConnectionProbeFailureOnFirstLayerServerError() async throws {
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: 0.05, httpStatus: 503)]
        ))
        let router = routerWith(probes: probes)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.failure, .serverError)
        XCTAssertFalse(snapshot?.connectivityOK ?? true)
    }

    func testConnectionProbeFailureOnFirstLayerDecodeError() async throws {
        // 非 URLError 非 CancellationError → .decode
        struct DecodeError: Error {}
        let probes = MockProbes(config: .init(
            connectivityErrors: [official.baseURL: DecodeError()]
        ))
        let router = routerWith(probes: probes)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.failure, .decode)
        XCTAssertFalse(snapshot?.connectivityOK ?? true)
    }

    func testConnectionProbeFailureOnUnexpectedHTTP() async throws {
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: 0.05, httpStatus: 600)]
        ))
        let router = routerWith(probes: probes)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.failure, .unexpectedHTTP)
        XCTAssertFalse(snapshot?.connectivityOK ?? true)
    }

    // MARK: - 第一层探针返回非法 latency（NaN/Infinity/负数 → connectionProbeFailure）

    func testFirstLayerNaNLatencyProducesConnectionFailure() async throws {
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: .nan, httpStatus: 200)]
        ))
        let router = routerWith(probes: probes)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot, "非法 latency 不应让端点静默消失")
        XCTAssertEqual(snapshot?.failure, .decode, "NaN latency → .decode")
        XCTAssertFalse(snapshot?.connectivityOK ?? true)
        XCTAssertEqual(snapshot?.latency ?? -1, 0, accuracy: 1e-9, "第一层非法 latency 记为 0")
    }

    func testFirstLayerInfinityLatencyProducesConnectionFailure() async throws {
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: .infinity, httpStatus: 200)]
        ))
        let router = routerWith(probes: probes)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.failure, .decode, "Infinity latency → .decode")
        XCTAssertFalse(snapshot?.connectivityOK ?? true)
    }

    func testFirstLayerNegativeLatencyProducesConnectionFailure() async throws {
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: -0.5, httpStatus: 200)]
        ))
        let router = routerWith(probes: probes)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.failure, .decode, "负数 latency → .decode")
        XCTAssertFalse(snapshot?.connectivityOK ?? true)
    }

    // MARK: - 第二层业务探针失败（关键：保留 connectivityOK=true + latency 契约）

    func testBusinessProbeFailureKeepsConnectivityOKOnSecondLayerTimeout() async throws {
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: 0.05, httpStatus: 200)],
            businessErrors: [official.baseURL: URLError(.timedOut)]
        ))
        let router = routerWith(probes: probes)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.failure, .timeout)
        XCTAssertTrue(snapshot?.connectivityOK ?? false,
                      "第二层 timeout 必须保留 connectivityOK=true（第一层已证明连通）")
        XCTAssertFalse(snapshot?.businessOK ?? true)
        XCTAssertEqual(snapshot?.latency ?? -1, 0.05, accuracy: 1e-9,
                       "第二层 transport 错误保留已知第一层 latency")
    }

    func testBusinessProbeFailureKeepsConnectivityOKOnSecondLayerConnectivity() async throws {
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: 0.05, httpStatus: 200)],
            businessErrors: [official.baseURL: URLError(.notConnectedToInternet)]
        ))
        let router = routerWith(probes: probes)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.failure, .connectivity)
        XCTAssertTrue(snapshot?.connectivityOK ?? false,
                      "第二层 connectivity 错误必须保留 connectivityOK=true")
        XCTAssertFalse(snapshot?.businessOK ?? true)
        XCTAssertEqual(snapshot?.latency ?? -1, 0.05, accuracy: 1e-9,
                       "第二层 transport 错误保留已知第一层 latency")
    }

    func testBusinessProbeFailureOnSecondLayerBusinessInvalid() async throws {
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: 0.05, httpStatus: 200)],
            businessOutcomes: [official.baseURL: BusinessProbeOutcome(latency: 0.03, httpStatus: 200, businessValid: false)]
        ))
        let router = routerWith(probes: probes)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.failure, .business)
        XCTAssertTrue(snapshot?.connectivityOK ?? false)
        XCTAssertFalse(snapshot?.businessOK ?? true)
        XCTAssertEqual(snapshot?.latency ?? -1, 0.08, accuracy: 1e-9,
                       "第二层业务失败 latency = connLatency + businessLatency")
    }

    func testBusinessProbeFailureOnSecondLayerServerError() async throws {
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: 0.05, httpStatus: 200)],
            businessOutcomes: [official.baseURL: BusinessProbeOutcome(latency: 0.03, httpStatus: 503, businessValid: false)]
        ))
        let router = routerWith(probes: probes)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.failure, .serverError)
        XCTAssertTrue(snapshot?.connectivityOK ?? false)
        XCTAssertEqual(snapshot?.latency ?? -1, 0.08, accuracy: 1e-9,
                       "第二层 HTTP 失败 latency = connLatency + businessLatency")
    }

    func testBusinessProbeFailureOnSecondLayerDecodeError() async throws {
        struct DecodeError: Error {}
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: 0.05, httpStatus: 200)],
            businessErrors: [official.baseURL: DecodeError()]
        ))
        let router = routerWith(probes: probes)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.failure, .decode)
        XCTAssertTrue(snapshot?.connectivityOK ?? false)
        XCTAssertEqual(snapshot?.latency ?? -1, 0.05, accuracy: 1e-9,
                       "第二层 transport 错误保留已知第一层 latency")
    }

    // MARK: - 第二层探针返回非法 latency（NaN/Infinity/负数 → businessProbeFailure 保留 connectivityOK=true）

    func testSecondLayerNaNLatencyProducesBusinessFailure() async throws {
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: 0.05, httpStatus: 200)],
            businessOutcomes: [official.baseURL: BusinessProbeOutcome(latency: .nan, httpStatus: 200, businessValid: true)]
        ))
        let router = routerWith(probes: probes)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot, "非法 latency 不应让端点静默消失")
        XCTAssertEqual(snapshot?.failure, .decode, "第二层 NaN latency → .decode")
        XCTAssertTrue(snapshot?.connectivityOK ?? false, "第二层非法 latency 保留 connectivityOK=true")
        XCTAssertFalse(snapshot?.businessOK ?? true)
        XCTAssertEqual(snapshot?.latency ?? -1, 0.05, accuracy: 1e-9, "保留已知第一层 latency")
    }

    func testSecondLayerInfinityLatencyProducesBusinessFailure() async throws {
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: 0.05, httpStatus: 200)],
            businessOutcomes: [official.baseURL: BusinessProbeOutcome(latency: .infinity, httpStatus: 200, businessValid: true)]
        ))
        let router = routerWith(probes: probes)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.failure, .decode)
        XCTAssertTrue(snapshot?.connectivityOK ?? false, "Infinity latency 保留 connectivityOK=true")
    }

    func testSecondLayerNegativeLatencyProducesBusinessFailure() async throws {
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: 0.05, httpStatus: 200)],
            businessOutcomes: [official.baseURL: BusinessProbeOutcome(latency: -0.5, httpStatus: 200, businessValid: true)]
        ))
        let router = routerWith(probes: probes)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.failure, .decode)
        XCTAssertTrue(snapshot?.connectivityOK ?? false, "负数 latency 保留 connectivityOK=true")
    }

    // MARK: - latency 超时上界与安全加法（防止溢出导致端点静默消失）

    func testFirstLayerLatencyExceedingTimeoutProducesConnectionDecodeFailure() async throws {
        // latency 超过连通超时预算 → 探针违约（应在超时前返回或被取消）→ .decode 失败，端点不消失
        let config = try EndpointRouterConfig(connectivityTimeout: 5, businessTimeout: 10,
                                              validityDuration: 600, nearThreshold: 0.3)
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: 5.5, httpStatus: 200)]
        ))
        let router = routerWith(probes: probes, config: config)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot, "超时上界违约不应让端点静默消失")
        XCTAssertEqual(snapshot?.failure, .decode, "latency > timeout → .decode")
        XCTAssertFalse(snapshot?.connectivityOK ?? true)
        XCTAssertEqual(snapshot?.latency ?? -1, 0, accuracy: 1e-9, "第一层违约 latency 记为 0")
    }

    func testFirstLayerLatencyEqualToTimeoutAccepted() async throws {
        // latency 恰好 == 连通超时预算 → 边界接受（<= 语义），进入第二层并通过
        let config = try EndpointRouterConfig(connectivityTimeout: 5, businessTimeout: 10,
                                              validityDuration: 600, nearThreshold: 0.3)
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: 5, httpStatus: 200)],
            businessOutcomes: [official.baseURL: BusinessProbeOutcome(latency: 0.1, httpStatus: 200, businessValid: true)]
        ))
        let router = routerWith(probes: probes, config: config)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertEqual(snapshot?.failure, EndpointFailureCategory.none, "latency == timeout 边界接受，进入第二层并通过")
        XCTAssertEqual(snapshot?.latency ?? -1, 5.1, accuracy: 1e-9, "totalLatency = 5 + 0.1")
    }

    func testSecondLayerLatencyExceedingTimeoutProducesBusinessDecodeFailure() async throws {
        // 第二层 latency 超过业务超时预算 → .decode 失败，保留 connectivityOK=true
        let config = try EndpointRouterConfig(connectivityTimeout: 5, businessTimeout: 10,
                                              validityDuration: 600, nearThreshold: 0.3)
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: 0.05, httpStatus: 200)],
            businessOutcomes: [official.baseURL: BusinessProbeOutcome(latency: 10.5, httpStatus: 200, businessValid: true)]
        ))
        let router = routerWith(probes: probes, config: config)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot, "第二层超时上界违约不应让端点静默消失")
        XCTAssertEqual(snapshot?.failure, .decode, "第二层 latency > timeout → .decode")
        XCTAssertTrue(snapshot?.connectivityOK ?? false, "第二层违约保留 connectivityOK=true")
        XCTAssertEqual(snapshot?.latency ?? -1, 0.05, accuracy: 1e-9, "保留已知第一层 latency")
    }

    func testSecondLayerLatencyEqualToTimeoutAccepted() async throws {
        // 第二层 latency 恰好 == 业务超时预算 → 边界接受
        let config = try EndpointRouterConfig(connectivityTimeout: 5, businessTimeout: 10,
                                              validityDuration: 600, nearThreshold: 0.3)
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: 0.05, httpStatus: 200)],
            businessOutcomes: [official.baseURL: BusinessProbeOutcome(latency: 10, httpStatus: 200, businessValid: true)]
        ))
        let router = routerWith(probes: probes, config: config)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertEqual(snapshot?.failure, EndpointFailureCategory.none, "第二层 latency == timeout 边界接受")
        XCTAssertEqual(snapshot?.latency ?? -1, 10.05, accuracy: 1e-9, "totalLatency = 0.05 + 10")
    }

    func testSafeProbeLatencySumOverflowReturnsNil() {
        // 公开 API 的超时上限使延迟和不会溢出；直接验证安全加法对极大有限值的防御。
        let gfm = Double.greatestFiniteMagnitude
        XCTAssertNil(EndpointRouter.safeProbeLatencySum(gfm, gfm), "两个最大 finite 相加溢出 Infinity → nil")
        XCTAssertNil(EndpointRouter.safeProbeLatencySum(gfm, gfm / 2), "gfm + gfm/2 溢出 → nil")
    }

    func testSafeProbeLatencySumFiniteReturnsValue() {
        XCTAssertEqual(EndpointRouter.safeProbeLatencySum(0.05, 0.03) ?? -1, 0.08, accuracy: 1e-9)
        XCTAssertEqual(EndpointRouter.safeProbeLatencySum(0, 0) ?? -1, 0, accuracy: 1e-9)
        XCTAssertNil(EndpointRouter.safeProbeLatencySum(.nan, 1), "NaN 输入 → nil")
        XCTAssertNil(EndpointRouter.safeProbeLatencySum(1, .infinity), "Infinity 输入 → nil")
    }

    func testMaxValidSumDoesNotFalsePositive() async throws {
        // 两层 latency 均取各自最大合法值（== 对应 timeout == maxTimeoutSeconds），
        // 安全加法不应误判溢出：totalLatency = 2 * maxTimeoutSeconds（finite），healthy 通过。
        let maxT = EndpointRouterConfig.maxTimeoutSeconds
        let config = try EndpointRouterConfig(connectivityTimeout: maxT, businessTimeout: maxT,
                                              validityDuration: 600, nearThreshold: 0.3)
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: maxT, httpStatus: 200)],
            businessOutcomes: [official.baseURL: BusinessProbeOutcome(latency: maxT, httpStatus: 200, businessValid: true)]
        ))
        let router = routerWith(probes: probes, config: config)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertEqual(snapshot?.failure, EndpointFailureCategory.none, "最大合法 latency 不应误判溢出")
        XCTAssertEqual(snapshot?.latency ?? -1, maxT + maxT, accuracy: 1.0, "totalLatency = 2 * maxTimeoutSeconds（finite）")
    }

    func testHealthyWhenBothLayersPass() async throws {
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: 0.05, httpStatus: 200)],
            businessOutcomes: [official.baseURL: BusinessProbeOutcome(latency: 0.03, httpStatus: 200, businessValid: true)]
        ))
        let router = routerWith(probes: probes)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.failure, EndpointFailureCategory.none)
        XCTAssertTrue(snapshot?.connectivityOK ?? false)
        XCTAssertTrue(snapshot?.businessOK ?? false)
        XCTAssertEqual(snapshot?.latency ?? -1, 0.08, accuracy: 1e-9, "healthy latency = 两层延迟之和")
    }

    // MARK: - Router 自身 timeout race（探针挂起，Router 在阈值后返回）

    func testRouterTimeoutRaceOnFirstLayer() async throws {
        // 探针挂起 1s（不主动抛 timedOut），Router 在 connectivityTimeout(0.1s) 后返回 .timeout
        let probes = MockProbes(config: .init(
            connectivityDelay: 1_000_000_000  // 1s，远超 Router 超时
        ))
        let config = try EndpointRouterConfig(connectivityTimeout: 0.1, businessTimeout: 5,
                                              validityDuration: 600, nearThreshold: 0.3)
        let router = routerWith(probes: probes, config: config)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertEqual(snapshot?.failure, .timeout, "Router 自身 timeout race 产出 .timeout（非 mock 主动抛）")
        XCTAssertFalse(snapshot?.connectivityOK ?? true)
        XCTAssertFalse(snapshot?.businessOK ?? true)
        XCTAssertEqual(snapshot?.latency ?? -1, 0.1, accuracy: 1e-9,
                       "第一层超时 latency = connectivityTimeout")
    }

    func testRouterTimeoutRaceOnSecondLayer() async throws {
        // 第一层通过，第二层挂起 1s，Router 在 businessTimeout(0.1s) 后返回 .timeout
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: 0.05, httpStatus: 200)],
            businessDelay: 1_000_000_000
        ))
        let config = try EndpointRouterConfig(connectivityTimeout: 5, businessTimeout: 0.1,
                                              validityDuration: 600, nearThreshold: 0.3)
        let router = routerWith(probes: probes, config: config)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertEqual(snapshot?.failure, .timeout, "第二层 Router timeout race 产出 .timeout")
        XCTAssertTrue(snapshot?.connectivityOK ?? false, "第二层超时保留 connectivityOK=true")
        XCTAssertFalse(snapshot?.businessOK ?? true)
        // latency 契约：connLatency + businessTimeout
        XCTAssertEqual(snapshot?.latency ?? -1, 0.05 + 0.1, accuracy: 1e-9,
                       "第二层超时 latency = connLatency + businessTimeout")
    }

    func testRouterTimeoutCancelsCooperativeProbe() async throws {
        // 可控 continuation 在取消时抛错退出，验证路由器超时确实取消并结束探针。
        let handle = CooperativeProbeHandle()
        let config = try EndpointRouterConfig(connectivityTimeout: 0.1, businessTimeout: 5,
                                              validityDuration: 600, nearThreshold: 0.3)
        let router = EndpointRouter(
            config: config,
            connectivityProbe: { _, _ in try await handle.awaitSignal() },
            businessProbe: { _, _ in BusinessProbeOutcome(latency: 0.1, httpStatus: 200, businessValid: true) },
            clock: { Date(timeIntervalSince1970: 1_000) }
        )
        // probeEndpoint 超时后取消探针子任务，探针 onCancel resume continuation 退出，不挂住
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertEqual(snapshot?.failure, .timeout, "Router 超时产出 .timeout")
        XCTAssertTrue(handle.cancellationReceivedFlag, "探针收到取消信号（onCancel 触发）")
    }

    // MARK: - 完整取消传播（URLError.cancelled 也立即向上传播）

    func testCancellationErrorFromProbePropagatesNoSnapshot() async throws {
        let probes = MockProbes(config: .init(
            connectivityErrors: [official.baseURL: CancellationError()]
        ))
        let router = routerWith(probes: probes)
        do {
            let snapshot = try await router.probeEndpoint(official)
            XCTFail("CancellationError 应向上传播，但返回了快照：\(String(describing: snapshot))")
        } catch is CancellationError {
            // 预期：取消立即向上传播，不写健康失败快照
        } catch {
            XCTFail("应抛 CancellationError 而非 \(error)")
        }
    }

    func testURLCancelledPropagatesFromProbe() async throws {
        // URLError.cancelled 必须立即向上传播，不能返回 nil、不能写健康失败快照
        let probes = MockProbes(config: .init(
            connectivityErrors: [official.baseURL: URLError(.cancelled)]
        ))
        let router = routerWith(probes: probes)
        do {
            let snapshot = try await router.probeEndpoint(official)
            XCTFail("URLError.cancelled 应向上传播，但返回了快照：\(String(describing: snapshot))")
        } catch is CancellationError {
            // 预期：URLError.cancelled 转为 CancellationError 向上传播
        } catch {
            XCTFail("应抛 CancellationError 而非 \(error)")
        }
    }

    func testCancellationErrorPropagatesThroughProbeAll() async throws {
        let probes = MockProbes(config: .init(
            connectivityErrors: [official.baseURL: CancellationError()]
        ))
        let router = routerWith(probes: probes)
        do {
            let snapshots = try await router.probeAll()
            XCTFail("CancellationError 应向上传播，但返回了 \(snapshots.count) 个快照")
        } catch is CancellationError {
            // 预期：取消传播到整个 group
        } catch {
            XCTFail("应抛 CancellationError 而非 \(error)")
        }
    }

    func testExternalCancellationPropagates() async throws {
        // 探针长 sleep，外部 cancel 后传播
        let probes = MockProbes(config: .init(
            connectivityDelay: 1_000_000_000
        ))
        let router = routerWith(probes: probes)
        let task = Task { try await router.probeAll() }
        task.cancel()
        do {
            let snapshots = try await task.value
            XCTFail("外部取消后应抛 CancellationError，但返回了 \(snapshots.count) 个快照")
        } catch is CancellationError {
            // 预期：外部取消传播，不返回部分结果
        } catch {
            XCTFail("应抛 CancellationError 而非 \(error)")
        }
    }

    // MARK: - unauthorized 不生成健康快照

    func testUnauthorizedProducesNoSnapshot() async throws {
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: 0.05, httpStatus: 401)]
            // 其余端点默认健康
        ))
        let router = routerWith(probes: probes)
        let snapshots = try await router.probeAll()
        XCTAssertFalse(snapshots.contains { $0.endpoint == official },
                       "401 unauthorized 不生成健康快照")
        XCTAssertEqual(snapshots.count, 3, "其余三端点健康")
    }

    func testUnauthorizedOnSecondLayerProducesNoSnapshot() async throws {
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [official.baseURL: ConnectivityProbeOutcome(latency: 0.05, httpStatus: 200)],
            businessOutcomes: [official.baseURL: BusinessProbeOutcome(latency: 0.05, httpStatus: 403, businessValid: false)]
        ))
        let router = routerWith(probes: probes)
        let snapshot = try await router.probeEndpoint(official)
        XCTAssertNil(snapshot, "第二层 403 unauthorized 不生成健康快照")
    }

    // MARK: - 真实并发测试（actor barrier + in-flight counter）

    func testAllFourEndpointsProbedConcurrently() async throws {
        let barrier = BarrierProbes()
        let router = EndpointRouter(
            config: .default,
            connectivityProbe: { ep, t in try await barrier.connectivity(ep, t) },
            businessProbe: { ep, t in try await barrier.business(ep, t) },
            clock: { Date(timeIntervalSince1970: 1_000) }
        )
        let task = Task { try await router.probeAll() }
        // 等待四个第一层探针都已进入（确定性，不依赖墙钟）
        await barrier.waitForArrivals(4)
        let maxInFlight = await barrier.maxInFlight
        XCTAssertGreaterThanOrEqual(maxInFlight, 2, "证明并发数 > 1")
        let arrivals = await barrier.connectivityArrivals
        XCTAssertEqual(Set(arrivals.map { $0.baseURL }), allEndpointURLs,
                       "四个第一层探针在释放 barrier 前都已进入")
        await barrier.releaseAll()
        let snapshots = try await task.value
        XCTAssertEqual(snapshots.count, 4, "四端点全部探测完成")
    }

    // MARK: - 选择算法

    func testSelectsFastestAmongHealthy() throws {
        let s1 = try healthy(official, 0.3)
        let s2 = try healthy(mirror100, 0.1)
        let s3 = try healthy(mirror200, 0.5)
        let router = routerForSelect()
        let selection = router.select(snapshots: [s1, s2, s3], at: inWindow, current: nil)
        XCTAssertEqual(selection?.endpoint, mirror100, "选最快端点")
    }

    func testAllFailuresReturnNilSelection() throws {
        let f1 = try XCTUnwrap(EndpointHealthSnapshot.connectionProbeFailure(
            endpoint: official, failure: .connectivity, measuredAt: measuredAt, validUntil: validUntil))
        let f2 = try XCTUnwrap(EndpointHealthSnapshot.businessProbeFailure(
            endpoint: mirror100, failure: .timeout, measuredAt: measuredAt, validUntil: validUntil))
        let router = routerForSelect()
        let selection = router.select(snapshots: [f1, f2], at: inWindow, current: nil)
        XCTAssertNil(selection, "全失败 → nil，不伪造主站健康")
    }

    func testPartialFailureSelectsHealthyFastest() throws {
        let failed = try XCTUnwrap(EndpointHealthSnapshot.connectionProbeFailure(
            endpoint: official, failure: .connectivity, measuredAt: measuredAt, validUntil: validUntil))
        let h1 = try healthy(mirror100, 0.2)
        let h2 = try healthy(mirror200, 0.4)
        let router = routerForSelect()
        let selection = router.select(snapshots: [failed, h1, h2], at: inWindow, current: nil)
        XCTAssertEqual(selection?.endpoint, mirror100, "部分失败选剩余健康最快")
    }

    func testExpiredSnapshotNotSelected() throws {
        let expired = try healthy(official, 0.1)
        let router = routerForSelect()
        let selection = router.select(snapshots: [expired], at: Date(timeIntervalSince1970: 2_000), current: nil)
        XCTAssertNil(selection, "过期快照不被选择")
    }

    func testNearThresholdKeepsCurrent() throws {
        // 当前端点 mirror200 延迟 0.3，最快 mirror100 延迟 0.15，diff=0.15 <= 0.3 阈值 → 保持当前
        let current = try healthy(mirror200, 0.3)
        let fastest = try healthy(mirror100, 0.15)
        let router = routerForSelect()
        let selection = router.select(
            snapshots: [fastest, current],
            at: inWindow,
            current: EndpointSelection(endpoint: mirror200, snapshot: current)
        )
        XCTAssertEqual(selection?.endpoint, mirror200, "近延迟差在阈值内保持当前，避免抖动")
    }

    func testBeyondThresholdSwitchesToFastest() throws {
        // 当前端点 mirror200 延迟 0.6，最快 mirror100 延迟 0.1，diff=0.5 > 0.3 阈值 → 切换
        let current = try healthy(mirror200, 0.6)
        let fastest = try healthy(mirror100, 0.1)
        let router = routerForSelect()
        let selection = router.select(
            snapshots: [fastest, current],
            at: inWindow,
            current: EndpointSelection(endpoint: mirror200, snapshot: current)
        )
        XCTAssertEqual(selection?.endpoint, mirror100, "延迟差超阈值切换到最快")
    }

    func testCurrentUnavailableSelectsFastest() throws {
        // 当前端点本次失败（不在 usable），选最快
        let currentFailed = try XCTUnwrap(EndpointHealthSnapshot.connectionProbeFailure(
            endpoint: mirror200, failure: .timeout, measuredAt: measuredAt, validUntil: validUntil))
        let fastest = try healthy(mirror100, 0.1)
        let router = routerForSelect()
        let selection = router.select(
            snapshots: [currentFailed, fastest],
            at: inWindow,
            current: EndpointSelection(endpoint: mirror200, snapshot: currentFailed)
        )
        XCTAssertEqual(selection?.endpoint, mirror100, "当前端点不可用时选最快")
    }

    func testNearThresholdWithCustomConfig() throws {
        // 自定义 nearThreshold=0.05，diff=0.15 > 0.05 → 切换
        let current = try healthy(mirror200, 0.3)
        let fastest = try healthy(mirror100, 0.15)
        let config = try EndpointRouterConfig(connectivityTimeout: 5, businessTimeout: 5,
                                              validityDuration: 600, nearThreshold: 0.05)
        let router = routerForSelect(config: config)
        let selection = router.select(
            snapshots: [fastest, current],
            at: inWindow,
            current: EndpointSelection(endpoint: mirror200, snapshot: current)
        )
        XCTAssertEqual(selection?.endpoint, mirror100, "自定义小阈值时切换")
    }

    // MARK: - 确定性选择与防抖（稳定 tie-break + 边界）

    func testStableTieBreakOnEqualLatency() throws {
        // 相同 latency，不同输入顺序，应始终选规范顺序最前的端点（official 在 mirror100 之前）
        let sOfficial = try healthy(official, 0.2)
        let sMirror100 = try healthy(mirror100, 0.2)
        let router = routerForSelect()
        let order1 = router.select(snapshots: [sOfficial, sMirror100], at: inWindow, current: nil)
        let order2 = router.select(snapshots: [sMirror100, sOfficial], at: inWindow, current: nil)
        XCTAssertEqual(order1?.endpoint, official, "相同 latency 选规范顺序最前")
        XCTAssertEqual(order2?.endpoint, official, "输入乱序结果一致（稳定 tie-break）")
    }

    func testStableTieBreakAcrossAllFour() throws {
        // 四端点相同 latency，乱序输入，应始终选 official（allCases 第一个）
        let s1 = try healthy(official, 0.5)
        let s2 = try healthy(mirror100, 0.5)
        let s3 = try healthy(mirror200, 0.5)
        let s4 = try healthy(mirror300, 0.5)
        let router = routerForSelect()
        let selection = router.select(snapshots: [s4, s2, s3, s1], at: inWindow, current: nil)
        XCTAssertEqual(selection?.endpoint, official, "相同 latency 选规范顺序最前（official）")
    }

    func testNearThresholdBoundaryEqualsKeepsCurrent() throws {
        // diff 恰好等于阈值 → <= 阈值 → 保持当前
        let current = try healthy(mirror200, 0.4)
        let fastest = try healthy(mirror100, 0.1)
        let config = try EndpointRouterConfig(connectivityTimeout: 5, businessTimeout: 5,
                                              validityDuration: 600, nearThreshold: 0.3)
        let router = routerForSelect(config: config)
        let selection = router.select(
            snapshots: [fastest, current],
            at: inWindow,
            current: EndpointSelection(endpoint: mirror200, snapshot: current)
        )
        XCTAssertEqual(selection?.endpoint, mirror200, "diff==阈值 保持当前（<= 语义）")
    }

    func testLatencyImmediatelyAboveThresholdSwitchesToFastest() throws {
        let current = try healthy(mirror200, 0.4.nextUp)
        let fastest = try healthy(mirror100, 0.1)
        let config = try EndpointRouterConfig(connectivityTimeout: 5, businessTimeout: 5,
                                              validityDuration: 600, nearThreshold: 0.3)
        let selection = routerForSelect(config: config).select(
            snapshots: [fastest, current], at: inWindow,
            current: EndpointSelection(endpoint: mirror200, snapshot: current))
        XCTAssertEqual(selection?.endpoint, mirror100)
    }

    func testDuplicateSnapshotsDeterministic() throws {
        // 重复快照（同端点同延迟）→ 行为确定，保持当前
        let s1 = try healthy(mirror100, 0.2)
        let s2 = try healthy(mirror100, 0.2)
        let router = routerForSelect()
        let selection = router.select(
            snapshots: [s1, s2],
            at: inWindow,
            current: EndpointSelection(endpoint: mirror100, snapshot: s1)
        )
        XCTAssertEqual(selection?.endpoint, mirror100, "重复快照保持当前")
    }

    // MARK: - 重复端点去重取更优

    func testDuplicateEndpointDedupKeepsBetter() throws {
        // 同端点两个不同 latency 快照，乱序输入都应取更优（更低 latency）
        let better = try healthy(mirror100, 0.1)
        let worse = try healthy(mirror100, 0.3)
        let router = routerForSelect()
        let order1 = router.select(snapshots: [worse, better], at: inWindow, current: nil)
        let order2 = router.select(snapshots: [better, worse], at: inWindow, current: nil)
        XCTAssertEqual(try XCTUnwrap(order1).snapshot.latency, 0.1, accuracy: 1e-9, "较差在前也取更优")
        XCTAssertEqual(try XCTUnwrap(order2).snapshot.latency, 0.1, accuracy: 1e-9, "更优在前也取更优")
        XCTAssertEqual(order1?.endpoint, mirror100)
        XCTAssertEqual(order2?.endpoint, mirror100)
    }

    func testDuplicateEndpointDedupAcrossMultiple() throws {
        // 多端点各有重复，去重后选最快端点的更优快照
        let officialWorse = try healthy(official, 0.5)
        let officialBetter = try healthy(official, 0.2)
        let mirror100A = try healthy(mirror100, 0.15)
        let mirror100B = try healthy(mirror100, 0.4)
        let router = routerForSelect()
        // 乱序：official 较差在前，mirror100 较好在前
        let selection = router.select(
            snapshots: [officialWorse, mirror100B, officialBetter, mirror100A],
            at: inWindow,
            current: nil
        )
        // official 去重后 0.2，mirror100 去重后 0.15 → 最快 mirror100(0.15)
        XCTAssertEqual(selection?.endpoint, mirror100, "去重后选最快端点")
        XCTAssertEqual(try XCTUnwrap(selection).snapshot.latency, 0.15, accuracy: 1e-9, "取该端点更优快照")
    }

    // MARK: - 重复端点去重确定 tie-break（乱序输入结果确定）

    func testDuplicateEndpointDedupEqualLatencyPrefersNewerMeasuredAt() throws {
        // 同端点同 latency，measuredAt 不同 → 确定取更新者，乱序输入结果一致
        let older = try healthy(mirror100, 0.2,
                                measuredAt: Date(timeIntervalSince1970: 1_000),
                                validUntil: Date(timeIntervalSince1970: 1_600))
        let newer = try healthy(mirror100, 0.2,
                                measuredAt: Date(timeIntervalSince1970: 1_100),
                                validUntil: Date(timeIntervalSince1970: 1_700))
        let router = routerForSelect()
        let order1 = router.select(snapshots: [older, newer], at: inWindow, current: nil)
        let order2 = router.select(snapshots: [newer, older], at: inWindow, current: nil)
        XCTAssertEqual(order1?.snapshot.measuredAt, Date(timeIntervalSince1970: 1_100), "相等 latency 取 measuredAt 更新者")
        XCTAssertEqual(order2?.snapshot.measuredAt, Date(timeIntervalSince1970: 1_100), "输入乱序结果一致（确定 tie-break）")
    }

    func testDuplicateEndpointDedupEqualLatencyAndMeasuredAtPrefersLaterValidUntil() throws {
        // 同端点同 latency 同 measuredAt，validUntil 不同 → 确定取更晚者，乱序一致
        let earlier = try healthy(mirror100, 0.2,
                                  measuredAt: Date(timeIntervalSince1970: 1_000),
                                  validUntil: Date(timeIntervalSince1970: 1_600))
        let later = try healthy(mirror100, 0.2,
                                measuredAt: Date(timeIntervalSince1970: 1_000),
                                validUntil: Date(timeIntervalSince1970: 1_700))
        let router = routerForSelect()
        let order1 = router.select(snapshots: [earlier, later], at: inWindow, current: nil)
        let order2 = router.select(snapshots: [later, earlier], at: inWindow, current: nil)
        XCTAssertEqual(order1?.snapshot.validUntil, Date(timeIntervalSince1970: 1_700), "相等 latency+measuredAt 取 validUntil 更晚者")
        XCTAssertEqual(order2?.snapshot.validUntil, Date(timeIntervalSince1970: 1_700), "输入乱序结果一致")
    }

    // MARK: - measuredAt 完成时间语义

    func testMeasuredAtIsCompletionTime() async throws {
        // 用共享计数器证明 measuredAt 在所有探针 entry/exit 之后取（完成时间，非开始时间）
        let counter = SharedCounter()
        let router = EndpointRouter(
            config: .default,
            connectivityProbe: { _, _ in
                counter.next()  // entry
                defer { counter.next() }  // exit
                return ConnectivityProbeOutcome(latency: 0.05, httpStatus: 200)
            },
            businessProbe: { _, _ in
                counter.next()  // entry
                defer { counter.next() }  // exit
                return BusinessProbeOutcome(latency: 0.03, httpStatus: 200, businessValid: true)
            },
            clock: { Date(timeIntervalSince1970: Double(counter.next()) * 1000) }
        )
        let snapshot = try await router.probeEndpoint(official)
        // 两层探针各记录进入与退出，clock 应为第 5 次调用；若取开始时刻则会是第 1 次。
        XCTAssertEqual(snapshot?.measuredAt, Date(timeIntervalSince1970: 5_000),
                       "measuredAt 为探测完成时间（最后一次 clock 调用，在所有探针 entry/exit 之后）")
        XCTAssertEqual(snapshot?.validUntil, Date(timeIntervalSince1970: 5_000 + 600),
                       "validUntil = 完成时间 + validityDuration")
    }

    // MARK: - 注入：timeout / clock

    func testTimeoutInjectedToProbes() async throws {
        let probes = MockProbes(config: .init())
        let config = try EndpointRouterConfig(connectivityTimeout: 7, businessTimeout: 12,
                                              validityDuration: 300, nearThreshold: 0.5)
        let router = routerWith(probes: probes, config: config)
        _ = try await router.probeAll()
        let connTimeouts = await Set(probes.connectivityCalls.map { $0.timeout })
        XCTAssertEqual(connTimeouts, [7], "connectivityTimeout 注入到连通探针")
        let bizTimeouts = await Set(probes.businessCalls.map { $0.timeout })
        XCTAssertEqual(bizTimeouts, [12], "businessTimeout 注入到业务探针")
    }

    func testClockInjectedDeterministicTime() async throws {
        let fixedDate = Date(timeIntervalSince1970: 5_000)
        let probes = MockProbes(config: .init())
        let router = routerWith(probes: probes, clock: { fixedDate })
        let snapshots = try await router.probeAll()
        for s in snapshots {
            XCTAssertEqual(s.measuredAt, fixedDate, "measuredAt 用注入时钟")
            XCTAssertEqual(s.validUntil, fixedDate.addingTimeInterval(600), "validUntil = measuredAt + validityDuration")
        }
    }

    // MARK: - 配置不变量

    func testInvalidConfigThrows() {
        XCTAssertThrowsError(try EndpointRouterConfig(connectivityTimeout: .nan, businessTimeout: 10, validityDuration: 600, nearThreshold: 0.3)) { error in
            XCTAssertEqual(error as? EndpointRouterError, .invalidConfig)
        }
        XCTAssertThrowsError(try EndpointRouterConfig(connectivityTimeout: 8, businessTimeout: .infinity, validityDuration: 600, nearThreshold: 0.3))
        XCTAssertThrowsError(try EndpointRouterConfig(connectivityTimeout: 0, businessTimeout: 10, validityDuration: 600, nearThreshold: 0.3))
        XCTAssertThrowsError(try EndpointRouterConfig(connectivityTimeout: -1, businessTimeout: 10, validityDuration: 600, nearThreshold: 0.3))
        XCTAssertThrowsError(try EndpointRouterConfig(connectivityTimeout: 8, businessTimeout: 10, validityDuration: 0, nearThreshold: 0.3))
        XCTAssertThrowsError(try EndpointRouterConfig(connectivityTimeout: 8, businessTimeout: 10, validityDuration: 600, nearThreshold: -0.1))
    }

    func testDefaultConfigValid() throws {
        let config = EndpointRouterConfig.default
        XCTAssertEqual(config, try EndpointRouterConfig(connectivityTimeout: 8, businessTimeout: 10,
                                                        validityDuration: 600, nearThreshold: 0.3))
    }

    // MARK: - 配置上限校验（秒→纳秒转换不 trap）

    func testMaxTimeoutConfigAccepted() throws {
        // 恰好等于 maxTimeoutSeconds 应被接受
        let config = try EndpointRouterConfig(
            connectivityTimeout: EndpointRouterConfig.maxTimeoutSeconds,
            businessTimeout: EndpointRouterConfig.maxTimeoutSeconds,
            validityDuration: 600, nearThreshold: 0.3
        )
        XCTAssertEqual(config.connectivityTimeout, EndpointRouterConfig.maxTimeoutSeconds)
    }

    func testTimeoutBeyondMaxRejected() {
        XCTAssertThrowsError(try EndpointRouterConfig(
            connectivityTimeout: EndpointRouterConfig.maxTimeoutSeconds + 1,
            businessTimeout: 10, validityDuration: 600, nearThreshold: 0.3
        )) { error in
            XCTAssertEqual(error as? EndpointRouterError, .invalidConfig)
        }
        XCTAssertThrowsError(try EndpointRouterConfig(
            connectivityTimeout: 8,
            businessTimeout: EndpointRouterConfig.maxTimeoutSeconds + 1,
            validityDuration: 600, nearThreshold: 0.3
        ))
    }

    func testMaxValidityAcceptedAndBeyondRejected() throws {
        // 恰好等于 maxValidityDuration 应被接受
        _ = try EndpointRouterConfig(
            connectivityTimeout: 8, businessTimeout: 10,
            validityDuration: EndpointRouterConfig.maxValidityDuration, nearThreshold: 0.3
        )
        // 超上限应拒绝
        XCTAssertThrowsError(try EndpointRouterConfig(
            connectivityTimeout: 8, businessTimeout: 10,
            validityDuration: EndpointRouterConfig.maxValidityDuration + 1, nearThreshold: 0.3
        )) { error in
            XCTAssertEqual(error as? EndpointRouterError, .invalidConfig)
        }
    }

    // MARK: - probeAndSelect 组合

    func testProbeAndSelectCombines() async throws {
        let probes = MockProbes(config: .init(
            connectivityOutcomes: [
                official.baseURL: ConnectivityProbeOutcome(latency: 0.1, httpStatus: 200),
                mirror100.baseURL: ConnectivityProbeOutcome(latency: 0.05, httpStatus: 200),
                mirror200.baseURL: ConnectivityProbeOutcome(latency: 0.2, httpStatus: 200),
                mirror300.baseURL: ConnectivityProbeOutcome(latency: 0.3, httpStatus: 200)
            ],
            businessOutcomes: [
                official.baseURL: BusinessProbeOutcome(latency: 0.1, httpStatus: 200, businessValid: true),
                mirror100.baseURL: BusinessProbeOutcome(latency: 0.05, httpStatus: 200, businessValid: true),
                mirror200.baseURL: BusinessProbeOutcome(latency: 0.2, httpStatus: 200, businessValid: true),
                mirror300.baseURL: BusinessProbeOutcome(latency: 0.3, httpStatus: 200, businessValid: true)
            ]
        ))
        let router = routerWith(probes: probes)
        let selection = try await router.probeAndSelect(at: Date(timeIntervalSince1970: 1_200), current: nil)
        XCTAssertEqual(selection?.endpoint, mirror100, "probeAndSelect 选最快健康端点")
        XCTAssertEqual(selection?.snapshot.failure, EndpointFailureCategory.none)
    }

    func testProbeAndSelectAllFailuresReturnsNil() async throws {
        let probes = MockProbes(config: .init(
            connectivityErrors: [
                official.baseURL: URLError(.timedOut),
                mirror100.baseURL: URLError(.timedOut),
                mirror200.baseURL: URLError(.timedOut),
                mirror300.baseURL: URLError(.timedOut)
            ]
        ))
        let router = routerWith(probes: probes)
        let selection = try await router.probeAndSelect(at: Date(timeIntervalSince1970: 1_200), current: nil)
        XCTAssertNil(selection, "全失败 probeAndSelect 返回 nil")
    }
}

// MARK: - Mock 探针

/// 测试用探针 mock。按端点 baseURL 返回预设结果或抛预设错误；
/// 支持延迟（用于取消/超时测试）；线程安全记录每次调用的端点与超时。
actor MockProbes {
    struct Config: @unchecked Sendable {
        var connectivityOutcomes: [URL: ConnectivityProbeOutcome] = [:]
        var connectivityErrors: [URL: Error] = [:]
        var businessOutcomes: [URL: BusinessProbeOutcome] = [:]
        var businessErrors: [URL: Error] = [:]
        var connectivityDelay: UInt64 = 0
        var businessDelay: UInt64 = 0
    }

    let config: Config
    private(set) var connectivityCalls: [(endpoint: APIEndpoint, timeout: TimeInterval)] = []
    private(set) var businessCalls: [(endpoint: APIEndpoint, timeout: TimeInterval)] = []

    init(config: Config) {
        self.config = config
    }

    func connectivity(_ endpoint: APIEndpoint, _ timeout: TimeInterval) async throws -> ConnectivityProbeOutcome {
        connectivityCalls.append((endpoint, timeout))
        if config.connectivityDelay > 0 {
            try await Task.sleep(nanoseconds: config.connectivityDelay)
        }
        if let error = config.connectivityErrors[endpoint.baseURL] { throw error }
        return config.connectivityOutcomes[endpoint.baseURL]
            ?? ConnectivityProbeOutcome(latency: 0.1, httpStatus: 200)
    }

    func business(_ endpoint: APIEndpoint, _ timeout: TimeInterval) async throws -> BusinessProbeOutcome {
        businessCalls.append((endpoint, timeout))
        if config.businessDelay > 0 {
            try await Task.sleep(nanoseconds: config.businessDelay)
        }
        if let error = config.businessErrors[endpoint.baseURL] { throw error }
        return config.businessOutcomes[endpoint.baseURL]
            ?? BusinessProbeOutcome(latency: 0.1, httpStatus: 200, businessValid: true)
    }
}

// MARK: - 并发 barrier 探针

/// 并发测试用 barrier：连通探针进入后挂起直到 releaseAll，记录 in-flight 峰值与到达顺序。
/// 用于确定性验证四端点真正并发（不依赖墙钟）。
actor BarrierProbes {
    private(set) var connectivityArrivals: [APIEndpoint] = []
    private(set) var maxInFlight = 0
    private var inFlight = 0
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var pendingConnectivity: [CheckedContinuation<ConnectivityProbeOutcome, Error>] = []
    private let outcome: ConnectivityProbeOutcome

    init(outcome: ConnectivityProbeOutcome = .init(latency: 0.1, httpStatus: 200)) {
        self.outcome = outcome
    }

    func connectivity(_ endpoint: APIEndpoint, _ timeout: TimeInterval) async throws -> ConnectivityProbeOutcome {
        inFlight += 1
        if inFlight > maxInFlight { maxInFlight = inFlight }
        connectivityArrivals.append(endpoint)
        resumeArrivalWaiters()
        let result: ConnectivityProbeOutcome = try await withCheckedThrowingContinuation { c in
            pendingConnectivity.append(c)
        }
        inFlight -= 1
        return result
    }

    /// 等待直到 N 个连通探针到达（确定性条件变量，不轮询墙钟）。
    func waitForArrivals(_ count: Int) async {
        while connectivityArrivals.count < count {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                arrivalWaiters.append(c)
            }
        }
    }

    /// 释放所有挂起的连通探针，返回预设结果。
    func releaseAll() {
        for c in pendingConnectivity { c.resume(returning: outcome) }
        pendingConnectivity.removeAll()
    }

    private func resumeArrivalWaiters() {
        for w in arrivalWaiters { w.resume() }
        arrivalWaiters.removeAll()
    }

    func business(_ endpoint: APIEndpoint, _ timeout: TimeInterval) async throws -> BusinessProbeOutcome {
        BusinessProbeOutcome(latency: 0.1, httpStatus: 200, businessValid: true)
    }
}

// MARK: - 测试线程安全辅助

/// 线程安全计数器（@unchecked Sendable，NSLock 保护）。
/// 用于 measuredAt 完成时间语义测试：探针与 clock 共享，证明调用顺序。
final class SharedCounter: @unchecked Sendable {
    private var value = 0
    private let lock = NSLock()

    @discardableResult
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

/// 线程安全布尔标志（@unchecked Sendable，NSLock 保护）。
/// 用于 timeout 取消测试：探针的 onCancel 回调设置标志。
final class SharedFlag: @unchecked Sendable {
    private var flag = false
    private let lock = NSLock()

    func set() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    func isSet() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

/// 取消测试的可控探针；NSLock 保护 continuation 注册与取消的竞态，保证挂起能退出。
final class CooperativeProbeHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ConnectivityProbeOutcome, Error>?
    private var cancellationReceived = false

    /// 探针调用：挂起直到被取消（onCancel resume throwing CancellationError）。
    func awaitSignal() async throws -> ConnectivityProbeOutcome {
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                self.lock.lock()
                let alreadyCancelled = self.cancellationReceived
                if alreadyCancelled {
                    self.continuation = nil
                } else {
                    self.continuation = c
                }
                self.lock.unlock()
                if alreadyCancelled {
                    c.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            self.lock.lock()
            self.cancellationReceived = true
            let c = self.continuation
            self.continuation = nil
            self.lock.unlock()
            c?.resume(throwing: CancellationError())
        }
    }

    var cancellationReceivedFlag: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancellationReceived
    }
}
