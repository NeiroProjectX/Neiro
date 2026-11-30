import XCTest
@testable import Neiro

/// 生产健康探针测试：注入单调时钟，验证原始延迟、超时边界、请求结构与真实 WorksResponse 解码。
/// 覆盖连通与业务分层失败、并发探测，以及 URLSession 的真实任务取消。
/// 每个 session 用独立 token 记录请求；tearDown 在清理前核对所有请求恰好终止一次。

final class EndpointHealthProberTests: XCTestCase {

    // MARK: - 测试 fixture

    private let officialEndpoint = EndpointID.official.endpoint
    private let fixedTimeout: TimeInterval = 5
    private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)

    // 最小合法响应包含 Work 的 id、title 及分页，确保使用生产解码契约。
    private let validWorksJSON = """
    {"works":[{"id":1,"title":"测试作品"}],"pagination":{"currentPage":1,"pageSize":1,"totalCount":1}}
    """
    private let emptyWorksJSON = """
    {"works":[],"pagination":{"currentPage":1,"pageSize":1,"totalCount":0}}
    """
    private let worksMissingPaginationJSON = #"{"works":[{"id":1,"title":"x"}]}"#
    private let worksEmptyObjectJSON = """
    {"works":[{}],"pagination":{"currentPage":1,"pageSize":1,"totalCount":1}}
    """
    private let worksBadIdJSON = """
    {"works":[{"id":"notint","title":"x"}],"pagination":{"currentPage":1,"pageSize":1,"totalCount":1}}
    """
    private let worksMissingIdJSON = """
    {"works":[{"title":"x"}],"pagination":{"currentPage":1,"pageSize":1,"totalCount":1}}
    """
    private let worksBadTitleJSON = """
    {"works":[{"id":1,"title":123}],"pagination":{"currentPage":1,"pageSize":1,"totalCount":1}}
    """
    private let worksMissingTitleJSON = """
    {"works":[{"id":1}],"pagination":{"currentPage":1,"pageSize":1,"totalCount":1}}
    """
    private let badJSON = #"{not valid json"#
    private let nonWorksStructureJSON = #"{"other":123}"#

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.clear()
    }

    override func tearDown() async throws {
        // 先断言每 bucket started == completed + stopped 且 active==0，再 clear（不能 clear 后再 isClean 永真）。
        XCTAssertTrue(MockURLProtocol.allTerminated(),
            "tearDown: 每个请求应恰好终止一次（completed 或 stopped 之一）")
        XCTAssertEqual(MockURLProtocol.activeRequestCount(), 0,
            "tearDown: 无活跃请求（started - completed - stopped == 0）")
        MockURLProtocol.clear()
        XCTAssertTrue(MockURLProtocol.isClean(), "tearDown 后应无遗留状态")
        try await super.tearDown()
    }

    /// 每个 session 使用独立 token，隔离请求记录。
    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        config.httpAdditionalHeaders = [MockURLProtocol.tokenHeader: UUID().uuidString]
        return URLSession(configuration: config)
    }

    /// 返回 session 及其 token，供测试只断言自身请求。
    private func makeSessionWithToken() -> (URLSession, String) {
        let token = UUID().uuidString
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        config.httpAdditionalHeaders = [MockURLProtocol.tokenHeader: token]
        return (URLSession(configuration: config), token)
    }

    /// 注入拦截 session，避免发起真实网络请求。
    private func makeProber() -> EndpointHealthProber {
        EndpointHealthProber(session: makeSession())
    }

    /// 返回探针及隔离 token，供查询该测试的请求与计数。
    private func makeProberWithToken() -> (EndpointHealthProber, String) {
        let (session, token) = makeSessionWithToken()
        return (EndpointHealthProber(session: session), token)
    }

    // MARK: - 单调可注入时钟

    func testMonotonicClockNormalLatency() async throws {
        let seq = ClockSequence([0.0, 0.05])
        let prober = EndpointHealthProber(session: makeSession(), clock: { seq.next() })
        MockURLProtocol.setResponder { _ in .empty(200) }
        let outcome = try await prober.probeConnectivity(officialEndpoint, timeout: fixedTimeout)
        XCTAssertEqual(outcome.httpStatus, 200)
        XCTAssertEqual(outcome.latency, 0.05, accuracy: 0.001)
    }

    func testMonotonicClockNegativeLatencyThrowsInvalidLatency() async {
        // end < start → elapsed 负数（时钟回拨模拟），抛 invalidLatency，不伪装成 0
        let seq = ClockSequence([0.1, 0.05])
        let prober = EndpointHealthProber(session: makeSession(), clock: { seq.next() })
        MockURLProtocol.setResponder { _ in .empty(200) }
        do {
            _ = try await prober.probeConnectivity(officialEndpoint, timeout: fixedTimeout)
            XCTFail("负 elapsed 应抛 invalidLatency")
        } catch let EndpointHealthProberError.invalidLatency(v) {
            XCTAssertEqual(v, -0.05, accuracy: 0.001)
        } catch {
            XCTFail("应为 invalidLatency，实际：\(error)")
        }
    }

    func testMonotonicClockNonFiniteLatencyThrowsInvalidLatency() async {
        let seq = ClockSequence([0.0, .nan])
        let prober = EndpointHealthProber(session: makeSession(), clock: { seq.next() })
        MockURLProtocol.setResponder { _ in .empty(200) }
        do {
            _ = try await prober.probeConnectivity(officialEndpoint, timeout: fixedTimeout)
            XCTFail("非有限 elapsed 应抛 invalidLatency")
        } catch let EndpointHealthProberError.invalidLatency(v) {
            XCTAssertTrue(v.isNaN)
        } catch {
            XCTFail("应为 invalidLatency，实际：\(error)")
        }
    }

    func testMonotonicClockInfinityLatencyThrowsInvalidLatency() async {
        let seq = ClockSequence([0.0, .infinity])
        let prober = EndpointHealthProber(session: makeSession(), clock: { seq.next() })
        MockURLProtocol.setResponder { _ in .empty(200) }
        do {
            _ = try await prober.probeConnectivity(officialEndpoint, timeout: fixedTimeout)
            XCTFail("Infinity elapsed 应抛 invalidLatency")
        } catch let EndpointHealthProberError.invalidLatency(v) {
            XCTAssertTrue(v.isInfinite)
        } catch {
            XCTFail("应为 invalidLatency，实际：\(error)")
        }
    }

    // MARK: - latency 不 clamp：超过 timeout 返回真实值

    func testLatencyNotClampedToTimeoutWhenExceeding() async throws {
        // elapsed=10 > timeout=5，不钳成 5，返回真实单调 elapsed=10
        let seq = ClockSequence([0.0, 10.0])
        let prober = EndpointHealthProber(session: makeSession(), clock: { seq.next() })
        MockURLProtocol.setResponder { _ in .empty(200) }
        let outcome = try await prober.probeConnectivity(officialEndpoint, timeout: 5)
        XCTAssertEqual(outcome.latency, 10.0, accuracy: 0.001, "不应钳成 timeout，返回真实单调 elapsed")
        XCTAssertGreaterThan(outcome.latency, 5)
    }

    func testBusinessLatencyNotClampedToTimeoutWhenExceeding() async throws {
        let valid = validWorksJSON
        let seq = ClockSequence([0.0, 8.0])
        let prober = EndpointHealthProber(session: makeSession(), clock: { seq.next() })
        MockURLProtocol.setResponder { _ in .json(200, valid) }
        let outcome = try await prober.probeBusiness(officialEndpoint, timeout: 4)
        XCTAssertEqual(outcome.latency, 8.0, accuracy: 0.001)
        XCTAssertGreaterThan(outcome.latency, 4)
    }

    // MARK: - 默认 session 与 Router timeout 一致 + probe timeout 校验

    func testDefaultInitProducesUsableProberWithMaxTimeoutSession() {
        // 默认 session request/resource timeout = maxTimeoutSeconds，不截断合法 Router timeout
        let prober = EndpointHealthProber()
        XCTAssertEqual(prober.session.configuration.timeoutIntervalForRequest,
                       EndpointRouterConfig.maxTimeoutSeconds)
        XCTAssertEqual(prober.session.configuration.timeoutIntervalForResource,
                       EndpointRouterConfig.maxTimeoutSeconds)
        XCTAssertEqual(prober.session.configuration.httpMaximumConnectionsPerHost, 8)
    }

    func testDefaultSessionDoesNotTruncateMaxRouterTimeout() async throws {
        // 合法 Router timeout 上界（== maxTimeoutSeconds）不会被 session 提前截断
        MockURLProtocol.setResponder { _ in .empty(200) }
        let maxT = EndpointRouterConfig.maxTimeoutSeconds
        _ = try await makeProber().probeConnectivity(officialEndpoint, timeout: maxT)
        let req = try XCTUnwrap(MockURLProtocol.requests().first)
        XCTAssertEqual(req.timeoutInterval, maxT)
    }

    func testProbeRejectsZeroTimeout() async {
        do {
            _ = try await makeProber().probeConnectivity(officialEndpoint, timeout: 0)
            XCTFail("零 timeout 应抛 invalidTimeout")
        } catch let EndpointHealthProberError.invalidTimeout(v) {
            XCTAssertEqual(v, 0)
        } catch {
            XCTFail("应为 invalidTimeout，实际：\(error)")
        }
    }

    func testProbeRejectsNegativeTimeout() async {
        do {
            _ = try await makeProber().probeConnectivity(officialEndpoint, timeout: -1)
            XCTFail("负 timeout 应抛 invalidTimeout")
        } catch let EndpointHealthProberError.invalidTimeout(v) {
            XCTAssertEqual(v, -1)
        } catch {
            XCTFail("应为 invalidTimeout，实际：\(error)")
        }
    }

    func testProbeRejectsNonFiniteTimeout() async {
        do {
            _ = try await makeProber().probeConnectivity(officialEndpoint, timeout: .nan)
            XCTFail("NaN timeout 应抛 invalidTimeout")
        } catch let EndpointHealthProberError.invalidTimeout(v) {
            XCTAssertTrue(v.isNaN)
        } catch {
            XCTFail("应为 invalidTimeout，实际：\(error)")
        }
    }

    func testProbeRejectsTimeoutExceedingMax() async {
        let over = EndpointRouterConfig.maxTimeoutSeconds + 1
        do {
            _ = try await makeProber().probeConnectivity(officialEndpoint, timeout: over)
            XCTFail("超过 maxTimeoutSeconds 应抛 invalidTimeout")
        } catch let EndpointHealthProberError.invalidTimeout(v) {
            XCTAssertEqual(v, over)
        } catch {
            XCTFail("应为 invalidTimeout，实际：\(error)")
        }
    }

    func testBusinessProbeRejectsInvalidTimeout() async {
        do {
            _ = try await makeProber().probeBusiness(officialEndpoint, timeout: 0)
            XCTFail("零 timeout 应抛 invalidTimeout")
        } catch let EndpointHealthProberError.invalidTimeout(v) {
            XCTAssertEqual(v, 0)
        } catch {
            XCTFail("应为 invalidTimeout，实际：\(error)")
        }
    }

    // MARK: - 连通探针：状态码

    func testHealth200ReturnsStatus() async throws {
        MockURLProtocol.setResponder { _ in .empty(200) }
        let outcome = try await makeProber().probeConnectivity(officialEndpoint, timeout: fixedTimeout)
        XCTAssertEqual(outcome.httpStatus, 200)
        XCTAssertGreaterThanOrEqual(outcome.latency, 0)
    }

    func testHealth404ReturnsStatus404() async throws {
        MockURLProtocol.setResponder { _ in .empty(404) }
        let outcome = try await makeProber().probeConnectivity(officialEndpoint, timeout: fixedTimeout)
        XCTAssertEqual(outcome.httpStatus, 404)
    }

    func testHealth500ReturnsStatus500() async throws {
        MockURLProtocol.setResponder { _ in .empty(500) }
        let outcome = try await makeProber().probeConnectivity(officialEndpoint, timeout: fixedTimeout)
        XCTAssertEqual(outcome.httpStatus, 500)
    }

    // MARK: - 连通探针：浏览器头与 request URL（URLComponents 精确断言）

    func testHealthSetsBrowserHeaders() async throws {
        MockURLProtocol.setResponder { _ in .empty(200) }
        _ = try await makeProber().probeConnectivity(officialEndpoint, timeout: fixedTimeout)
        let req = try XCTUnwrap(MockURLProtocol.requests().first)
        XCTAssertEqual(req.value(forHTTPHeaderField: "User-Agent"), APIClient.browserUserAgent)
        XCTAssertEqual(req.value(forHTTPHeaderField: "Referer"), "https://www.asmr.one/")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Origin"), "https://www.asmr.one")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Accept"), "application/json")
    }

    func testHealthRequestURLComponentsPrecise() async throws {
        MockURLProtocol.setResponder { _ in .empty(200) }
        _ = try await makeProber().probeConnectivity(officialEndpoint, timeout: fixedTimeout)
        let req = try XCTUnwrap(MockURLProtocol.requests().first)
        XCTAssertEqual(req.httpMethod, "GET")
        let url = try XCTUnwrap(req.url)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "api.asmr.one")
        XCTAssertEqual(components.path, "/api/health")
        XCTAssertNil(components.queryItems, "health 探针不应有 queryItems")
    }

    func testHealthRequestURLUsesEndpointBaseURLNotGlobal() async throws {
        // request-scoped：URL 基于传入 endpoint（镜像 200），不读写 APIClient.baseURL
        let mirror = EndpointID.mirror200.endpoint
        MockURLProtocol.setResponder { _ in .empty(200) }
        _ = try await makeProber().probeConnectivity(mirror, timeout: fixedTimeout)
        let req = try XCTUnwrap(MockURLProtocol.requests().first)
        let url = try XCTUnwrap(req.url)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "api.asmr-200.com")
        XCTAssertEqual(components.path, "/api/health")
    }

    func testHealthTimeoutPassedToURLRequest() async throws {
        MockURLProtocol.setResponder { _ in .empty(200) }
        let customTimeout: TimeInterval = 3.5
        _ = try await makeProber().probeConnectivity(officialEndpoint, timeout: customTimeout)
        let req = try XCTUnwrap(MockURLProtocol.requests().first)
        XCTAssertEqual(req.timeoutInterval, customTimeout, "timeout 应传入 URLRequest.timeoutInterval")
    }

    // MARK: - 连通探针：传输错误与同步取消

    func testHealthTransportErrorThrows() async throws {
        MockURLProtocol.setResponder { _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await makeProber().probeConnectivity(officialEndpoint, timeout: fixedTimeout)
            XCTFail("传输错误应抛出")
        } catch let urlError as URLError {
            XCTAssertEqual(urlError.code, .notConnectedToInternet)
        }
    }

    func testHealthTimedOutThrows() async throws {
        MockURLProtocol.setResponder { _ in throw URLError(.timedOut) }
        do {
            _ = try await makeProber().probeConnectivity(officialEndpoint, timeout: fixedTimeout)
            XCTFail("超时应抛出")
        } catch let urlError as URLError {
            XCTAssertEqual(urlError.code, .timedOut)
        }
    }

    func testHealthCancelledPropagates() async throws {
        // 探针不吞取消：URLError.cancelled 直接传播
        MockURLProtocol.setResponder { _ in throw URLError(.cancelled) }
        do {
            _ = try await makeProber().probeConnectivity(officialEndpoint, timeout: fixedTimeout)
            XCTFail("取消应抛出")
        } catch let urlError as URLError {
            XCTAssertEqual(urlError.code, .cancelled)
        } catch is CancellationError {
        }
    }

    // MARK: - 真实任务取消
    // stopLoading 不制造失败回调；由 URLSession 取消任务，断言及时退出且已启动请求全部终止。

    func testHealthTaskCancellationIsCooperative() async {
        MockURLProtocol.setHangMode()
        let (prober, token) = makeProberWithToken()
        let endpoint = officialEndpoint
        let task = Task {
            try await prober.probeConnectivity(endpoint, timeout: 30)
        }
        MockURLProtocol.waitForStart(token: token, atLeast: 1, timeout: 2)
        XCTAssertGreaterThanOrEqual(MockURLProtocol.startedCount(token: token), 1, "请求应已进入 URLProtocol")
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Task.cancel 应使探针抛取消错误")
        } catch let urlError as URLError {
            XCTAssertEqual(urlError.code, .cancelled, "应抛 URLError.cancelled（URLSession 内置取消）")
        } catch is CancellationError {
        } catch {
            XCTFail("应为取消错误，实际：\(error)")
        }
        // hang 请求：completed==0（未走 responder），stopped>=1（stopLoading 首次终止）
        XCTAssertTrue(MockURLProtocol.waitForStop(token: token, atLeast: 1, timeout: 2),
                      "取消结果返回后仍须等待 URLProtocol 实际终止")
        XCTAssertEqual(MockURLProtocol.completedCount(token: token), 0, "hang 请求不应记录 completed")
        XCTAssertGreaterThanOrEqual(MockURLProtocol.stoppedCount(token: token), 1, "stopLoading 首次终止应记录 stopped")
    }

    func testWorksTaskCancellationIsCooperative() async {
        MockURLProtocol.setHangMode()
        let (prober, token) = makeProberWithToken()
        let endpoint = officialEndpoint
        let task = Task {
            try await prober.probeBusiness(endpoint, timeout: 30)
        }
        MockURLProtocol.waitForStart(token: token, atLeast: 1, timeout: 2)
        XCTAssertGreaterThanOrEqual(MockURLProtocol.startedCount(token: token), 1, "请求应已进入 URLProtocol")
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Task.cancel 应使探针抛取消错误")
        } catch let urlError as URLError {
            XCTAssertEqual(urlError.code, .cancelled)
        } catch is CancellationError {
        } catch {
            XCTFail("应为取消错误，实际：\(error)")
        }
        XCTAssertTrue(MockURLProtocol.waitForStop(token: token, atLeast: 1, timeout: 2),
                      "取消结果返回后仍须等待 URLProtocol 实际终止")
        XCTAssertEqual(MockURLProtocol.completedCount(token: token), 0, "hang 请求不应记录 completed")
        XCTAssertGreaterThanOrEqual(MockURLProtocol.stoppedCount(token: token), 1, "stopLoading 首次终止应记录 stopped")
    }

    // MARK: - responder 正常完成计数验证

    func testResponderCompletionRecordsCompletedNotStopped() async throws {
        // 单请求 responder 正常完成：completed==1，stopped==0（URL loading 不保证再调 stopLoading；
        // 即便调用，tryStop 见 _completed 已置返回 false，不重复计入 stopped）。
        MockURLProtocol.setResponder { _ in .empty(200) }
        let (prober, token) = makeProberWithToken()
        _ = try await prober.probeConnectivity(officialEndpoint, timeout: fixedTimeout)
        XCTAssertEqual(MockURLProtocol.startedCount(token: token), 1, "应启动 1 个请求")
        XCTAssertEqual(MockURLProtocol.completedCount(token: token), 1, "responder 正常完成应记录 completed==1")
        XCTAssertEqual(MockURLProtocol.stoppedCount(token: token), 0,
            "正常完成不应记录 stopped（互斥：即使系统调 stopLoading 也不重复计入）")
        XCTAssertTrue(MockURLProtocol.allTerminated(), "started == completed + stopped")
    }

    // MARK: - 真实 WorksResponse 解码

    func testWorks200ValidResponseReturnsBusinessValidTrue() async throws {
        let valid = self.validWorksJSON
        MockURLProtocol.setResponder { _ in .json(200, valid) }
        let outcome = try await makeProber().probeBusiness(officialEndpoint, timeout: fixedTimeout)
        XCTAssertEqual(outcome.httpStatus, 200)
        XCTAssertTrue(outcome.businessValid, "合法完整响应（works 非空 + pagination）应 businessValid=true")
    }

    func testWorks200EmptyArrayReturnsBusinessValidFalse() async throws {
        let empty = self.emptyWorksJSON
        MockURLProtocol.setResponder { _ in .json(200, empty) }
        let outcome = try await makeProber().probeBusiness(officialEndpoint, timeout: fixedTimeout)
        XCTAssertEqual(outcome.httpStatus, 200)
        XCTAssertFalse(outcome.businessValid, "空 works 数组应 businessValid=false")
    }

    func testWorks200BadJSONReturnsBusinessValidFalse() async throws {
        let bad = self.badJSON
        MockURLProtocol.setResponder { _ in .json(200, bad) }
        let outcome = try await makeProber().probeBusiness(officialEndpoint, timeout: fixedTimeout)
        XCTAssertEqual(outcome.httpStatus, 200)
        XCTAssertFalse(outcome.businessValid, "坏 JSON 应 businessValid=false")
    }

    func testWorks200NonWorksStructureReturnsBusinessValidFalse() async throws {
        let nonWorks = self.nonWorksStructureJSON
        MockURLProtocol.setResponder { _ in .json(200, nonWorks) }
        let outcome = try await makeProber().probeBusiness(officialEndpoint, timeout: fixedTimeout)
        XCTAssertEqual(outcome.httpStatus, 200)
        XCTAssertFalse(outcome.businessValid, "非 works 结构应 businessValid=false")
    }

    func testWorks200EmptyObjectReturnsBusinessValidFalse() async throws {
        // works=[{}]：Work 缺 id/title 强制解码失败 → false
        let emptyObj = self.worksEmptyObjectJSON
        MockURLProtocol.setResponder { _ in .json(200, emptyObj) }
        let outcome = try await makeProber().probeBusiness(officialEndpoint, timeout: fixedTimeout)
        XCTAssertEqual(outcome.httpStatus, 200)
        XCTAssertFalse(outcome.businessValid, "works=[{}] 缺 id/title 应 businessValid=false")
    }

    func testWorks200BadIdTypeReturnsBusinessValidFalse() async throws {
        // id 为 String 非 Int → typeMismatch → 解码失败 → false
        let badId = self.worksBadIdJSON
        MockURLProtocol.setResponder { _ in .json(200, badId) }
        let outcome = try await makeProber().probeBusiness(officialEndpoint, timeout: fixedTimeout)
        XCTAssertEqual(outcome.httpStatus, 200)
        XCTAssertFalse(outcome.businessValid, "id 类型错误应 businessValid=false")
    }

    func testWorks200MissingIdReturnsBusinessValidFalse() async throws {
        let missingId = self.worksMissingIdJSON
        MockURLProtocol.setResponder { _ in .json(200, missingId) }
        let outcome = try await makeProber().probeBusiness(officialEndpoint, timeout: fixedTimeout)
        XCTAssertEqual(outcome.httpStatus, 200)
        XCTAssertFalse(outcome.businessValid, "缺 id 应 businessValid=false")
    }

    func testWorks200BadTitleTypeReturnsBusinessValidFalse() async throws {
        // title 为 Int 非 String → typeMismatch → false
        let badTitle = self.worksBadTitleJSON
        MockURLProtocol.setResponder { _ in .json(200, badTitle) }
        let outcome = try await makeProber().probeBusiness(officialEndpoint, timeout: fixedTimeout)
        XCTAssertEqual(outcome.httpStatus, 200)
        XCTAssertFalse(outcome.businessValid, "title 类型错误应 businessValid=false")
    }

    func testWorks200MissingTitleReturnsBusinessValidFalse() async throws {
        let missingTitle = self.worksMissingTitleJSON
        MockURLProtocol.setResponder { _ in .json(200, missingTitle) }
        let outcome = try await makeProber().probeBusiness(officialEndpoint, timeout: fixedTimeout)
        XCTAssertEqual(outcome.httpStatus, 200)
        XCTAssertFalse(outcome.businessValid, "缺 title 应 businessValid=false")
    }

    func testWorks200MissingPaginationReturnsBusinessValidFalse() async throws {
        // 缺 pagination → WorksResponse 解码失败 → false（真实契约要求 pagination）
        let missingPagination = self.worksMissingPaginationJSON
        MockURLProtocol.setResponder { _ in .json(200, missingPagination) }
        let outcome = try await makeProber().probeBusiness(officialEndpoint, timeout: fixedTimeout)
        XCTAssertEqual(outcome.httpStatus, 200)
        XCTAssertFalse(outcome.businessValid, "缺 pagination 应 businessValid=false")
    }

    // MARK: - 业务探针：状态码

    func testWorks404ReturnsStatusAndBusinessValidFalse() async throws {
        MockURLProtocol.setResponder { _ in .empty(404) }
        let outcome = try await makeProber().probeBusiness(officialEndpoint, timeout: fixedTimeout)
        XCTAssertEqual(outcome.httpStatus, 404)
        XCTAssertFalse(outcome.businessValid, "非 2xx 应 businessValid=false")
    }

    func testWorks500ReturnsStatusAndBusinessValidFalse() async throws {
        MockURLProtocol.setResponder { _ in .empty(500) }
        let outcome = try await makeProber().probeBusiness(officialEndpoint, timeout: fixedTimeout)
        XCTAssertEqual(outcome.httpStatus, 500)
        XCTAssertFalse(outcome.businessValid)
    }

    // MARK: - 业务探针：浏览器头与 request URL（URLComponents 精确断言）

    func testWorksSetsBrowserHeadersAndAccept() async throws {
        let valid = validWorksJSON
        MockURLProtocol.setResponder { _ in .json(200, valid) }
        _ = try await makeProber().probeBusiness(officialEndpoint, timeout: fixedTimeout)
        let req = try XCTUnwrap(MockURLProtocol.requests().first)
        XCTAssertEqual(req.value(forHTTPHeaderField: "User-Agent"), APIClient.browserUserAgent)
        XCTAssertEqual(req.value(forHTTPHeaderField: "Referer"), "https://www.asmr.one/")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Origin"), "https://www.asmr.one")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Accept"), "application/json")
    }

    func testWorksRequestURLComponentsPrecise() async throws {
        let valid = validWorksJSON
        MockURLProtocol.setResponder { _ in .json(200, valid) }
        _ = try await makeProber().probeBusiness(officialEndpoint, timeout: fixedTimeout)
        let req = try XCTUnwrap(MockURLProtocol.requests().first)
        XCTAssertEqual(req.httpMethod, "GET")
        let url = try XCTUnwrap(req.url)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "api.asmr.one")
        XCTAssertEqual(components.path, "/api/works")
        let queryItems = try XCTUnwrap(components.queryItems, "works 探针应有 queryItems")
        XCTAssertEqual(queryItems, [
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "pageSize", value: "1"),
            URLQueryItem(name: "order", value: "release"),
            URLQueryItem(name: "sort", value: "desc"),
            URLQueryItem(name: "subtitle", value: "0"),
            URLQueryItem(name: "seed", value: "21"),
        ], "queryItems 须精确匹配名称、值、顺序，无多余项")
    }

    func testWorksRequestURLUsesEndpointBaseURLNotGlobal() async throws {
        let valid = validWorksJSON
        let mirror = EndpointID.mirror100.endpoint
        MockURLProtocol.setResponder { _ in .json(200, valid) }
        _ = try await makeProber().probeBusiness(mirror, timeout: fixedTimeout)
        let req = try XCTUnwrap(MockURLProtocol.requests().first)
        let url = try XCTUnwrap(req.url)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "api.asmr-100.com")
        XCTAssertEqual(components.path, "/api/works")
    }

    // MARK: - 业务探针：timeout 与同步取消

    func testWorksTimeoutPassedToURLRequest() async throws {
        let valid = validWorksJSON
        MockURLProtocol.setResponder { _ in .json(200, valid) }
        let customTimeout: TimeInterval = 7
        _ = try await makeProber().probeBusiness(officialEndpoint, timeout: customTimeout)
        let req = try XCTUnwrap(MockURLProtocol.requests().first)
        XCTAssertEqual(req.timeoutInterval, customTimeout)
    }

    func testWorksCancelledPropagates() async throws {
        MockURLProtocol.setResponder { _ in throw URLError(.cancelled) }
        do {
            _ = try await makeProber().probeBusiness(officialEndpoint, timeout: fixedTimeout)
            XCTFail("取消应抛出")
        } catch let urlError as URLError {
            XCTAssertEqual(urlError.code, .cancelled)
        } catch is CancellationError {
        }
    }

    func testWorksTransportErrorThrows() async throws {
        MockURLProtocol.setResponder { _ in throw URLError(.networkConnectionLost) }
        do {
            _ = try await makeProber().probeBusiness(officialEndpoint, timeout: fixedTimeout)
            XCTFail("传输错误应抛出")
        } catch let urlError as URLError {
            XCTAssertEqual(urlError.code, .networkConnectionLost)
        }
    }

    // MARK: - 端到端 Router stage-aware 回归

    func testRouterHealthySnapshotStageAware() async throws {
        // health 200 + works 合法非空 → healthy（connectivityOK=true, businessOK=true, failure=.none）
        let valid = validWorksJSON
        let clockDate = fixedDate
        MockURLProtocol.setResponder { req in
            if (req.url?.path ?? "").contains("health") {
                return .empty(200)
            }
            return .json(200, valid)
        }
        let prober = makeProber()
        let router = EndpointRouter(
            config: try EndpointRouterConfig(
                connectivityTimeout: fixedTimeout,
                businessTimeout: fixedTimeout,
                validityDuration: 600,
                nearThreshold: 0.3
            ),
            connectivityProbe: prober.connectivityProbe,
            businessProbe: prober.businessProbe,
            clock: { clockDate }
        )
        let snapshot = try await router.probeEndpoint(officialEndpoint)
        let snap = try XCTUnwrap(snapshot)
        XCTAssertTrue(snap.connectivityOK, "health 通过应 connectivityOK=true（第一层 stage 通过）")
        XCTAssertTrue(snap.businessOK, "works 合法应 businessOK=true（第二层 stage 通过）")
        XCTAssertEqual(snap.failure, .none)
        XCTAssertEqual(snap.measuredAt, clockDate)
    }

    func testRouterConnectionFailureWhenHealth500StageAware() async throws {
        // health 500 → 第一层失败，connectionProbeFailure（connectivityOK=false, businessOK=false）
        let valid = validWorksJSON
        let clockDate = fixedDate
        MockURLProtocol.setResponder { req in
            if (req.url?.path ?? "").contains("health") {
                return .empty(500)
            }
            return .json(200, valid)
        }
        let prober = makeProber()
        let router = EndpointRouter(
            config: try EndpointRouterConfig(
                connectivityTimeout: fixedTimeout,
                businessTimeout: fixedTimeout,
                validityDuration: 600,
                nearThreshold: 0.3
            ),
            connectivityProbe: prober.connectivityProbe,
            businessProbe: prober.businessProbe,
            clock: { clockDate }
        )
        let snapshot = try await router.probeEndpoint(officialEndpoint)
        let snap = try XCTUnwrap(snapshot)
        XCTAssertFalse(snap.connectivityOK, "health 500 应第一层失败 connectivityOK=false")
        XCTAssertFalse(snap.businessOK, "第一层失败应 businessOK=false（未进入第二层）")
        XCTAssertEqual(snap.failure, .serverError)
    }

    func testRouterBusinessFailureWhenWorksEmptyStageAware() async throws {
        // health 200 + works 空数组 → 第二层业务失败，businessProbeFailure（connectivityOK=true）
        let empty = emptyWorksJSON
        let clockDate = fixedDate
        MockURLProtocol.setResponder { req in
            if (req.url?.path ?? "").contains("health") {
                return .empty(200)
            }
            return .json(200, empty)
        }
        let prober = makeProber()
        let router = EndpointRouter(
            config: try EndpointRouterConfig(
                connectivityTimeout: fixedTimeout,
                businessTimeout: fixedTimeout,
                validityDuration: 600,
                nearThreshold: 0.3
            ),
            connectivityProbe: prober.connectivityProbe,
            businessProbe: prober.businessProbe,
            clock: { clockDate }
        )
        let snapshot = try await router.probeEndpoint(officialEndpoint)
        let snap = try XCTUnwrap(snapshot)
        XCTAssertTrue(snap.connectivityOK, "health 通过应保留 connectivityOK=true（第二层失败不影响第一层）")
        XCTAssertFalse(snap.businessOK, "works 空应 businessOK=false")
        XCTAssertEqual(snap.failure, .business)
    }

    func testRouterBusinessFailureWhenWorksBadJSONStageAware() async throws {
        // health 200 + 坏 JSON → businessValid=false → .business（保留 connectivityOK=true）
        let bad = badJSON
        let clockDate = fixedDate
        MockURLProtocol.setResponder { req in
            if (req.url?.path ?? "").contains("health") {
                return .empty(200)
            }
            return .json(200, bad)
        }
        let prober = makeProber()
        let router = EndpointRouter(
            config: try EndpointRouterConfig(
                connectivityTimeout: fixedTimeout,
                businessTimeout: fixedTimeout,
                validityDuration: 600,
                nearThreshold: 0.3
            ),
            connectivityProbe: prober.connectivityProbe,
            businessProbe: prober.businessProbe,
            clock: { clockDate }
        )
        let snapshot = try await router.probeEndpoint(officialEndpoint)
        let snap = try XCTUnwrap(snapshot)
        XCTAssertTrue(snap.connectivityOK, "health 通过应保留 connectivityOK=true")
        XCTAssertFalse(snap.businessOK)
        XCTAssertEqual(snap.failure, .business)
    }

    func testRouterBusinessFailureWhenWorksMissingIdStageAware() async throws {
        // health 200 + works 缺 id → Work 解码失败 → businessValid=false → .business
        let missingId = worksMissingIdJSON
        let clockDate = fixedDate
        MockURLProtocol.setResponder { req in
            if (req.url?.path ?? "").contains("health") {
                return .empty(200)
            }
            return .json(200, missingId)
        }
        let prober = makeProber()
        let router = EndpointRouter(
            config: try EndpointRouterConfig(
                connectivityTimeout: fixedTimeout,
                businessTimeout: fixedTimeout,
                validityDuration: 600,
                nearThreshold: 0.3
            ),
            connectivityProbe: prober.connectivityProbe,
            businessProbe: prober.businessProbe,
            clock: { clockDate }
        )
        let snapshot = try await router.probeEndpoint(officialEndpoint)
        let snap = try XCTUnwrap(snapshot)
        XCTAssertTrue(snap.connectivityOK, "health 通过应保留 connectivityOK=true")
        XCTAssertFalse(snap.businessOK, "works 缺 id 解码失败应 businessOK=false")
        XCTAssertEqual(snap.failure, .business)
    }

    func testRouterBusinessFailureWhenMissingPaginationStageAware() async throws {
        // health 200 + works 缺 pagination → WorksResponse 解码失败 → .business
        let missingPagination = worksMissingPaginationJSON
        let clockDate = fixedDate
        MockURLProtocol.setResponder { req in
            if (req.url?.path ?? "").contains("health") {
                return .empty(200)
            }
            return .json(200, missingPagination)
        }
        let prober = makeProber()
        let router = EndpointRouter(
            config: try EndpointRouterConfig(
                connectivityTimeout: fixedTimeout,
                businessTimeout: fixedTimeout,
                validityDuration: 600,
                nearThreshold: 0.3
            ),
            connectivityProbe: prober.connectivityProbe,
            businessProbe: prober.businessProbe,
            clock: { clockDate }
        )
        let snapshot = try await router.probeEndpoint(officialEndpoint)
        let snap = try XCTUnwrap(snapshot)
        XCTAssertTrue(snap.connectivityOK)
        XCTAssertFalse(snap.businessOK, "缺 pagination 解码失败应 businessOK=false")
        XCTAssertEqual(snap.failure, .business)
    }

    // MARK: - probeAll 并发端到端

    func testProbeAllProducesSnapshotsForAllEndpoints() async throws {
        // 四端点并发：主站 healthy，100 health 500，200 works 空，300 连接失败
        let valid = validWorksJSON
        let empty = emptyWorksJSON
        let clockDate = fixedDate
        MockURLProtocol.setResponder { req in
            let host = req.url?.host ?? ""
            let isHealth = (req.url?.path ?? "").contains("health")
            switch host {
            case "api.asmr.one":
                return isHealth ? .empty(200) : .json(200, valid)
            case "api.asmr-100.com":
                return .empty(500)
            case "api.asmr-200.com":
                return isHealth ? .empty(200) : .json(200, empty)
            case "api.asmr-300.com":
                throw URLError(.notConnectedToInternet)
            default:
                throw URLError(.unknown)
            }
        }
        let prober = makeProber()
        let router = EndpointRouter(
            config: try EndpointRouterConfig(
                connectivityTimeout: fixedTimeout,
                businessTimeout: fixedTimeout,
                validityDuration: 600,
                nearThreshold: 0.3
            ),
            connectivityProbe: prober.connectivityProbe,
            businessProbe: prober.businessProbe,
            clock: { clockDate }
        )
        let snapshots = try await router.probeAll()
        XCTAssertEqual(snapshots.count, 4, "四端点均应产出快照（healthy/failure，不含 unauthorized/none）")

        let byHost = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.endpoint.host ?? "", $0) })
        XCTAssertTrue(byHost["api.asmr.one"]?.isUsable(at: clockDate) == true, "主站应 healthy")
        XCTAssertEqual(byHost["api.asmr-100.com"]?.failure, .serverError)
        XCTAssertEqual(byHost["api.asmr-200.com"]?.failure, .business)
        XCTAssertEqual(byHost["api.asmr-300.com"]?.failure, .connectivity)
    }

    // MARK: - probeAll 并发取消测试（多请求 hangMode）

    func testProbeAllCancellationIsCooperative() async throws {
        // 四端点挂起后取消外层任务，验证及时传播取消、所有已启动请求终止且无 responder 完成。
        MockURLProtocol.setHangMode()
        let (prober, token) = makeProberWithToken()
        let clockDate = fixedDate
        let router = EndpointRouter(
            config: try EndpointRouterConfig(
                connectivityTimeout: 30,
                businessTimeout: 30,
                validityDuration: 600,
                nearThreshold: 0.3
            ),
            connectivityProbe: prober.connectivityProbe,
            businessProbe: prober.businessProbe,
            clock: { clockDate }
        )
        let task = Task {
            try await router.probeAll()
        }
        // probeAll 并发探测四端点的第一层（health），每端点一个 hang 请求
        MockURLProtocol.waitForStart(token: token, atLeast: 4, timeout: 3)
        let started = MockURLProtocol.startedCount(token: token)
        XCTAssertGreaterThanOrEqual(started, 4, "四端点并发请求应进入 URLProtocol")
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Task.cancel 应使 probeAll 抛 CancellationError")
        } catch is CancellationError {
        } catch let urlError as URLError {
            XCTAssertEqual(urlError.code, .cancelled, "应抛 URLError.cancelled")
        } catch {
            XCTFail("应为取消错误，实际：\(error)")
        }
        // 每个 hang 请求都应进入 stopped（互斥终止），终止总数等于 started
        XCTAssertTrue(MockURLProtocol.waitForStop(token: token, atLeast: started, timeout: 2),
                      "所有已启动请求都须收到实际 stopLoading 事件")
        XCTAssertEqual(MockURLProtocol.completedCount(token: token), 0, "hang 请求不应记录 completed")
        XCTAssertGreaterThanOrEqual(MockURLProtocol.stoppedCount(token: token), started,
            "每个已启动的 hang 请求都应被 stopLoading 首次终止（stopped 总数 >= started）")
        XCTAssertTrue(MockURLProtocol.allTerminated(), "所有请求恰好终止一次")
    }

    // MARK: - MockStore 清理验证（测试间隔离）

    func testMockStoreClearResetsAllState() {
        // clear() 后所有状态归零：mode=none、无 bucket、started/completed/stopped 计数归零。
        // 保证测试间无遗留污染（setUp/tearDown 均调 clear）。
        MockURLProtocol.setHangMode()
        MockURLProtocol.clear()
        XCTAssertTrue(MockURLProtocol.isClean(), "clear 后所有状态应归零")
        XCTAssertEqual(MockURLProtocol.startedCount(), 0)
        XCTAssertEqual(MockURLProtocol.completedCount(), 0)
        XCTAssertEqual(MockURLProtocol.stoppedCount(), 0)
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
        XCTAssertTrue(MockURLProtocol.allTerminated(), "clear 后无活跃请求")
        XCTAssertEqual(MockURLProtocol.activeRequestCount(), 0)
    }
}

// MARK: - ClockSequence（可注入单调时钟 mock）

/// 可控单调时钟序列：按调用顺序返回预设值，供测试注入。
/// @unchecked Sendable：内部用 NSLock 保护，跨线程安全。
private final class ClockSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [TimeInterval]
    private var index = 0

    init(_ values: [TimeInterval]) { self.values = values }

    /// 返回下一个预设值；序列耗尽后重复最后一个值（防止越界）。
    func next() -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        guard !values.isEmpty else { return 0 }
        let v = values[min(index, values.count - 1)]
        index += 1
        return v
    }
}

// MARK: - MockURLProtocol

/// 同步响应或挂起待取消的 URLProtocol 测试桩。
/// stopLoading 只记录终止，不向 client 发送事件；取消结果由 URLSession 自身产生。
/// finishLock 保护互斥终态，禁止停止后的响应及重复终止计数。
/// 每个 session 按 token 隔离记录，MockStore 用单一 NSCondition 保护共享状态。
private final class MockURLProtocol: URLProtocol, @unchecked Sendable {

    struct MockResponse: Sendable {
        let statusCode: Int
        let body: Data
        let headers: [String: String]
    }

    /// 每个 session 的隔离标识。
    static let tokenHeader = "X-Test-Token"

    private static let store = MockStore()

    /// 实例级互斥终止状态（finishLock 保护）。
    private let finishLock = NSLock()
    private var _completed = false
    private var _stopped = false

    /// 原子占用完成态；已完成或停止时禁止再次回调。
    private func tryComplete() -> Bool {
        finishLock.lock(); defer { finishLock.unlock() }
        if _completed || _stopped { return false }
        _completed = true
        return true
    }

    /// 原子占用停止态；已完成或停止时不重复计数。
    private func tryStop() -> Bool {
        finishLock.lock(); defer { finishLock.unlock() }
        if _completed || _stopped { return false }
        _stopped = true
        return true
    }

    // MARK: - 测试配置入口

    static func setResponder(_ responder: @escaping @Sendable (URLRequest) throws -> MockResponse) {
        store.setResponder(responder)
    }

    static func setHangMode() {
        store.setHangMode()
    }

    static func clear() {
        store.clear()
    }

    // 全局查询供 tearDown 检查所有请求。
    static func requests() -> [URLRequest] { store.requests() }
    static func startedCount() -> Int { store.startedCount() }
    static func completedCount() -> Int { store.completedCount() }
    static func stoppedCount() -> Int { store.stoppedCount() }
    static func waitForStart(atLeast count: Int, timeout: TimeInterval) {
        store.waitForStart(atLeast: count, timeout: timeout)
    }

    // 按 token 查询（测试内只断言自己 token 的请求，实现隔离）
    static func requests(token: String) -> [URLRequest] { store.requests(token: token) }
    static func startedCount(token: String) -> Int { store.startedCount(token: token) }
    static func completedCount(token: String) -> Int { store.completedCount(token: token) }
    static func stoppedCount(token: String) -> Int { store.stoppedCount(token: token) }
    static func waitForStart(token: String, atLeast count: Int, timeout: TimeInterval) {
        store.waitForStart(token: token, atLeast: count, timeout: timeout)
    }
    static func waitForStop(token: String, atLeast count: Int, timeout: TimeInterval) -> Bool {
        store.waitForStop(token: token, atLeast: count, timeout: timeout)
    }

    // tearDown 真实断言（clear 前调用）
    static func allTerminated() -> Bool { store.allTerminated() }
    static func activeRequestCount() -> Int { store.activeRequestCount() }
    static func isClean() -> Bool { store.isClean() }

    // MARK: - URLProtocol 子类化

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let mode = Self.store.recordStartAndMode(request)
        switch mode {
        case .responder(let responder):
            do {
                let mock = try responder(request)
                guard let url = request.url else {
                    if tryComplete() {
                        client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                        Self.store.recordCompleted(request)
                    }
                    return
                }
                guard let response = HTTPURLResponse(
                    url: url,
                    statusCode: mock.statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: mock.headers
                ) else {
                    if tryComplete() {
                        client?.urlProtocol(self, didFailWithError: URLError(.unknown))
                        Self.store.recordCompleted(request)
                    }
                    return
                }
                if tryComplete() {
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: mock.body)
                    client?.urlProtocolDidFinishLoading(self)
                    Self.store.recordCompleted(request)
                }
            } catch {
                if tryComplete() {
                    client?.urlProtocol(self, didFailWithError: error)
                    Self.store.recordCompleted(request)
                }
            }
        case .hang:
            // 保持挂起，由 URLSession 取消触发 stopLoading；不伪造完成事件。
            return
        case .none:
            if tryComplete() {
                client?.urlProtocol(self, didFailWithError: URLError(.unknown))
                Self.store.recordCompleted(request)
            }
        }
    }

    override func stopLoading() {
        // 只记录首次终止；取消错误由 URLSession 产生，不向 client 补发回调。
        if tryStop() {
            Self.store.recordStopped(request)
        }
    }
}

private extension MockURLProtocol.MockResponse {
    static func empty(_ statusCode: Int) -> MockURLProtocol.MockResponse {
        MockURLProtocol.MockResponse(statusCode: statusCode, body: Data(), headers: [:])
    }
    static func json(_ statusCode: Int, _ body: String) -> MockURLProtocol.MockResponse {
        MockURLProtocol.MockResponse(
            statusCode: statusCode,
            body: Data(body.utf8),
            headers: ["Content-Type": "application/json"]
        )
    }
}

/// 按 token 隔离请求，所有可变状态由 NSCondition 保护，也供 waitForStart 等待。
/// 完成与停止互斥计数；正常完成后不保证再调用 stopLoading，不能只比较 started 与 stopped。
/// tearDown 在清理前断言 started == completed + stopped。
private final class MockStore: @unchecked Sendable {
    enum Mode: Sendable {
        case responder(@Sendable (URLRequest) throws -> MockURLProtocol.MockResponse)
        case hang
        case none
    }

    /// 按 token 分桶的请求记录与互斥终止计数。
    struct Bucket {
        var requests: [URLRequest] = []
        var started = 0
        var completed = 0   // responder 正常/错误完成（didFinish/didFail）
        var stopped = 0     // stopLoading 首次终止 hang/取消
    }

    private let condition = NSCondition()
    private var _mode: Mode = .none
    private var _buckets: [String: Bucket] = [:]

    func setResponder(_ responder: @escaping @Sendable (URLRequest) throws -> MockURLProtocol.MockResponse) {
        condition.lock(); defer { condition.unlock() }
        _mode = .responder(responder)
        _buckets.removeAll()
    }

    func setHangMode() {
        condition.lock(); defer { condition.unlock() }
        _mode = .hang
        _buckets.removeAll()
    }

    func clear() {
        condition.lock(); defer { condition.unlock() }
        _mode = .none
        _buckets.removeAll()
    }

    /// 记录启动并返回当前模式，同时唤醒启动等待者。
    func recordStartAndMode(_ request: URLRequest) -> Mode {
        let token = request.value(forHTTPHeaderField: MockURLProtocol.tokenHeader) ?? ""
        condition.lock(); defer { condition.unlock() }
        var bucket = _buckets[token] ?? Bucket()
        bucket.requests.append(request)
        bucket.started += 1
        _buckets[token] = bucket
        condition.signal()
        return _mode
    }

    func recordCompleted(_ request: URLRequest) {
        let token = request.value(forHTTPHeaderField: MockURLProtocol.tokenHeader) ?? ""
        condition.lock(); defer { condition.unlock() }
        var bucket = _buckets[token] ?? Bucket()
        bucket.completed += 1
        _buckets[token] = bucket
    }

    func recordStopped(_ request: URLRequest) {
        let token = request.value(forHTTPHeaderField: MockURLProtocol.tokenHeader) ?? ""
        condition.lock(); defer { condition.unlock() }
        var bucket = _buckets[token] ?? Bucket()
        bucket.stopped += 1
        _buckets[token] = bucket
        condition.broadcast()
    }

    // MARK: - 全局合并查询（tearDown 全局断言用）

    func requests() -> [URLRequest] {
        condition.lock(); defer { condition.unlock() }
        return _buckets.values.flatMap { $0.requests }
    }

    func startedCount() -> Int {
        condition.lock(); defer { condition.unlock() }
        return _buckets.values.reduce(0) { $0 + $1.started }
    }

    func completedCount() -> Int {
        condition.lock(); defer { condition.unlock() }
        return _buckets.values.reduce(0) { $0 + $1.completed }
    }

    func stoppedCount() -> Int {
        condition.lock(); defer { condition.unlock() }
        return _buckets.values.reduce(0) { $0 + $1.stopped }
    }

    func waitForStart(atLeast count: Int, timeout: TimeInterval) {
        condition.lock(); defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while startedCountLocked() < count {
            if !condition.wait(until: deadline) { break }
        }
    }

    // MARK: - 按 token 查询（测试内隔离断言用）

    func requests(token: String) -> [URLRequest] {
        condition.lock(); defer { condition.unlock() }
        return _buckets[token]?.requests ?? []
    }

    func startedCount(token: String) -> Int {
        condition.lock(); defer { condition.unlock() }
        return _buckets[token]?.started ?? 0
    }

    func completedCount(token: String) -> Int {
        condition.lock(); defer { condition.unlock() }
        return _buckets[token]?.completed ?? 0
    }

    func stoppedCount(token: String) -> Int {
        condition.lock(); defer { condition.unlock() }
        return _buckets[token]?.stopped ?? 0
    }

    func waitForStart(token: String, atLeast count: Int, timeout: TimeInterval) {
        condition.lock(); defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while (_buckets[token]?.started ?? 0) < count {
            if !condition.wait(until: deadline) { break }
        }
    }

    /// 等待实际终止回调；截止时间只限制失败等待，不代替事件同步。
    func waitForStop(token: String, atLeast count: Int, timeout: TimeInterval) -> Bool {
        condition.lock(); defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while (_buckets[token]?.stopped ?? 0) < count {
            if !condition.wait(until: deadline) {
                return (_buckets[token]?.stopped ?? 0) >= count
            }
        }
        return true
    }

    // MARK: - tearDown 真实断言（clear 前调用）

    /// 每个 bucket started == completed + stopped（每个请求恰好终止一次，互斥计入）。
    func allTerminated() -> Bool {
        condition.lock(); defer { condition.unlock() }
        return _buckets.values.allSatisfy { $0.started == $0.completed + $0.stopped }
    }

    /// 活跃请求数（started - completed - stopped），tearDown 应为 0。
    func activeRequestCount() -> Int {
        condition.lock(); defer { condition.unlock() }
        return _buckets.values.reduce(0) { $0 + ($1.started - $1.completed - $1.stopped) }
    }

    /// 所有状态已清零（mode=none、无 bucket）。
    func isClean() -> Bool {
        condition.lock(); defer { condition.unlock() }
        guard case .none = _mode else { return false }
        return _buckets.isEmpty
    }

    private func startedCountLocked() -> Int {
        _buckets.values.reduce(0) { $0 + $1.started }
    }
}
