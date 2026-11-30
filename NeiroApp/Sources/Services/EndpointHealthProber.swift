import Foundation


/// 测量耗时的单调秒数时钟，不受系统时间回拨影响。
typealias MonotonicClock = @Sendable () -> TimeInterval

/// 探针参数或计时错误；路由器将无效计时映射为解码失败快照。
enum EndpointHealthProberError: Error, Equatable, Sendable {
    case invalidTimeout(TimeInterval)
    case invalidLatency(TimeInterval)
}

/// 提供连通性与作品可用性探针，由 EndpointRouter 解释失败类别并校验超时预算。
/// 取消与传输错误直接传播，耗时使用单调时钟且不钳制。
// SAFETY: 仅持有构造后不变的 URLSession 和 @Sendable 时钟；请求及计时值为局部变量，复用会话不引入共享计时状态。
struct EndpointHealthProber: @unchecked Sendable {
    let session: URLSession
    private let clock: MonotonicClock

    private static let referer = "https://www.asmr.one/"
    private static let origin = "https://www.asmr.one"

    private static let defaultMonotonicClock: MonotonicClock = {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    init(
        session: URLSession = EndpointHealthProber.makeDefaultSession(),
        clock: @escaping MonotonicClock = EndpointHealthProber.defaultMonotonicClock
    ) {
        self.session = session
        self.clock = clock
    }

    /// 会话超时上限覆盖所有合法路由配置，避免提前截断请求；单次预算由请求与路由器竞速控制。
    private static func makeDefaultSession() -> URLSession {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = EndpointRouterConfig.maxTimeoutSeconds
        config.timeoutIntervalForResource = EndpointRouterConfig.maxTimeoutSeconds
        config.httpMaximumConnectionsPerHost = 8
        return AppNetworkSessions.shared.make(configuration: config)
    }

    // MARK: - 连通探针（health GET）

    /// 探测端点连通性；timeout 须为有限正秒数且不超过 maxTimeoutSeconds。
    /// 无 HTTP 响应时状态码为 0；非法计时和传输错误抛出，取消直接传播。
    func probeConnectivity(
        _ endpoint: APIEndpoint,
        timeout: TimeInterval
    ) async throws -> ConnectivityProbeOutcome {
        try Self.validateTimeout(timeout)
        let url = endpoint.baseURL.appendingPathComponent("api/health")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = timeout
        Self.applyBrowserHeaders(to: &req)

        let start = clock()
        let (_, response) = try await AppNetworkSessions.shared.current(session).data(for: req)
        let elapsed = clock() - start
        let latency = try Self.validatedLatency(elapsed)
        let httpStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
        return ConnectivityProbeOutcome(latency: latency, httpStatus: httpStatus)
    }

    // MARK: - 业务探针（works 非空）

    /// 以作品首页探测业务可用性；仅 HTTP 2xx、WorksResponse 解码成功且作品非空时有效。
    /// 超时参数与错误传播遵循 probeConnectivity。
    func probeBusiness(
        _ endpoint: APIEndpoint,
        timeout: TimeInterval
    ) async throws -> BusinessProbeOutcome {
        try Self.validateTimeout(timeout)
        let url = Self.worksURL(for: endpoint)
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = timeout
        Self.applyBrowserHeaders(to: &req)

        let start = clock()
        let (data, response) = try await AppNetworkSessions.shared.current(session).data(for: req)
        let elapsed = clock() - start
        let latency = try Self.validatedLatency(elapsed)

        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let businessValid: Bool
        if (200..<300).contains(status) {
            businessValid = Self.isWorksValid(data)
        } else {
            businessValid = false
        }
        return BusinessProbeOutcome(latency: latency, httpStatus: status, businessValid: businessValid)
    }

    // MARK: - 闭包适配（注入 EndpointRouter）

    var connectivityProbe: ConnectivityProbe {
        { [self] endpoint, timeout in
            try await self.probeConnectivity(endpoint, timeout: timeout)
        }
    }

    var businessProbe: BusinessProbe {
        { [self] endpoint, timeout in
            try await self.probeBusiness(endpoint, timeout: timeout)
        }
    }

    // MARK: - 内部辅助

    private static func validateTimeout(_ timeout: TimeInterval) throws {
        guard timeout.isFinite, timeout > 0, timeout <= EndpointRouterConfig.maxTimeoutSeconds else {
            throw EndpointHealthProberError.invalidTimeout(timeout)
        }
    }

    /// 无效计时必须报错，不能伪装成零延迟的健康端点。
    private static func validatedLatency(_ elapsed: TimeInterval) throws -> TimeInterval {
        guard elapsed.isFinite, elapsed >= 0 else {
            throw EndpointHealthProberError.invalidLatency(elapsed)
        }
        return elapsed
    }

    private static func worksURL(for endpoint: APIEndpoint) -> URL {
        let base = endpoint.baseURL.appendingPathComponent("api/works")
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return base
        }
        components.queryItems = [
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "pageSize", value: "1"),
            URLQueryItem(name: "order", value: "release"),
            URLQueryItem(name: "sort", value: "desc"),
            URLQueryItem(name: "subtitle", value: "0"),
            URLQueryItem(name: "seed", value: "21"),
        ]
        return components.url ?? base
    }

    private static func applyBrowserHeaders(to req: inout URLRequest) {
        req.setValue(APIClient.browserUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        req.setValue(origin, forHTTPHeaderField: "Origin")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
    }

    private static func isWorksValid(_ data: Data) -> Bool {
        guard let response = try? JSONDecoder().decode(WorksResponse.self, from: data) else {
            return false
        }
        return !response.works.isEmpty
    }
}
