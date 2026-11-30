import XCTest
@testable import Neiro

// MARK: - APIClient 路由
// 请求 mock 按测试 token 隔离；取消只依赖 URLSession 生命周期，不向客户端伪造回调。

private struct CountResp: Decodable, Equatable {
    let count: Int
}

private struct PostBody: Encodable {
    let keyword: String
    let page: Int
}

/// 路由测试使用的登录响应模型，避免依赖生产登录响应类型。
private struct LoginResp: Decodable, Equatable {
    let token: String
}

/// 线程安全计数器，供并发认证回调断言调用次数。
private final class AuthCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func increment() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

/// 线程安全地保存取消请求的结果，避免测试等待可能无法完成的任务值。
private final class CancelResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?
    func setResult(_ r: Result<Void, Error>) { lock.lock(); result = r; lock.unlock() }
    var hasResult: Bool { lock.lock(); defer { lock.unlock() }; return result != nil }
    var error: Error? {
        lock.lock(); defer { lock.unlock() }
        if case .failure(let e) = result { return e }
        return nil
    }
    var didSucceed: Bool {
        lock.lock(); defer { lock.unlock() }
        if case .success = result { return true }
        return false
    }
}

private struct WorksListResp: Decodable, Equatable {
    let works: [Int]      // 简化为 id 数组
    let pagination: PaginationStub
}
private struct PaginationStub: Decodable, Equatable {
    let currentPage: Int
    let pageSize: Int
    let totalCount: Int
}

/// 为 APIClient 路由测试提供隔离响应，并跟踪每个请求的完成或取消状态。
final class APIClientRoutingMockURLProtocol: URLProtocol {
    private static let lock = NSLock()
    /// 按测试 token 隔离响应与请求记录。
    private static var buckets: [String: Bucket] = [:]

    struct MockResp {
        let statusCode: Int
        let body: Data
        let headers: [String: String]
        init(statusCode: Int = 200, body: Data = Data(),
             headers: [String: String] = ["Content-Type": "application/json"]) {
            self.statusCode = statusCode; self.body = body; self.headers = headers
        }
    }
    struct LoggedReq {
        let host: String
        let path: String
        let authorization: String?
        let httpBody: Data?
    }
    final class Bucket {
        var responsesByHost: [String: MockResp] = [:]
        var hangMode = false
        var started = 0
        var completed = 0
        var stopped = 0
        var requestLog: [LoggedReq] = []
    }

    // MARK: - Mock 配置

    static func setResponse(_ resp: MockResp, forHost host: String, token: String) {
        lock.lock(); defer { lock.unlock() }
        bucket(for: token).responsesByHost[host] = resp
    }
    static func setHangMode(token: String) {
        lock.lock(); defer { lock.unlock() }
        bucket(for: token).hangMode = true
    }
    static func requestLog(token: String) -> [LoggedReq] {
        lock.lock(); defer { lock.unlock() }
        return bucket(for: token).requestLog
    }
    static func startedCount(token: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return bucket(for: token).started
    }
    static func completedCount(token: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return bucket(for: token).completed
    }
    static func stoppedCount(token: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return bucket(for: token).stopped
    }
    static func activeRequestCount(token: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        let b = bucket(for: token)
        return max(0, b.started - b.completed - b.stopped)
    }
    static func clear(token: String) {
        lock.lock(); defer { lock.unlock() }
        buckets[token] = nil
    }
    /// 检查是否所有已启动请求均已完成或停止。
    static func assertNoActive(token: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let b = bucket(for: token)
        return b.started == b.completed + b.stopped && b.started - b.completed - b.stopped == 0
    }
    /// 有限时等待指定数量的请求进入 URLProtocol，超时返回 `false`。
    @discardableResult
    static func waitForStart(token: String, atLeast count: Int, timeout: TimeInterval = 2) -> Bool {
        let cond = NSCondition()
        cond.lock()
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            lock.lock()
            let cur = bucket(for: token).started
            lock.unlock()
            if cur >= count { cond.unlock(); return true }
            if Date() > deadline { cond.unlock(); return false }
            cond.wait(until: Date().addingTimeInterval(0.01))
        }
    }
    private static func bucket(for token: String) -> Bucket {
        if let b = buckets[token] { return b }
        let b = Bucket()
        buckets[token] = b
        return b
    }

    // MARK: - 请求终止状态

    private let instanceLock = NSLock()
    private var didComplete = false
    private var didStop = false

    private var token: String { request.value(forHTTPHeaderField: "X-Test-Token") ?? "" }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let host = url.host ?? ""
        let path = url.path
        let auth = request.value(forHTTPHeaderField: "Authorization")
        Self.lock.lock()
        let b = Self.bucket(for: token)
        b.started += 1
        let resp = b.responsesByHost[host]
        let hang = b.hangMode
        Self.lock.unlock()

        do {
            let body = try Self.bodyData(from: request)
            Self.lock.lock()
            Self.bucket(for: token).requestLog.append(LoggedReq(host: host, path: path, authorization: auth, httpBody: body))
            Self.lock.unlock()
        } catch {
            XCTFail("读取请求体失败：\(error)")
            if tryComplete() {
                Self.recordCompleted(token: token)
                client?.urlProtocol(self, didFailWithError: error)
            }
            return
        }

        if hang {
            // 保持请求挂起，由 URLSession 在取消时调用 stopLoading。
            return
        }
        guard let resp else {
            // 未配置响应时模拟传输错误，供 fallback 测试使用。
            if tryComplete() {
                Self.recordCompleted(token: token)
                client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            }
            return
        }
        let http = HTTPURLResponse(url: url, statusCode: resp.statusCode,
                                   httpVersion: nil,
                                   headerFields: resp.headers)!
        if tryComplete() {
            Self.recordCompleted(token: token)
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: resp.body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        if tryStop() {
            Self.recordStopped(token: token)
        }
    }

    /// URLSession 可将请求体转换为流；按实际传输字节记录，不重新编码测试输入。
    private static func bodyData(from request: URLRequest) throws -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var body = Data()
        let bufferCapacity = 4096
        var buffer = [UInt8](repeating: 0, count: bufferCapacity)
        while true {
            let count = stream.read(&buffer, maxLength: bufferCapacity)
            if count < 0 { throw stream.streamError ?? URLError(.cannotDecodeContentData) }
            if count == 0 { return body }
            body.append(contentsOf: buffer.prefix(count))
        }
    }

    private func tryComplete() -> Bool {
        instanceLock.lock()
        defer { instanceLock.unlock() }
        if didComplete || didStop { return false }
        didComplete = true
        return true
    }
    private func tryStop() -> Bool {
        instanceLock.lock()
        defer { instanceLock.unlock() }
        if didComplete || didStop { return false }
        didStop = true
        return true
    }

    private static func recordCompleted(token: String) {
        lock.lock(); defer { lock.unlock() }
        bucket(for: token).completed += 1
    }
    private static func recordStopped(token: String) {
        lock.lock(); defer { lock.unlock() }
        bucket(for: token).stopped += 1
    }
}

final class APIClientRoutingTests: XCTestCase {

    private let officialHost = "api.asmr.one"
    private let mirror200Host = "api.asmr-200.com"
    private let mirror100Host = "api.asmr-100.com"
    private var token: String!

    override func setUp() {
        super.setUp()
        token = UUID().uuidString
    }

    override func tearDown() {
        XCTAssertTrue(APIClientRoutingMockURLProtocol.assertNoActive(token: token),
                      "tearDown 时仍有活跃请求（started != completed + stopped）")
        APIClientRoutingMockURLProtocol.clear(token: token)
        super.tearDown()
    }

    // MARK: - 辅助

    private func json(_ s: String) -> Data { Data(s.utf8) }

    /// 构造带固定测量时刻和有效期的路由快照。
    private func snapshot(now: Date,
                           selectionMode: EndpointSelectionMode = .auto,
                           autoSelected: EndpointID? = nil,
                           usable: [EndpointID] = [],
                           validFor seconds: TimeInterval = 600) -> EndpointRoutingSnapshot {
        let validUntil = now.addingTimeInterval(seconds)
        var ids = usable
        if let a = autoSelected, !ids.contains(a) { ids.append(a) }
        let validUntilByEndpoint = Dictionary(uniqueKeysWithValues: ids.map { ($0, validUntil) })
        return EndpointRoutingSnapshot(selectionMode: selectionMode,
                                        autoSelectedEndpointID: autoSelected,
                                        usableEndpoints: usable,
                                        validUntilByEndpoint: validUntilByEndpoint,
                                        measuredAt: now)
    }

    private func makeClient(policy: EndpointRoutingPolicy?) -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [APIClientRoutingMockURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Test-Token": token]
        let session = URLSession(configuration: config)
        return APIClient(session: session, policy: policy)
    }

    private func policyWith(snapshot: EndpointRoutingSnapshot, now: Date) -> EndpointRoutingPolicy {
        EndpointRoutingPolicy(initial: snapshot, clock: { now })
    }

    func test429PreservesRetryAfterAndStopsBeforeTryingMirrors() async throws {
        let absoluteDate = "Fri, 01 Jan 2100 00:00:00 GMT"
        for header in [nil, "120", absoluteDate, "invalid"] as [String?] {
            APIClientRoutingMockURLProtocol.clear(token: token)
            let now = Date()
            let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
            var headers = ["Content-Type": "application/json"]
            if let header { headers["Retry-After"] = header }
            APIClientRoutingMockURLProtocol.setResponse(
                .init(statusCode: 429, body: Data("Too many requests".utf8), headers: headers),
                forHost: officialHost, token: token)
            APIClientRoutingMockURLProtocol.setResponse(
                .init(body: json(#"{"count":5}"#)), forHost: mirror200Host, token: token)
            let client = makeClient(policy: policyWith(snapshot: snap, now: now))

            do {
                _ = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)
                XCTFail("HTTP 429 must retain its rate-limit classification")
            } catch AsmrAPIError.rateLimited(let retryAfter) {
                if header == "120" {
                    let deadline = try XCTUnwrap(retryAfter)
                    XCTAssertGreaterThanOrEqual(deadline, now.addingTimeInterval(120))
                    XCTAssertLessThanOrEqual(deadline, Date().addingTimeInterval(120))
                } else if header == absoluteDate {
                    XCTAssertEqual(retryAfter, Date(timeIntervalSince1970: 4_102_444_800))
                } else {
                    XCTAssertNil(retryAfter, "Missing or malformed Retry-After uses the lookup backoff")
                }
            }
            XCTAssertEqual(APIClientRoutingMockURLProtocol.requestLog(token: token).map(\.host), [officialHost],
                           "Rate limiting must stop the request before another mirror is attempted")
        }
    }

    // MARK: - 5xx fallback

    func test5xxFallbackThenSuccess() async throws {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 500, body: Data()), forHost: officialHost, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":5}"#)), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        let resp = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)

        XCTAssertEqual(resp.count, 5)
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.count, 2, "恰好 2 次请求（主站 + 镜像）")
        XCTAssertEqual(log[0].host, officialHost)
        XCTAssertEqual(log[1].host, mirror200Host)
    }

    func test5xxAllFail() async {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 500, body: Data()), forHost: officialHost, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 500, body: Data()), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        do {
            _ = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)
            XCTFail("应抛错")
        } catch AsmrAPIError.httpStatus(let code, _) {
            XCTAssertEqual(code, 500)
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
        XCTAssertEqual(APIClientRoutingMockURLProtocol.requestLog(token: token).count, 2, "budget 用尽")
    }

    // MARK: - 4xx 不 fallback

    func test4xxNoFallback() async {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 404, body: Data()), forHost: officialHost, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        do {
            _ = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)
            XCTFail("应抛错")
        } catch AsmrAPIError.httpStatus(let code, _) {
            XCTAssertEqual(code, 404)
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
        XCTAssertEqual(APIClientRoutingMockURLProtocol.requestLog(token: token).count, 1, "4xx 不 fallback")
    }

    // MARK: - 401 认证语义

    /// 公开读 401：不调用 onUnauthorized、不 fallback、抛 unauthorized。
    func testPublic401NoLogoutNoFallback() async {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 401, body: Data()), forHost: officialHost, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        let counter = AuthCallCounter()
        client.configureAuth(tokenProvider: { "tok" }, onUnauthorized: { counter.increment() })

        do {
            _ = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)
            XCTFail("应抛 unauthorized")
        } catch AsmrAPIError.unauthorized {
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
        XCTAssertEqual(counter.value, 0, "公开读 401 不触发 onUnauthorized（capability.requiresAuth=false）")
        XCTAssertEqual(APIClientRoutingMockURLProtocol.requestLog(token: token).count, 1, "401 不 fallback")
    }

    /// 账户读 401：调用 onUnauthorized 恰好一次、不 fallback、抛 unauthorized。
    func testAccount401CallsUnauthorizedOnceNoFallback() async {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 401, body: Data()), forHost: officialHost, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        let counter = AuthCallCounter()
        client.configureAuth(tokenProvider: { "tok" }, onUnauthorized: { counter.increment() })

        do {
            _ = try await client.get("/api/review", as: CountResp.self, capability: .accountRead)
            XCTFail("应抛 unauthorized")
        } catch AsmrAPIError.unauthorized {
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
        XCTAssertEqual(counter.value, 1, "账户读 401 调用 onUnauthorized 恰好一次")
        XCTAssertEqual(APIClientRoutingMockURLProtocol.requestLog(token: token).count, 1, "账户读单候选不 fallback")
    }

    // MARK: - Bearer 注入

    /// 公开读不带 Bearer（capability.requiresAuth=false）。
    func testNoBearerForPublicRead() async throws {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: officialHost, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))
        client.configureAuth(tokenProvider: { "mytoken" }, onUnauthorized: { })

        _ = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)

        XCTAssertNil(APIClientRoutingMockURLProtocol.requestLog(token: token).first?.authorization,
                     "公开读不带 Bearer")
    }

    /// 账户读带 Bearer（capability.requiresAuth=true）。
    func testBearerForAccountRead() async throws {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: officialHost, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))
        client.configureAuth(tokenProvider: { "mytoken" }, onUnauthorized: { })

        _ = try await client.get("/api/review", as: CountResp.self, capability: .accountRead)

        XCTAssertEqual(APIClientRoutingMockURLProtocol.requestLog(token: token).first?.authorization,
                       "Bearer mytoken", "账户读带 Bearer")
    }

    // MARK: - 认证请求不附带凭据或 fallback

    /// login（authentication）：不带旧 Bearer、401 不 logout、单候选不 fallback。
    func testAuthenticationNoBearerNoFallback() async {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 401, body: Data()), forHost: officialHost, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))
        // 登录请求不得携带已有凭据。
        client.configureAuth(tokenProvider: { "oldtoken" }, onUnauthorized: { })

        do {
            _ = try await client.post("/api/auth/me", body: PostBody(keyword: "x", page: 1),
                                       as: CountResp.self, capability: .authentication)
            XCTFail("应抛 unauthorized")
        } catch AsmrAPIError.unauthorized {
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.count, 1, "authentication 单候选不 fallback")
        XCTAssertNil(log.first?.authorization, "login 不带旧 Bearer")
    }

    // MARK: - 解码失败 fallback

    func testDecodeFailureFallback() async throws {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: Data("not json".utf8)), forHost: officialHost, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":7}"#)), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        let resp = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)

        XCTAssertEqual(resp.count, 7)
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.count, 2)
        XCTAssertEqual(log[0].host, officialHost)
        XCTAssertEqual(log[1].host, mirror200Host)
    }

    // MARK: - 传输错误 fallback

    func testTransportErrorFallback() async throws {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        // 主站不配置响应 → mock 抛 URLError(.cannotFindHost)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":3}"#)), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        let resp = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)

        XCTAssertEqual(resp.count, 3)
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.count, 2)
        XCTAssertEqual(log[0].host, officialHost)
        XCTAssertEqual(log[1].host, mirror200Host)
    }

    // MARK: - 取消不 fallback

    func testCancellationDoesNotFallback() async {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        APIClientRoutingMockURLProtocol.setHangMode(token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        // 在有界 expectation 中收集取消结果，避免等待可能无法完成的任务值。
        let resultBox = CancelResultBox()
        let completionExpectation = XCTestExpectation(description: "取消请求应完成并写入结果")
        let requestToken: String = token
        // URLSession 的取消结果与 URLProtocol 的终止回调可能分别到达。
        let stoppedExpectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            APIClientRoutingMockURLProtocol.stoppedCount(token: requestToken) >= 1
                && APIClientRoutingMockURLProtocol.assertNoActive(token: requestToken)
        }, object: nil)
        let task = Task {
            do {
                _ = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)
                resultBox.setResult(.success(()))
            } catch {
                resultBox.setResult(.failure(error))
            }
            completionExpectation.fulfill()
        }
        XCTAssertTrue(APIClientRoutingMockURLProtocol.waitForStart(token: token, atLeast: 1, timeout: 2),
                      "主站请求应在有界时间内进入 URLProtocol")
        XCTAssertGreaterThanOrEqual(APIClientRoutingMockURLProtocol.startedCount(token: token), 1, "主站请求已发起")
        task.cancel()

        await fulfillment(of: [completionExpectation, stoppedExpectation], timeout: 5)

        // 超时后失败并清理，不等待可能仍挂起的任务。
        guard resultBox.hasResult else {
            XCTFail("取消未在有界时间内完成（G2 挂起风险）")
            return
        }

        XCTAssertFalse(resultBox.didSucceed, "取消应抛错而非成功返回")
        if let err = resultBox.error {
            XCTAssertTrue(err is CancellationError || (err as? URLError)?.code == .cancelled,
                          "应为取消错误，实际：\(err)")
        }

        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.filter { $0.host == mirror200Host }.count, 0, "取消后不 fallback 到镜像")
        XCTAssertGreaterThanOrEqual(log.filter { $0.host == officialHost }.count, 1, "主站请求已发起")
        // 每个请求只能完成或停止一次，测试结束时活跃请求应归零。
        let started = APIClientRoutingMockURLProtocol.startedCount(token: token)
        let completed = APIClientRoutingMockURLProtocol.completedCount(token: token)
        let stopped = APIClientRoutingMockURLProtocol.stoppedCount(token: token)
        XCTAssertEqual(started, completed + stopped, "started == completed + stopped")
        XCTAssertEqual(APIClientRoutingMockURLProtocol.activeRequestCount(token: token), 0, "active == 0")
        XCTAssertGreaterThanOrEqual(stopped, 1, "stopLoading 记录终止（不调 client 回调）")
    }

    // MARK: - 手动模式不 fallback

    /// manual + publicMetadataRead：即使 capability 允许 fallback，只请求 pinned 单候选。
    func testManualNoFallback() async {
        let now = Date()
        let snap = snapshot(now: now, selectionMode: .manual(.mirror200),
                            usable: [.official, .mirror200])
        // pinned mirror200 返回 503；official 配置 200 但不应被请求
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 503, body: Data()), forHost: mirror200Host, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: officialHost, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        do {
            _ = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)
            XCTFail("应抛 503")
        } catch AsmrAPIError.httpStatus(let code, _) {
            XCTAssertEqual(code, 503)
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.count, 1, "manual 固定单候选，不 fallback")
        XCTAssertEqual(log.first?.host, mirror200Host, "请求 pinned 镜像")
    }

    // MARK: - 过期候选过滤

    /// effective 过期 + 镜像过期 → 回退 official（无有效候选）。
    func testExpiredAutoFilteringFallsBackToOfficial() async throws {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200], validFor: -1)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":9}"#)), forHost: officialHost, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        let resp = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)

        XCTAssertEqual(resp.count, 9)
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.count, 1, "过期候选过滤后回退 official 单候选")
        XCTAssertEqual(log.first?.host, officialHost)
    }

    /// effective 过期但 mirror200 未过期 → 跳过 effective，仅 mirror200（不再追加 official）。
    func testExpiredEffectiveSkipsToUsable() async throws {
        let now = Date()
        let validUntil = now.addingTimeInterval(600)
        let validUntilByEndpoint: [EndpointID: Date] = [
            .official: now.addingTimeInterval(-1),       // 过期
            .mirror200: validUntil                       // 未过期
        ]
        let snap = EndpointRoutingSnapshot(selectionMode: .auto,
                                            autoSelectedEndpointID: .official,
                                            usableEndpoints: [.official, .mirror200],
                                            validUntilByEndpoint: validUntilByEndpoint,
                                            measuredAt: now)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":2}"#)), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        let resp = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)

        XCTAssertEqual(resp.count, 2)
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.count, 1, "过期 effective 跳过，仅未过期 mirror200")
        XCTAssertEqual(log.first?.host, mirror200Host)
    }

    // MARK: - 去重与请求预算

    /// 快照包含重复 ID 时，首候选成功便停止，不重复请求。
    func testDedupBudgetNoDuplicateRequests() async throws {
        let now = Date()
        // 构造重复 official 的 usable 列表（模拟外部构造异常）
        let snap = EndpointRoutingSnapshot(selectionMode: .auto,
                                            autoSelectedEndpointID: .official,
                                            usableEndpoints: [.mirror200, .official, .mirror200, .official],
                                            validUntilByEndpoint: [
                                                .official: now.addingTimeInterval(600),
                                                .mirror200: now.addingTimeInterval(600)
                                            ],
                                            measuredAt: now)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: officialHost, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        _ = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)

        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.count, 1, "去重后首候选成功即返回，不重复请求")
        XCTAssertEqual(log.first?.host, officialHost, "effective 优先")
    }

    // MARK: - 无路由策略时使用自定义 base URL

    /// 无 policy：使用 init(baseURL:) 自定义端点，不硬编码 official。
    func testCustomBaseURLNoPolicy() async throws {
        let customHost = "my-self-host.example.com"
        let customBaseURL = URL(string: "https://\(customHost)")!
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":8}"#)), forHost: customHost, token: token)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [APIClientRoutingMockURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Test-Token": token]
        let session = URLSession(configuration: config)
        let client = APIClient(baseURL: customBaseURL, session: session, policy: nil)

        let resp = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)

        XCTAssertEqual(resp.count, 8)
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.count, 1)
        XCTAssertEqual(log.first?.host, customHost, "无 policy 用 init baseURL，不硬编码 official")
        XCTAssertEqual(client.effectiveBaseURL, customBaseURL)
    }

    // MARK: - accountMutation 不重放

    func testAccountMutationNotReplayed() async {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 503, body: Data()), forHost: officialHost, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))
        client.configureAuth(tokenProvider: { "route-test-token" }, onUnauthorized: {})

        do {
            _ = try await client.put("/api/review", body: PostBody(keyword: "x", page: 1),
                                     as: EmptyResponse.self, capability: .accountMutation)
            XCTFail("应抛错")
        } catch AsmrAPIError.httpStatus(let code, _) {
            XCTAssertEqual(code, 503)
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.count, 1, "mutation 不重放，单候选")
        XCTAssertEqual(log.first?.host, officialHost)
    }

    func testAccountReadSingleCandidateNoFallback() async {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 500, body: Data()), forHost: officialHost, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))
        client.configureAuth(tokenProvider: { "route-test-token" }, onUnauthorized: {})

        do {
            _ = try await client.get("/api/review", as: CountResp.self, capability: .accountRead)
            XCTFail("应抛错")
        } catch AsmrAPIError.httpStatus(let code, _) {
            XCTAssertEqual(code, 500)
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.count, 1, "accountRead 单候选不 fallback")
        XCTAssertEqual(log.first?.host, officialHost)
    }

    // MARK: - 空快照回退官方

    func testEmptySnapshotFallsBackToOfficial() async throws {
        let now = Date()
        let policy = EndpointRoutingPolicy(initial: .empty, clock: { now })
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":9}"#)), forHost: officialHost, token: token)
        let client = makeClient(policy: policy)

        let resp = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)

        XCTAssertEqual(resp.count, 9)
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.count, 1)
        XCTAssertEqual(log.first?.host, officialHost)
    }

    // MARK: - 并发请求与路由快照更新

    /// 两并发请求各自 fallback，无全局 baseURL 突变串扰。
    func testConcurrentRequestsNoDrift() async throws {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 500, body: Data()), forHost: officialHost, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        async let aResp = client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)
        async let bResp = client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)
        let (a, b) = try await (aResp, bResp)

        XCTAssertEqual(a.count, 1)
        XCTAssertEqual(b.count, 1)
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.count, 4, "两请求各自 fallback：2×主站(500) + 2×镜像(200)")
        XCTAssertEqual(log.filter { $0.host == officialHost }.count, 2)
        XCTAssertEqual(log.filter { $0.host == mirror200Host }.count, 2)
    }

    /// 两次请求之间更新策略，后一次请求使用新快照。
    func testPolicyMidUpdateNoDrift() async throws {
        let now = Date()
        // 初始：official 500 → mirror200 200
        let snap1 = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        let policy = EndpointRoutingPolicy(initial: snap1, clock: { now })
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 500, body: Data()), forHost: officialHost, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: mirror200Host, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":2}"#)), forHost: mirror100Host, token: token)
        let snap2 = snapshot(now: now, autoSelected: .mirror200, usable: [.mirror200, .mirror100])
        let client = makeClient(policy: policy)

        // 请求 A：official 500 → fallback mirror200 200（旧快照候选）
        let respA = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)
        XCTAssertEqual(respA.count, 1, "请求 A 用旧快照 fallback 到 mirror200")

        // 更新 policy 快照（模拟测速刷新）
        policy.update(snap2)

        // 新快照先选 mirror200，应使用它的响应而非 mirror100 的不同结果。
        let respB = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)
        XCTAssertEqual(respB.count, 1, "请求 B 用新快照 effective=mirror200 命中")
    }

    // MARK: - POST body 跨候选保持一致

    /// 公开只读 POST 回退到第二候选时，两次请求的 body 字节必须相同。
    func testPostBodyEncodedOnceAcrossCandidates() async throws {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 500, body: Data()), forHost: officialHost, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        let body = PostBody(keyword: "测试", page: 3)
        _ = try await client.post("/api/search/", body: body, as: CountResp.self,
                                   capability: .publicReadOnlyPost)

        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.count, 2, "两候选")
        let bodyA = log[0].httpBody
        let bodyB = log[1].httpBody
        XCTAssertNotNil(bodyA)
        XCTAssertNotNil(bodyB)
        XCTAssertEqual(bodyA, bodyB, "两候选 httpBody 字节完全相同（body 只编码一次）")
        let capturedBytes = try XCTUnwrap(bodyA)
        let captured = try XCTUnwrap(try JSONSerialization.jsonObject(with: capturedBytes) as? [String: Any])
        XCTAssertEqual(captured["keyword"] as? String, body.keyword)
        XCTAssertEqual(captured["page"] as? Int, body.page)
    }

    // MARK: - 业务空响应验证

    /// 合法空库（totalCount==0）：不 fallback，直接返回空。
    func testBusinessLegalEmptyNoFallback() async throws {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        let emptyLegal = #"{"works":[],"pagination":{"currentPage":1,"pageSize":20,"totalCount":0}}"#
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(emptyLegal)), forHost: officialHost, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"works":[1],"pagination":{"currentPage":1,"pageSize":20,"totalCount":1}}"#)), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        let validator: (WorksListResp) -> BusinessValidation = { resp in
            if resp.works.isEmpty && resp.pagination.totalCount > 0 && resp.pagination.currentPage == 1 {
                return .anomaly("首页空但 totalCount>0")
            }
            return .ok
        }
        let resp = try await client.get("/api/works", as: WorksListResp.self,
                                         capability: .publicMetadataRead, validator: validator)

        XCTAssertTrue(resp.works.isEmpty, "合法空库直接返回空")
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.count, 1, "合法空库不 fallback")
        XCTAssertEqual(log.first?.host, officialHost)
    }

    /// 业务异常（page1 空 + totalCount>0）：fallback 到镜像成功。
    func testBusinessAnomalyEmptyFallsBackToMirror() async throws {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        let anomaly = #"{"works":[],"pagination":{"currentPage":1,"pageSize":20,"totalCount":50}}"#
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(anomaly)), forHost: officialHost, token: token)
        let goodMirror = #"{"works":[1,2],"pagination":{"currentPage":1,"pageSize":20,"totalCount":50}}"#
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(goodMirror)), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        let validator: (WorksListResp) -> BusinessValidation = { resp in
            if resp.works.isEmpty && resp.pagination.totalCount > 0 && resp.pagination.currentPage == 1 {
                return .anomaly("首页空但 totalCount>0")
            }
            return .ok
        }
        let resp = try await client.get("/api/works", as: WorksListResp.self,
                                         capability: .publicMetadataRead, validator: validator)

        XCTAssertEqual(resp.works.count, 2, "异常空 → fallback 到镜像成功")
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.count, 2)
        XCTAssertEqual(log[1].host, mirror200Host)
    }

    /// 全候选业务异常：抛 .business。
    func testAllBusinessAnomalyThrowsBusiness() async {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        let anomaly = #"{"works":[],"pagination":{"currentPage":1,"pageSize":20,"totalCount":50}}"#
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(anomaly)), forHost: officialHost, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(anomaly)), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        let validator: (WorksListResp) -> BusinessValidation = { resp in
            if resp.works.isEmpty && resp.pagination.totalCount > 0 && resp.pagination.currentPage == 1 {
                return .anomaly("首页空但 totalCount>0")
            }
            return .ok
        }
        do {
            _ = try await client.get("/api/works", as: WorksListResp.self,
                                     capability: .publicMetadataRead, validator: validator)
            XCTFail("应抛 business")
        } catch AsmrAPIError.business {
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.count, 2, "全候选业务异常用尽 budget")
    }

    // MARK: - effectiveBaseURL 绑定

    func testEffectiveBaseURLReflectsPolicy() {
        let now = Date()
        let snap = snapshot(now: now, selectionMode: .manual(.mirror200), usable: [.mirror200])
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))
        XCTAssertEqual(client.effectiveBaseURL, EndpointID.mirror200.baseURL)
    }

    func testEffectiveBaseURLFallsBackWithoutPolicy() {
        let client = APIClient()  // 无 policy
        XCTAssertEqual(client.effectiveBaseURL, APIClient.defaultBaseURL)
    }

    func testCoverURLBindsToEffectiveEndpoint() {
        let now = Date()
        let snap = snapshot(now: now, selectionMode: .manual(.mirror200), usable: [.mirror200])
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))
        let url = client.coverURL(workId: 42, type: "main")
        XCTAssertEqual(url.host, "api.asmr-200.com")
        XCTAssertTrue(url.path.hasSuffix("/api/cover/42"))
    }

    /// 显式 base URL 参数覆盖当前有效端点。
    func testCoverURLExplicitBaseURL() {
        let client = APIClient()  // 无 policy，effective=默认主站
        let customBase = URL(string: "https://api.asmr-100.com")!
        let url = client.coverURL(workId: 7, type: "240x240", baseURL: customBase)
        XCTAssertEqual(url.host, "api.asmr-100.com", "显式 baseURL 覆盖 effective")
        XCTAssertTrue(url.path.hasSuffix("/api/cover/7"))
    }

    // MARK: - 候选顺序保留有效端点与延迟排序

    /// effective 优先，其余候选保持 usableEndpoints 传入的延迟顺序，不按 EndpointID.allCases 重排。
    func testCandidateOrderPreservesEffectiveFirstAndLatency() {
        let now = Date()
        let validUntil = now.addingTimeInterval(600)
        // Store push 的延迟顺序：mirror100 < mirror200 < official；effective=mirror200
        let snap = EndpointRoutingSnapshot(
            selectionMode: .auto,
            autoSelectedEndpointID: .mirror200,
            usableEndpoints: [.mirror100, .mirror200, .official],
            validUntilByEndpoint: [.official: validUntil, .mirror100: validUntil, .mirror200: validUntil],
            measuredAt: now)
        let policy = EndpointRoutingPolicy(initial: snap, clock: { now })
        let candidates = policy.resolveCandidates(for: .publicMetadataRead)
        XCTAssertEqual(candidates.map { $0.baseURL.host },
                       ["api.asmr-200.com", "api.asmr-100.com", "api.asmr.one"])
    }

    /// 重复 ID 稳定去重：仅 Set 去重，不重排，重复 ID 只出现一次。
    func testCandidateOrderDedupStable() {
        let now = Date()
        let validUntil = now.addingTimeInterval(600)
        let snap = EndpointRoutingSnapshot(
            selectionMode: .auto,
            autoSelectedEndpointID: .official,
            usableEndpoints: [.mirror200, .official, .mirror200],  // mirror200 重复
            validUntilByEndpoint: [.official: validUntil, .mirror200: validUntil],
            measuredAt: now)
        let policy = EndpointRoutingPolicy(initial: snap, clock: { now })
        let candidates = policy.resolveCandidates(for: .publicMetadataRead)
        XCTAssertEqual(candidates.map { $0.baseURL.host },
                       ["api.asmr.one", "api.asmr-200.com"])
    }

    // MARK: - 过期端点的有效 URL 规则

    /// auto selected 过期 → effectiveBaseURL 回退 init baseURL（默认官方）。
    func testEffectiveURLAutoExpiredFallsBackToBaseURL() {
        let now = Date()
        let snap = EndpointRoutingSnapshot(
            selectionMode: .auto,
            autoSelectedEndpointID: .mirror200,
            usableEndpoints: [.mirror200],
            validUntilByEndpoint: [.mirror200: now.addingTimeInterval(-1)],  // 已过期
            measuredAt: now)
        let policy = EndpointRoutingPolicy(initial: snap, clock: { now })
        let client = makeClient(policy: policy)
        XCTAssertEqual(client.effectiveBaseURL, APIClient.defaultBaseURL,
                     "auto 过期 effective URL 回退 init baseURL")
    }

    /// manual pinned 过期 → 仍 pinned，不回退。
    func testEffectiveURLManualExpiredStaysPinned() {
        let now = Date()
        let snap = EndpointRoutingSnapshot(
            selectionMode: .manual(.mirror200),
            autoSelectedEndpointID: nil,
            usableEndpoints: [.mirror200],
            validUntilByEndpoint: [.mirror200: now.addingTimeInterval(-1)],  // 已过期
            measuredAt: now)
        let policy = EndpointRoutingPolicy(initial: snap, clock: { now })
        let client = makeClient(policy: policy)
        XCTAssertEqual(client.effectiveBaseURL, EndpointID.mirror200.baseURL,
                     "manual pinned 不过期过滤")
    }

    /// policy 更新后 effectiveBaseURL 变更。
    func testEffectiveURLPolicyUpdateChangesURL() {
        let now = Date()
        let validUntil = now.addingTimeInterval(600)
        let snap1 = EndpointRoutingSnapshot(
            selectionMode: .auto, autoSelectedEndpointID: .official,
            usableEndpoints: [.official],
            validUntilByEndpoint: [.official: validUntil], measuredAt: now)
        let policy = EndpointRoutingPolicy(initial: snap1, clock: { now })
        let client = makeClient(policy: policy)
        let urlBefore = client.effectiveBaseURL
        XCTAssertEqual(urlBefore, EndpointID.official.baseURL)
        let snap2 = EndpointRoutingSnapshot(
            selectionMode: .auto, autoSelectedEndpointID: .mirror200,
            usableEndpoints: [.mirror200],
            validUntilByEndpoint: [.mirror200: validUntil], measuredAt: now)
        policy.update(snap2)
        let urlAfter = client.effectiveBaseURL
        XCTAssertEqual(urlAfter, EndpointID.mirror200.baseURL, "policy 更新后 effectiveBaseURL 变更")
        XCTAssertNotEqual(urlBefore, urlAfter)
    }

    // MARK: - 按请求页码验证列表响应

    /// requestedPage>1 空 → ok（超出末页正常空返回），不 fallback。
    func testRequestedPageGreaterThan1EmptyOK() async throws {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        let empty = #"{"works":[],"pagination":{"currentPage":2,"pageSize":20,"totalCount":50}}"#
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(empty)), forHost: officialHost, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"works":[1],"pagination":{"currentPage":2,"pageSize":20,"totalCount":50}}"#)), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        let requestedPage = 2
        let validator: (WorksListResp) -> BusinessValidation = { resp in
            if resp.works.isEmpty && resp.pagination.totalCount > 0 && requestedPage == 1 {
                return .anomaly("首页空但 totalCount>0")
            }
            return .ok
        }
        let resp = try await client.get("/api/works", as: WorksListResp.self,
                                         capability: .publicMetadataRead, validator: validator)
        XCTAssertTrue(resp.works.isEmpty, "requestedPage>1 空返回 ok 不 fallback")
        XCTAssertEqual(APIClientRoutingMockURLProtocol.requestLog(token: token).count, 1, "不 fallback")
    }

    /// requestedPage==1 + 响应伪造 currentPage=2 仍判 anomaly，避免错误镜像绕过。
    func testRequestedPageIgnoresForgedResponseCurrentPage() async {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        // 官方 anomaly（currentPage=1），镜像伪造 currentPage=2 企图绕过
        let anomaly = #"{"works":[],"pagination":{"currentPage":1,"pageSize":20,"totalCount":50}}"#
        let forged = #"{"works":[],"pagination":{"currentPage":2,"pageSize":20,"totalCount":50}}"#
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(anomaly)), forHost: officialHost, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(forged)), forHost: mirror200Host, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))

        let requestedPage = 1
        let validator: (WorksListResp) -> BusinessValidation = { resp in
            // factory 语义：以 requestedPage 为准，不信任 resp.pagination.currentPage
            if resp.works.isEmpty && resp.pagination.totalCount > 0 && requestedPage == 1 {
                return .anomaly("首页空但 totalCount>0")
            }
            return .ok
        }
        do {
            _ = try await client.get("/api/works", as: WorksListResp.self,
                                     capability: .publicMetadataRead, validator: validator)
            XCTFail("应抛 business（镜像伪造 currentPage 也判 anomaly）")
        } catch AsmrAPIError.business {
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
        XCTAssertEqual(APIClientRoutingMockURLProtocol.requestLog(token: token).count, 2,
                       "两候选均 anomaly 用尽 budget")
    }

    // MARK: - 并发认证处理安全

    /// 并发公开/账户请求：公开无 Bearer、账户带 Bearer，AuthHandlers 锁内快照不串。
    func testAuthConcurrentBearerCorrect() async throws {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: officialHost, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))
        client.configureAuth(tokenProvider: { "tok" }, onUnauthorized: { })

        async let a = client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)
        async let b = client.get("/api/review", as: CountResp.self, capability: .accountRead)
        _ = try await (a, b)

        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        let pub = log.first { $0.path == "/api/works" }
        let acc = log.first { $0.path == "/api/review" }
        XCTAssertNotNil(pub, "公开请求已发起")
        XCTAssertNotNil(acc, "账户请求已发起")
        XCTAssertNil(pub?.authorization, "公开并发无 Bearer")
        XCTAssertEqual(acc?.authorization, "Bearer tok", "账户并发带 Bearer")
    }

    /// clearAuth 后账户请求在本地拒绝，不发送无 Bearer 的账户请求。
    func testClearAuthRejectsAccountRequestBeforeNetwork() async throws {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: officialHost, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))
        client.configureAuth(tokenProvider: { "tok" }, onUnauthorized: { })
        client.clearAuth()

        do {
            _ = try await client.get("/api/review", as: CountResp.self, capability: .accountRead)
            XCTFail("清除凭据后应拒绝账户请求")
        } catch AsmrAPIError.unauthorized {
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
        XCTAssertTrue(APIClientRoutingMockURLProtocol.requestLog(token: token).isEmpty)
    }

    /// 并发 401：同一会话仅失效一次，尚未发送的旧快照请求可被取消。
    func testConcurrent401Deterministic() async {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 401, body: Data()), forHost: officialHost, token: token)
        let client = makeClient(policy: policyWith(snapshot: snap, now: now))
        let counter = AuthCallCounter()
        client.configureAuth(tokenProvider: { "tok" }, onUnauthorized: { counter.increment() })

        // 两个请求均不能成功；仅接收明确的认证失效或旧快照取消。
        async let a = client.get("/api/review", as: CountResp.self, capability: .accountRead)
        async let b = client.get("/api/review", as: CountResp.self, capability: .accountRead)
        do {
            _ = try await a
            XCTFail("a 应抛 unauthorized")
        } catch AsmrAPIError.unauthorized {
        } catch is CancellationError {
            // 请求尚未发送，快照已经失效。
        } catch {
            XCTFail("a 错误类型不符：\(error)")
        }
        do {
            _ = try await b
            XCTFail("b 应抛 unauthorized")
        } catch AsmrAPIError.unauthorized {
        } catch is CancellationError {
            // 请求尚未发送，快照已经失效。
        } catch {
            XCTFail("b 错误类型不符：\(error)")
        }

        XCTAssertEqual(counter.value, 1, "同一配置的失效通知只能发生一次")
        let requestCount = APIClientRoutingMockURLProtocol.requestLog(token: token).count
        XCTAssertTrue((1...2).contains(requestCount), "已发出的请求完成401；未发出的请求不得补发")
    }

    // MARK: - 账户 authority 路由边界

    /// authentication 请求成功时不自动绑定账户 authority；会话层在认证验收后负责提交。
    func testAuthenticationPostDoesNotAutoBindAuthority() async throws {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .mirror200, usable: [.official, .mirror200])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"token":"abc"}"#)), forHost: mirror200Host, token: token)
        let policy = policyWith(snapshot: snap, now: now)
        let client = makeClient(policy: policy)

        _ = try await client.post("/api/auth/me", as: LoginResp.self, capability: .authentication)
        XCTAssertNil(policy.currentAuthority(), "APIClient 不再自动 bind；authority 由 AuthSession 提交")
    }

    /// postWithEndpoint 返回响应模型与实际成功端点，供会话层绑定 authority。
    func testPostWithEndpointReturnsActualEndpoint() async throws {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .mirror200, usable: [.official, .mirror200])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"token":"abc"}"#)), forHost: mirror200Host, token: token)
        let policy = policyWith(snapshot: snap, now: now)
        let client = makeClient(policy: policy)

        let bound = try await client.postWithEndpoint("/api/auth/me", as: LoginResp.self, capability: .authentication)
        XCTAssertEqual(bound.value.token, "abc")
        XCTAssertEqual(EndpointID.id(for: bound.endpoint), .mirror200, "回执携带实际成功端点")
    }

    /// authentication 失败不覆盖旧 authority。
    func testAuthenticationFailureDoesNotOverwriteAuthority() async {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200])
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 401, body: Data()), forHost: officialHost, token: token)
        let policy = policyWith(snapshot: snap, now: now)
        policy.bindAuthority(.mirror200)  // 预置旧 authority
        let client = makeClient(policy: policy)

        do {
            _ = try await client.post("/api/auth/me", as: LoginResp.self, capability: .authentication)
            XCTFail("登录 401 应抛 unauthorized")
        } catch AsmrAPIError.unauthorized {
            // 预期：authentication 401 是凭据错误，不调 notifyUnauthorized、不清 authority
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
        XCTAssertEqual(policy.currentAuthority(), .mirror200, "登录失败不覆盖旧 authority")
    }

    /// 公开选择漂移：公开读跟随新选择，账户读固定 authority。
    /// authority 由 AuthSession 提交（此处直接 bind 模拟提交后路由行为）。
    func testAuthorityDriftPublicSelectionIgnored() async throws {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .mirror200, usable: [.official, .mirror200])
        let policy = policyWith(snapshot: snap, now: now)
        policy.bindAuthority(.mirror200)  // 模拟 AuthSession 提交
        let client = makeClient(policy: policy)
        client.configureAuth(tokenProvider: { "route-test-token" }, onUnauthorized: {})

        policy.update(snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200]))
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: officialHost, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: mirror200Host, token: token)

        _ = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)
        _ = try await client.get("/api/review", as: CountResp.self, capability: .accountRead)
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        let pubReq = log.first { $0.path == "/api/works" }
        let accReq = log.first { $0.path == "/api/review" }
        XCTAssertEqual(pubReq?.host, officialHost, "公开读跟随公开选择 official")
        XCTAssertEqual(accReq?.host, mirror200Host, "accountRead 固定 authority mirror200 不漂移")
    }

    /// clearAuth 同时清除 authority 和凭据，后续账户请求不得切到公开端点。
    func testClearAuthClearsAuthority() async throws {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .mirror200, usable: [.official, .mirror200])
        let policy = policyWith(snapshot: snap, now: now)
        policy.bindAuthority(.mirror200)  // 模拟 AuthSession 提交
        let client = makeClient(policy: policy)
        client.configureAuth(tokenProvider: { "route-test-token" }, onUnauthorized: {})
        XCTAssertEqual(policy.currentAuthority(), .mirror200)

        client.clearAuth()
        XCTAssertNil(policy.currentAuthority(), "clearAuth 清除 authority")

        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: mirror200Host, token: token)
        do {
            _ = try await client.get("/api/review", as: CountResp.self, capability: .accountRead)
            XCTFail("无凭据的账户请求不得发送")
        } catch AsmrAPIError.unauthorized {
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertTrue(log.isEmpty)
    }

    /// 账户 401 清除 authority 且不 fallback。
    func testAccount401ClearsAuthorityNoFallback() async {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .mirror200, usable: [.official, .mirror200])
        let policy = policyWith(snapshot: snap, now: now)
        policy.bindAuthority(.mirror200)  // 模拟 AuthSession 提交
        let client = makeClient(policy: policy)
        client.configureAuth(tokenProvider: { "tok" }, onUnauthorized: { })

        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 401, body: Data()), forHost: mirror200Host, token: token)
        do {
            _ = try await client.get("/api/review", as: CountResp.self, capability: .accountRead)
            XCTFail("应抛 unauthorized")
        } catch AsmrAPIError.unauthorized {
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
        XCTAssertNil(policy.currentAuthority(), "账户 401 清除 authority")
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.filter { $0.host == officialHost }.count, 0, "401 不 fallback 到镜像")
    }

    /// 公开 401 不清除 authority、不 logout。
    func testPublic401DoesNotClearAuthority() async {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .mirror200, usable: [.official, .mirror200])
        let policy = policyWith(snapshot: snap, now: now)
        policy.bindAuthority(.mirror200)  // 模拟 AuthSession 提交
        let client = makeClient(policy: policy)
        let counter = AuthCallCounter()
        client.configureAuth(tokenProvider: { "tok" }, onUnauthorized: { counter.increment() })

        // 公开选择切到 official，官方返回 401
        policy.update(snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200]))
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 401, body: Data()), forHost: officialHost, token: token)
        do {
            _ = try await client.get("/api/works", as: CountResp.self, capability: .publicMetadataRead)
            XCTFail("应抛 unauthorized")
        } catch AsmrAPIError.unauthorized {
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
        XCTAssertEqual(policy.currentAuthority(), .mirror200, "公开 401 不清除 authority")
        XCTAssertEqual(counter.value, 0, "公开 401 不触发 onUnauthorized")
    }

    /// 403 不 fallback，立即停止。
    func test403NoFallback() async {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .mirror200, usable: [.official, .mirror200])
        let policy = policyWith(snapshot: snap, now: now)
        policy.bindAuthority(.mirror200)  // 模拟 AuthSession 提交
        let client = makeClient(policy: policy)
        client.configureAuth(tokenProvider: { "route-test-token" }, onUnauthorized: {})

        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 403, body: Data()), forHost: mirror200Host, token: token)
        do {
            _ = try await client.get("/api/review", as: CountResp.self, capability: .accountRead)
            XCTFail("应抛 httpStatus 403")
        } catch AsmrAPIError.httpStatus(let code, _) {
            XCTAssertEqual(code, 403)
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        XCTAssertEqual(log.filter { $0.host == mirror200Host && $0.path == "/api/review" }.count, 1, "accountRead 单候选命中 authority")
        XCTAssertEqual(log.filter { $0.host == officialHost }.count, 0, "403 不 fallback")
    }

    /// mutation 固定 authority 单候选不重放（即使有多 usable 也不跨镜像重试）。
    func testMutationSingleCandidateNoReplayWithAuthority() async {
        let now = Date()
        let snap = snapshot(now: now, autoSelected: .mirror200, usable: [.official, .mirror200])
        let policy = policyWith(snapshot: snap, now: now)
        policy.bindAuthority(.mirror200)  // 模拟 AuthSession 提交
        let client = makeClient(policy: policy)
        client.configureAuth(tokenProvider: { "route-test-token" }, onUnauthorized: {})

        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 503, body: Data()), forHost: mirror200Host, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: officialHost, token: token)
        do {
            _ = try await client.put("/api/review", body: PostBody(keyword: "x", page: 1),
                                     as: EmptyResponse.self, capability: .accountMutation)
            XCTFail("应抛 httpStatus 503")
        } catch AsmrAPIError.httpStatus(let code, _) {
            XCTAssertEqual(code, 503)
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        let mutationReqs = log.filter { $0.path == "/api/review" && $0.host == mirror200Host }
        XCTAssertEqual(mutationReqs.count, 1, "mutation 固定 authority 单候选不重放")
        XCTAssertEqual(log.filter { $0.host == officialHost }.count, 0, "mutation 不跨镜像重试")
    }

    /// authority 覆盖手动 pinned：账户请求走 authority 而非公开手动固定端点。
    func testAuthorityOverridesManualPinnedForAccount() async throws {
        let now = Date()
        let policy = policyWith(snapshot: snapshot(now: now, autoSelected: .official, usable: [.official, .mirror200]), now: now)
        policy.bindAuthority(.official)  // 模拟 AuthSession 在 official 提交
        let client = makeClient(policy: policy)
        client.configureAuth(tokenProvider: { "route-test-token" }, onUnauthorized: {})

        policy.update(snapshot(now: now, selectionMode: .manual(.mirror200), autoSelected: nil, usable: [.official, .mirror200]))
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: officialHost, token: token)
        APIClientRoutingMockURLProtocol.setResponse(.init(statusCode: 200, body: json(#"{"count":1}"#)), forHost: mirror200Host, token: token)
        _ = try await client.get("/api/review", as: CountResp.self, capability: .accountRead)
        let log = APIClientRoutingMockURLProtocol.requestLog(token: token)
        let accReq = log.first { $0.path == "/api/review" }
        XCTAssertEqual(accReq?.host, officialHost, "accountRead 走 authority(official) 而非手动 pinned mirror200")
    }
}
