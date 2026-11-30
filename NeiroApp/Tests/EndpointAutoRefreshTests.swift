import Foundation
import XCTest
@testable import Neiro

@MainActor
final class EndpointAutoRefreshTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() async throws {
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        suites.removeAll()
        try await super.tearDown()
    }

    func testFirstUseRefreshesAndValidSnapshotIsReusedUntilExactExpiry() async throws {
        let clock = AutoRefreshClock()
        let router = AutoRefreshRouter(clock: clock)
        let policy = EndpointRoutingPolicy(clock: { clock.now() })
        let store = try makeStore(router: router, clock: clock, policy: policy)
        await store.refreshForRoutingIfNeeded()
        XCTAssertEqual(router.probeCount, 1)
        XCTAssertEqual(store.effectiveEndpointID, .mirror200)
        XCTAssertEqual(policy.resolveCandidates(for: .publicMetadataRead).first, EndpointID.mirror200.endpoint)

        await store.refreshForRoutingIfNeeded()
        clock.advance(599)
        await store.refreshForRoutingIfNeeded()
        XCTAssertEqual(router.probeCount, 1)
        clock.advance(1)
        await store.refreshForRoutingIfNeeded()
        XCTAssertEqual(router.probeCount, 2)
        XCTAssertEqual(store.snapshot(for: .mirror200)?.measuredAt, clock.now())
    }

    func testAllFailedProbesRetryAfterThirtySecondsWithoutRequestStorm() async throws {
        let clock = AutoRefreshClock()
        let router = AutoRefreshRouter(clock: clock, healthy: false)
        let store = try makeStore(router: router, clock: clock)
        await store.refreshForRoutingIfNeeded()
        XCTAssertEqual(router.probeCount, 1)
        XCTAssertNil(store.effectiveEndpointID)
        XCTAssertNotNil(store.measureError)
        for _ in 0..<10 { await store.refreshForRoutingIfNeeded() }
        clock.advance(29)
        await store.refreshForRoutingIfNeeded()
        XCTAssertEqual(router.probeCount, 1)
        clock.advance(1)
        await store.refreshForRoutingIfNeeded()
        XCTAssertEqual(router.probeCount, 2)
    }

    func testConcurrentCallersShareInFlightRefresh() async throws {
        let clock = AutoRefreshClock()
        let entered = expectation(description: "probe entered")
        let gate = AutoRefreshGate()
        defer { Task { await gate.release() } }
        let router = AutoRefreshRouter(clock: clock, gate: gate, onProbe: { entered.fulfill() })
        let store = try makeStore(router: router, clock: clock)
        let first = Task { await store.refreshForRoutingIfNeeded() }
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertTrue(store.hasInFlightMeasurement)
        let others = (0..<8).map { _ in Task { await store.refreshForRoutingIfNeeded() } }
        await gate.release()
        await first.value
        for task in others { await task.value }
        XCTAssertEqual(router.probeCount, 1)
        XCTAssertFalse(store.hasInFlightMeasurement)
        XCTAssertEqual(store.state, .loaded)
    }

    func testManualModeDoesNotProbeAndReturningToAutoRefreshes() async throws {
        let clock = AutoRefreshClock()
        let router = AutoRefreshRouter(clock: clock)
        let policy = EndpointRoutingPolicy(clock: { clock.now() })
        let store = try makeStore(router: router, clock: clock, policy: policy)
        store.setManual(.mirror300)
        await store.refreshForRoutingIfNeeded()
        XCTAssertEqual(router.probeCount, 0)
        XCTAssertEqual(policy.resolveCandidates(for: .publicMetadataRead), [EndpointID.mirror300.endpoint])
        store.setAuto()
        await store.refreshForRoutingIfNeeded()
        XCTAssertEqual(router.probeCount, 1)
        XCTAssertEqual(store.effectiveEndpointID, .mirror200)
    }

    func testCancellationBeforeMeasurementTaskStartsDoesNotRestoreMeasuringState() async throws {
        let clock = AutoRefreshClock()
        let unexpectedProbe = expectation(description: "cancelled task must not enter probe")
        unexpectedProbe.isInverted = true
        let router = AutoRefreshRouter(clock: clock, onProbe: { unexpectedProbe.fulfill() })
        let store = try makeStore(router: router, clock: clock)
        // 同一个 MainActor turn 内完成开始和取消，子任务尚无机会执行。
        store.startMeasurement()
        store.cancelMeasurement()
        await fulfillment(of: [unexpectedProbe], timeout: 0.1)
        XCTAssertEqual(router.probeCount, 0)
        XCTAssertEqual(store.state, .idle)
        XCTAssertFalse(store.hasInFlightMeasurement)
    }

    func testAPIClientPreparesPublicRoutingButKeepsAccountReadsAndWritesOnAuthority() async throws {
        let clock = AutoRefreshClock()
        let router = AutoRefreshRouter(clock: clock)
        let policy = EndpointRoutingPolicy(clock: { clock.now() })
        let store = try makeStore(router: router, clock: clock, policy: policy)
        let requests = AutoRefreshRequestLog()
        AutoRefreshURLProtocol.register(requests)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AutoRefreshURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Auto-Refresh-Test": requests.identifier]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel(); AutoRefreshURLProtocol.remove(requests) }
        let client = APIClient(session: session, policy: policy,
            prepareRouting: { await store.refreshForRoutingIfNeeded() })
        client.configureAuth(tokenProvider: { "test-token" }, onUnauthorized: {}, authority: EndpointID.official.endpoint)

        _ = try await client.get("/account", as: EmptyResponse.self, capability: .accountRead)
        XCTAssertEqual(router.probeCount, 0)
        _ = try await client.get("/public", as: EmptyResponse.self, capability: .publicMetadataRead)
        XCTAssertEqual(router.probeCount, 1)
        _ = try await client.post("/mutation", as: EmptyResponse.self, capability: .accountMutation)
        XCTAssertEqual(router.probeCount, 1)
        let log = requests.snapshot()
        XCTAssertEqual(log.map { $0.url?.host }, [
            EndpointID.official.endpoint.baseURL.host,
            EndpointID.mirror200.endpoint.baseURL.host,
            EndpointID.official.endpoint.baseURL.host
        ])
        XCTAssertEqual(log.first?.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
        XCTAssertNil(log[1].value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(log.last?.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
    }

    /// 冷启动没有健康快照时，可重放请求必须保留镜像灾备候选；
    /// 只回退主站会让主站不可达直接变成单点失败。不可重放能力保持单候选。
    func testColdStartCandidatesKeepMirrorFailover() {
        let clock = AutoRefreshClock()
        let policy = EndpointRoutingPolicy(clock: { clock.now() })

        XCTAssertEqual(policy.resolveCandidates(for: .publicMetadataRead).map { $0.baseURL.host },
                       ["api.asmr.one", "api.asmr-100.com", "api.asmr-200.com", "api.asmr-300.com"],
                       "冷启动无快照：主站首位 + 三镜像作为灾备候选")
        XCTAssertEqual(policy.resolveCandidates(for: .accountRead).map { $0.baseURL.host },
                       ["api.asmr.one"],
                       "不可重放请求仍为单候选")
    }

    private func makeStore(router: AutoRefreshRouter, clock: AutoRefreshClock,
                           policy: EndpointRoutingPolicy? = nil) throws -> EndpointSettingsStore {
        let suite = "Neiro.EndpointAutoRefresh.\(UUID().uuidString)"
        suites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return EndpointSettingsStore(router: router, defaults: defaults, clock: { clock.now() }, policy: policy)
    }
}

private final class AutoRefreshClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_700_000_000)
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return date }
    func advance(_ seconds: TimeInterval) { lock.lock(); defer { lock.unlock() }; date.addTimeInterval(seconds) }
}

private actor AutoRefreshGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

/// 仅替换网络探测边界；选择规则调用生产 EndpointRouter.select。
private final class AutoRefreshRouter: EndpointRouting, @unchecked Sendable {
    private let clock: AutoRefreshClock
    private let healthy: Bool
    private let gate: AutoRefreshGate?
    private let onProbe: @Sendable () -> Void
    private let lock = NSLock()
    private var count = 0
    private let selector = EndpointRouter(
        connectivityProbe: { _, _ in throw URLError(.unsupportedURL) },
        businessProbe: { _, _ in throw URLError(.unsupportedURL) })
    var probeCount: Int { lock.lock(); defer { lock.unlock() }; return count }

    init(clock: AutoRefreshClock, healthy: Bool = true, gate: AutoRefreshGate? = nil,
         onProbe: @escaping @Sendable () -> Void = {}) {
        self.clock = clock
        self.healthy = healthy
        self.gate = gate
        self.onProbe = onProbe
    }
    private func recordProbe() { lock.lock(); defer { lock.unlock() }; count += 1 }
    func probeAll() async throws -> [EndpointHealthSnapshot] {
        recordProbe()
        onProbe()
        await gate?.wait()
        try Task.checkCancellation()
        let now = clock.now()
        let snapshot: EndpointHealthSnapshot?
        if healthy {
            snapshot = .healthy(endpoint: EndpointID.mirror200.endpoint, latency: 0.1,
                measuredAt: now, validUntil: now.addingTimeInterval(600))
        } else {
            snapshot = .connectionProbeFailure(endpoint: EndpointID.official.endpoint, failure: .timeout,
                measuredAt: now, validUntil: now.addingTimeInterval(600))
        }
        guard let snapshot else { throw URLError(.badServerResponse) }
        return [snapshot]
    }
    func select(snapshots: [EndpointHealthSnapshot], at referenceDate: Date, current: EndpointSelection?) -> EndpointSelection? {
        selector.select(snapshots: snapshots, at: referenceDate, current: current)
    }
}

private final class AutoRefreshRequestLog: @unchecked Sendable {
    let identifier = UUID().uuidString
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    func append(_ request: URLRequest) { lock.lock(); defer { lock.unlock() }; requests.append(request) }
    func snapshot() -> [URLRequest] { lock.lock(); defer { lock.unlock() }; return requests }
}

private final class AutoRefreshURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var logs: [String: AutoRefreshRequestLog] = [:]
    static func register(_ log: AutoRefreshRequestLog) { lock.lock(); defer { lock.unlock() }; logs[log.identifier] = log }
    static func remove(_ log: AutoRefreshRequestLog) { lock.lock(); defer { lock.unlock() }; logs.removeValue(forKey: log.identifier) }
    override class func canInit(with request: URLRequest) -> Bool { request.value(forHTTPHeaderField: "X-Auto-Refresh-Test") != nil }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let log = request.value(forHTTPHeaderField: "X-Auto-Refresh-Test").flatMap { Self.logs[$0] }
        Self.lock.unlock()
        guard let log, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        log.append(request)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
