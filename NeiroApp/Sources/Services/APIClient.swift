import Foundation

/// 显式绑定的接口来源路由，使跨站切源后播放器打开的作品详情仍沿用音轨原始站点。
enum APIOriginRoute: Equatable, Hashable, Sendable {
    case official
    case selfHosted(SelfHostedRouteOverride)

    var isSelfHosted: Bool {
        if case .selfHosted = self { return true }
        return false
    }

    @MainActor
    func isDetachedFromActiveSite(auth: AuthSession) -> Bool {
        switch self {
        case .official:
            return auth.isSelfHostedCloudSession
        case .selfHosted(let routeOverride):
            return SelfHostedServerStore.shared.activeServer?.id != routeOverride.serverID
        }
    }
}

/// 描述 asmr.one API 请求错误。
enum AsmrAPIError: Error, LocalizedError {
    case invalidURL
    case httpStatus(Int, String)
    case rateLimited(retryAfter: Date?)
    case decoding(Error)
    case transport(Error)
    case unauthorized
    case business(String)
    case custom(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:               return "无效的请求地址"
        case .httpStatus(let code, _):
            // body 保留在错误对象供内部诊断，但不向 UI 暴露原始响应体。
            return "请求失败（HTTP \(code)）"
        case .rateLimited:             return "请求过于频繁（HTTP 429），请稍后重试"
        case .decoding:
            // 不向 UI 暴露原始 DecodingError 描述，避免系统语言或调试信息泄漏。
            return NeiroLocalization.string("数据解析失败，请稍后重试")
        case .transport(let err):
            // 必须委托 NetworkErrorText，否则系统会按设备语言本地化 URLError，
            // 且外层无法从枚举关联值中拆出原始传输错误（如 TLS 失败）。
            return NetworkErrorText.message(for: err)
        case .unauthorized:             return "未登录或登录已过期"
        case .business(let msg):        return "服务暂不可用：\(msg)"
        case .custom(let msg):          return msg
        }
    }

    /// 作品在服务端已被永久移除（HTTP 404 / 410），可安全清理本机陈旧续听/历史缓存。
    /// 认证失效（401）、服务端故障（5xx）、限流（429）与网络超时绝不视为不存在。
    var isWorkNotFound: Bool {
        if case .httpStatus(let code, _) = self {
            return code == 404 || code == 410
        }
        return false
    }
}

extension Error {
    var isWorkNotFoundAPIError: Bool {
        (self as? AsmrAPIError)?.isWorkNotFound == true
    }
}

enum HTTPRetryAfter {
    static func deadline(_ value: String?, now: Date = Date()) -> Date? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if value.utf8.allSatisfy({ (48...57).contains($0) }),
           let seconds = TimeInterval(value), seconds.isFinite {
            let date = now.addingTimeInterval(seconds)
            return date.timeIntervalSinceReferenceDate.isFinite ? date : nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.isLenient = false
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: value) { return max(now, date) }
        }
        return nil
    }
}

/// 区分可接受响应与列表接口的业务异常，供公开读请求决定是否尝试其他镜像。
/// 空列表且总数为零是合法结果；首页面为空但总数非零则视为异常。
enum BusinessValidation: Sendable {
    case ok
    case anomaly(String)
}

/// 将认证响应与实际成功的端点绑定，供会话在身份校验通过后提交路由权威端点。
struct EndpointBoundResponse<T: Decodable> {
    let value: T
    let endpoint: APIEndpoint
}

/// 锁内捕获认证与路由快照，锁外执行异步回调；修订号防止旧请求撤销新会话。
/// SAFETY: 可变状态由同一把锁保护，注入闭包必须支持跨 actor 调用。
private final class AuthHandlers: @unchecked Sendable {
    struct Snapshot: Sendable {
        let revision: UUID
        let tokenProvider: @Sendable () async -> String?
        let onUnauthorized: (@Sendable () async -> Void)?
    }
    private var revision = UUID()
    private let lock = NSLock()
    private var _tokenProvider: @Sendable () async -> String?
    private var _onUnauthorized: (@Sendable () async -> Void)?

    init() {
        _tokenProvider = { nil }
        _onUnauthorized = nil
    }

    func set(tokenProvider: @escaping @Sendable () async -> String?,
             onUnauthorized: @escaping @Sendable () async -> Void,
             updateAuthority: () -> Void = {}) {
        lock.lock(); defer { lock.unlock() }
        revision = UUID()
        _tokenProvider = tokenProvider
        _onUnauthorized = onUnauthorized
        updateAuthority()
    }

    func clearTokenProvider(updateAuthority: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        revision = UUID()
        _tokenProvider = { nil }
        updateAuthority()
    }

    func capture<Value>(_ value: () -> Value) -> (Snapshot, Value) {
        lock.lock(); defer { lock.unlock() }
        return (Snapshot(revision: revision, tokenProvider: _tokenProvider,
                         onUnauthorized: _onUnauthorized), value())
    }

    func updateAuthority(_ action: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        revision = UUID()
        action()
    }

    /// 仅当请求快照仍是当前身份时，原子撤销 token 来源与路由权威端点。
    func revoke(_ snapshot: Snapshot, updateAuthority: () -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard snapshot.revision == revision else { return false }
        revision = UUID()
        _tokenProvider = { nil }
        updateAuthority()
        return true
    }

    /// 检查请求快照是否仍对应当前身份，供异步取 token 后避免使用过期凭据。
    func ifCurrent(_ snapshot: Snapshot) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard snapshot.revision == revision else { return false }
        return true
    }

}

/// 统一处理 API 认证、端点路由和镜像回退。
/// 默认使用官方服务器；每次操作开始时固定候选端点，避免测速更新让同一请求漂移。
/// `RequestCapability` 同时决定是否附带 Bearer 与是否允许回退：公开读取可尝试其他镜像，
/// 账户操作与认证请求不重放，避免重放有副作用的请求或将凭据发送到其他端点。
final class APIClient: ObservableObject {
    /// 初始化时的请求根地址；未注入路由策略时作为唯一候选端点。
    let baseURL: URL
    /// 镜像候选。第一个为默认。
    static let mirrors: [String] = [
        "https://api.asmr.one",
        "https://api.asmr-200.com",
        "https://api.asmr-100.com",
        "https://api.asmr-300.com"
    ]
    static let defaultBaseURL = URL(string: mirrors[0])!

    private(set) var capabilities: ServerCapabilities = .official

    // MARK: - 完全断网纯离线模式 (AirGap / Pure Offline Mode)

    public static let pureOfflineModeKey = "neiro.network.pureOfflineMode"

    public static var isPureOfflineMode: Bool {
        get { UserDefaults.standard.bool(forKey: pureOfflineModeKey) }
        set { UserDefaults.standard.set(newValue, forKey: pureOfflineModeKey) }
    }

    private let authHandlers = AuthHandlers()

    /// 配置令牌来源和失效回调；调用方应弱引用会话，避免循环持有。
    func configureAuth(tokenProvider: @escaping @Sendable () async -> String?,
                       onUnauthorized: @escaping @Sendable () async -> Void,
                       authority: APIEndpoint? = nil) {
        authHandlers.set(tokenProvider: tokenProvider, onUnauthorized: onUnauthorized,
                         updateAuthority: { if let authority { routingPolicy?.bindAuthority(forEndpoint: authority) } })
    }

    /// 清除 token 来源与账户权威端点，供会话退出或失效后调用。
    func clearAuth() {
        authHandlers.clearTokenProvider { routingPolicy?.clearAuthority() }
    }

    private let session: URLSession
    private let prepareRouting: (@Sendable () async -> Void)?

    /// 不持有主 actor 上的设置 Store；未配置策略时仅使用 baseURL。
    private let routingPolicy: EndpointRoutingPolicy?
    private static let networkLogger = NeiroLogger(category: "Network")

    /// 创建可注入 URLSession 和路由策略的客户端。
    init(baseURL: URL = APIClient.defaultBaseURL,
         session: URLSession? = nil,
         policy: EndpointRoutingPolicy? = nil,
         prepareRouting: (@Sendable () async -> Void)? = nil) {
        self.baseURL = baseURL
        self.prepareRouting = prepareRouting
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 30
            config.httpMaximumConnectionsPerHost = 8

            self.session = AppNetworkSessions.shared.make(configuration: config)
        }
        self.routingPolicy = policy
    }

    /// 当前有效的请求根地址，用于在创建时绑定封面、流媒体、下载与搜索 URL。
    /// 自动选择过期或缺失时回退到 `baseURL`；手动选择始终使用固定端点。
    /// 调用方应在操作开始时读取一次，避免测速更新导致同一操作内 URL 漂移。
    var effectiveBaseURL: URL {
        if let policy = routingPolicy, let url = policy.resolveCurrentBaseURL() {
            return url
        }
        return baseURL
    }

    /// 返回指定来源路由对应的请求根地址；传入 `nil` 时沿用当前默认路由。
    func effectiveBaseURL(for originRoute: APIOriginRoute?) -> URL {
        switch originRoute {
        case .official:
            if let policy = routingPolicy,
               let official = policy.resolveCandidates(for: .publicMetadataRead, ignoringSelfHostedOverride: true).first {
                return official.baseURL
            }
            return baseURL
        case .selfHosted(let routeOverride):
            return routeOverride.baseURL
        case nil:
            return effectiveBaseURL
        }
    }

    var isSelfHostedActive: Bool {
        routingPolicy?.currentSelfHostedOverride() != nil
    }

    /// 当前网络路由对应的屏蔽规则来源作用域；主站与各台自建服务器互相隔离。
    var activeBlockRuleScope: BlockRuleScope {
        if let override = routingPolicy?.currentSelfHostedOverride() {
            return .selfHosted(serverID: override.serverID)
        }
        return .official
    }

    var selfHostedOwnerName: String? {
        guard let override = routingPolicy?.currentSelfHostedOverride() else { return nil }
        let trimmed = override.username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "admin" : trimmed
    }

    var activeCapabilities: ServerCapabilities {
        isSelfHostedActive ? .selfHostedKikoeru : .official
    }

    var preferredMediaRoute: AudioMediaRoute {
        if let custom = routingPolicy?.currentSelfHostedOverride() {
            return .selfHosted(headers: custom.additionalHeaders)
        }
        return .asmrOne
    }

    /// 按请求能力解析候选端点；未配置路由策略时只返回初始化时提供的端点。
    private func routingCandidates(
        for capability: RequestCapability,
        ignoresSelfHostedOverride: Bool = false
    ) -> [APIEndpoint] {
        guard let policy = routingPolicy else {
            return [APIEndpoint(baseURL: baseURL, displayName: "configured", kind: .official)]
        }
        return policy.resolveCandidates(
            for: capability,
            ignoringSelfHostedOverride: ignoresSelfHostedOverride
        )
    }

    // MARK: - 通用请求

    /// 按请求能力执行 GET；列表调用可附加业务响应校验。
    /// `pinnedEndpoint` 非空时只请求该端点且不做镜像回退，字幕匹配的 lane 隔离依赖此语义。
    func get<T: Decodable>(_ path: String,
                           query: [URLQueryItem] = [],
                           as type: T.Type,
                           capability: RequestCapability,
                           validator: ((T) -> BusinessValidation)? = nil,
                           pinnedEndpoint: APIEndpoint? = nil,
                           originRoute: APIOriginRoute? = nil,
                           ignoresLocalCache: Bool = false) async throws -> T {
        try await request("GET", path: path, query: query, body: nil, as: type,
                          capability: capability, validator: validator, pinnedEndpoint: pinnedEndpoint,
                          originRoute: originRoute,
                          ignoresLocalCache: ignoresLocalCache)
    }

    /// 按请求能力执行 POST；JSON body 仅编码一次，并在候选端点间复用相同数据。
    func post<T: Decodable>(_ path: String,
                            body: Encodable? = nil,
                            query: [URLQueryItem] = [],
                            as type: T.Type,
                            capability: RequestCapability,
                            validator: ((T) -> BusinessValidation)? = nil,
                            originRoute: APIOriginRoute? = nil,
                            ignoresLocalCache: Bool = false) async throws -> T {
        try await request("POST", path: path, query: query, body: body, as: type,
                          capability: capability, validator: validator,
                          originRoute: originRoute,
                          ignoresLocalCache: ignoresLocalCache)
    }

    /// 按请求能力执行 PUT，并将响应解码为指定类型。
    func put<T: Decodable>(_ path: String,
                           body: Encodable? = nil,
                           query: [URLQueryItem] = [],
                           as type: T.Type,
                           capability: RequestCapability,
                           validator: ((T) -> BusinessValidation)? = nil,
                           originRoute: APIOriginRoute? = nil) async throws -> T {
        try await request("PUT", path: path, query: query, body: body, as: type,
                          capability: capability, validator: validator,
                          originRoute: originRoute)
    }

    /// 按请求能力执行 DELETE；无响应体时将 `EmptyResponse` 作为解码类型。
    func delete<T: Decodable>(_ path: String,
                              query: [URLQueryItem] = [],
                              as type: T.Type,
                              capability: RequestCapability,
                              validator: ((T) -> BusinessValidation)? = nil,
                              originRoute: APIOriginRoute? = nil) async throws -> T {
        try await request("DELETE", path: path, query: query, body: nil, as: type,
                          capability: capability, validator: validator,
                          originRoute: originRoute)
    }

    private func request<T: Decodable>(_ method: String,
                                        path: String,
                                        query: [URLQueryItem],
                                        body: Encodable?,
                                        as type: T.Type,
                                        capability: RequestCapability,
                                        validator: ((T) -> BusinessValidation)?,
                                        pinnedEndpoint: APIEndpoint? = nil,
                                        originRoute: APIOriginRoute? = nil,
                                        ignoresLocalCache: Bool = false) async throws -> T {
        try await routed(capability: capability,
                         method: method, body: body, as: type,
                         validator: validator,
                         candidateOverride: pinnedEndpoint.map { [$0] },
                         originRoute: originRoute,
                         ignoresLocalCache: ignoresLocalCache) { endpoint in
            try buildURL(endpoint: endpoint, path: path, query: query)
        }.value
    }

    /// 当前路由策略下可用于公开读取的端点清单，按延迟排序；未配置策略时仅初始化端点。
    /// 字幕匹配以该清单建立并发 lane，主站与镜像各自独立限速。
    var lookupEndpoints: [APIEndpoint] {
        lookupEndpoints(ignoringSelfHostedOverride: false)
    }

    func lookupEndpoints(ignoringSelfHostedOverride: Bool) -> [APIEndpoint] {
        if let routingPolicy {
            return routingPolicy.resolveCandidates(
                for: .publicMetadataRead,
                ignoringSelfHostedOverride: ignoringSelfHostedOverride
            )
        }
        return [APIEndpoint(baseURL: baseURL, displayName: "configured", kind: .official)]
    }

    /// 仅公开读取可尝试后续镜像；候选耗尽时抛出最后一次错误。
    /// 取消、认证错误和普通 4xx 立即终止；5xx、解码及传输故障允许回退。
    /// 请求体只编码一次；成功端点随响应返回，是否绑定由会话校验决定。
    /// `candidateOverride` 非空时完全替代路由候选，用于固定端点的隔离请求。
    private func routed<T: Decodable>(
        capability: RequestCapability,
        method: String,
        body: Encodable?,
        as type: T.Type,
        validator: ((T) -> BusinessValidation)?,
        candidateOverride: [APIEndpoint]? = nil,
        ignoresSelfHostedOverride: Bool = false,
        originRoute: APIOriginRoute? = nil,
        ignoresLocalCache: Bool = false,
        urlBuilder: (APIEndpoint) throws -> URL
    ) async throws -> EndpointBoundResponse<T> {
        if Self.isPureOfflineMode {
            throw AsmrAPIError.transport(URLError(.notConnectedToInternet))
        }
        let effectiveIgnoresSelfHosted: Bool
        let selfHostedOverride: SelfHostedRouteOverride?
        let effectiveCandidateOverride: [APIEndpoint]?
        switch originRoute {
        case .official:
            effectiveIgnoresSelfHosted = true
            selfHostedOverride = nil
            effectiveCandidateOverride = candidateOverride
        case .selfHosted(let explicitOverride):
            effectiveIgnoresSelfHosted = false
            selfHostedOverride = explicitOverride
            effectiveCandidateOverride = candidateOverride ?? [explicitOverride.endpoint]
        case nil:
            effectiveIgnoresSelfHosted = ignoresSelfHostedOverride
            selfHostedOverride = ignoresSelfHostedOverride ? nil : routingPolicy?.currentSelfHostedOverride()
            effectiveCandidateOverride = candidateOverride
        }
        if capability.allowsMirrorFallback && selfHostedOverride == nil { await prepareRouting?() }
        try Task.checkCancellation()
        let candidates: [APIEndpoint]
        let authSnapshot: AuthHandlers.Snapshot?
        if let effectiveCandidateOverride {
            candidates = effectiveCandidateOverride
            let useOfficialAuth = capability.requiresAuth && !effectiveCandidateOverride.contains(where: { $0.kind == .selfHosted })
            authSnapshot = useOfficialAuth
                ? authHandlers.capture { effectiveCandidateOverride }.0 : nil
        } else if let selfHostedOverride {
            // 自建服走独立 Token 与 Cookie，不触发官方站 401 注销流程。
            candidates = [selfHostedOverride.endpoint]
            authSnapshot = nil
        } else if capability.requiresAuth {
            let context = authHandlers.capture {
                routingCandidates(for: capability, ignoresSelfHostedOverride: effectiveIgnoresSelfHosted)
            }
            authSnapshot = context.0
            candidates = context.1
        } else {
            authSnapshot = nil
            candidates = routingCandidates(
                for: capability,
                ignoresSelfHostedOverride: effectiveIgnoresSelfHosted
            )
        }
        // 编码结果在所有候选间复用，避免同一逻辑请求的 body 随重试变化。
        let bodyData: Data?
        if let body {
            bodyData = try JSONEncoder().encode(body)
        } else {
            bodyData = nil
        }
        var lastError: Error = AsmrAPIError.invalidURL
        for endpoint in candidates {
            let startedAt = ContinuousClock.now
            do {
                let url = try urlBuilder(endpoint)
                let result = try await sendOnce(url: url, method: method, bodyData: bodyData,
                                                 as: type, authSnapshot: authSnapshot,
                                                 endpoint: endpoint,
                                                 selfHostedOverride: endpoint.kind == .selfHosted ? selfHostedOverride : nil,
                                                 ignoresLocalCache: ignoresLocalCache)
                let elapsed = startedAt.duration(to: .now)
                let elapsedMs = Int(elapsed.components.seconds * 1000)
                    + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
                Self.networkLogger.debug("\(method) \(url.path) HTTP 2xx (\(elapsedMs)ms)", detail: "endpoint=\(endpoint.displayName)")
                if let validator {
                    switch validator(result) {
                    case .ok:
                        break
                    case .anomaly(let msg):
                        if capability.allowsMirrorFallback {
                            lastError = AsmrAPIError.business(msg)
                            continue
                        }
                        throw AsmrAPIError.business(msg)
                    }
                }
                return EndpointBoundResponse(value: result, endpoint: endpoint)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as AsmrAPIError {
                switch error {
                case .unauthorized:
                    Self.networkLogger.warning("\(method) 端点 \(endpoint.displayName) 返回 401 未授权")
                    throw error
                case .rateLimited:
                    Self.networkLogger.warning("\(method) 端点 \(endpoint.displayName) 请求触发限流 (429)")
                    throw error
                case .httpStatus(let code, _):
                    if capability.allowsMirrorFallback && (500..<600).contains(code) {
                        Self.networkLogger.warning("\(method) 端点 \(endpoint.displayName) 返回 HTTP \(code)，切换镜像回退")
                        lastError = error
                        continue
                    }
                    Self.networkLogger.error("\(method) 端点 \(endpoint.displayName) 请求失败: HTTP \(code)")
                    throw error
                case .decoding(let detail):
                    Self.networkLogger.warning("\(method) 端点 \(endpoint.displayName) 响应解码失败", detail: detail.localizedDescription)
                    if capability.allowsMirrorFallback {
                        lastError = error
                        continue
                    }
                    throw error
                case .business(let msg):
                    Self.networkLogger.warning("\(method) 端点 \(endpoint.displayName) 业务校验异常: \(msg)")
                    if capability.allowsMirrorFallback {
                        lastError = error
                        continue
                    }
                    throw error
                case .invalidURL, .custom:
                    Self.networkLogger.error("\(method) 请求异常", detail: error.localizedDescription)
                    throw error
                case .transport:
                    // 纯离线拦截直接抛出 .transport；URLSession 传输错误由下方 catch 分类。
                    if capability.allowsMirrorFallback {
                        lastError = error
                        continue
                    }
                    throw error
                }
            } catch {
                if let urlError = error as? URLError, urlError.code == .cancelled {
                    throw CancellationError()
                }
                if capability.allowsMirrorFallback {
                    Self.networkLogger.warning("\(method) 端点 \(endpoint.displayName) 传输故障，尝试下一镜像", detail: error.localizedDescription)
                    lastError = AsmrAPIError.transport(error)
                    continue
                }
                Self.networkLogger.error("\(method) 请求传输失败", detail: error.localizedDescription)
                throw AsmrAPIError.transport(error)
            }
        }
        throw lastError
    }

    /// 使用本次候选端点构造请求 URL，避免回退时误用客户端默认地址。
    private func buildURL(endpoint: APIEndpoint, path: String, query: [URLQueryItem]) throws -> URL {
        guard var components = URLComponents(url: endpoint.baseURL.appendingPathComponent(path),
                                             resolvingAgainstBaseURL: false) else {
            throw AsmrAPIError.invalidURL
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw AsmrAPIError.invalidURL }
        return url
    }

    /// 发送一个已构造的请求，并集中处理请求头、认证、响应解码与错误分类。
    /// 传输错误原样抛出，由路由层分类；这样取消不会被误判为可回退的网络故障。
    private func sendOnce<T: Decodable>(url: URL,
                                         method: String,
                                         bodyData: Data?,
                                         as type: T.Type,
                                         authSnapshot: AuthHandlers.Snapshot?,
                                         endpoint: APIEndpoint,
                                         selfHostedOverride: SelfHostedRouteOverride?,
                                         ignoresLocalCache: Bool = false) async throws -> T {
        if Self.isPureOfflineMode {
            throw AsmrAPIError.transport(URLError(.notConnectedToInternet))
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 15
        if ignoresLocalCache {
            req.cachePolicy = .reloadIgnoringLocalCacheData
        }
        if endpoint.kind == .selfHosted {
            req.setValue("Neiro", forHTTPHeaderField: "User-Agent")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            if let selfHostedOverride {
                for (key, value) in selfHostedOverride.additionalHeaders {
                    req.setValue(value, forHTTPHeaderField: key)
                }
            }
        } else {
            // 官方服务器要求浏览器来源标识。
            req.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("https://www.asmr.one/", forHTTPHeaderField: "Referer")
            req.setValue("https://www.asmr.one", forHTTPHeaderField: "Origin")
            req.setValue("application/json", forHTTPHeaderField: "Accept")

            if let authSnapshot {
                guard let token = await authSnapshot.tokenProvider(), !token.isEmpty else {
                    throw AsmrAPIError.unauthorized
                }
                guard authHandlers.ifCurrent(authSnapshot) else { throw CancellationError() }
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
        }

        if let bodyData {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = bodyData
        }

        let (data, response) = try await AppNetworkSessions.shared.current(
            session,
            bypassProxy: endpoint.kind == .selfHosted
        ).data(for: req)
        return try await self.finish(
            data: data,
            response: response,
            as: type,
            authSnapshot: authSnapshot,
            selfHostedOverride: endpoint.kind == .selfHosted ? selfHostedOverride : nil
        )
    }

    private func finish<T: Decodable>(data: Data, response: URLResponse, as type: T.Type,
                                      authSnapshot: AuthHandlers.Snapshot?,
                                      selfHostedOverride: SelfHostedRouteOverride? = nil) async throws -> T {
        guard let http = response as? HTTPURLResponse else {
            throw AsmrAPIError.custom("无 HTTP 响应")
        }

        if http.statusCode == 401 {
            // 登录请求的 401 表示凭据错误；只有携带会话认证的请求才清除现有会话。
            if let authSnapshot { await notifyUnauthorized(authSnapshot) }
            if let selfHostedOverride {
                let serverID = selfHostedOverride.serverID
                let bearerToken = selfHostedOverride.bearerToken
                await MainActor.run {
                    SelfHostedServerStore.shared.markTokenInvalidated(
                        forServerID: serverID,
                        matchingToken: bearerToken
                    )
                }
            }
            throw AsmrAPIError.unauthorized
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            // 仅认证请求的响应体可表明令牌失效；普通服务错误与登录失败不应注销会话。
            let lower = body.lowercased()
            if lower.contains("jwt expired") || lower.contains("no authorization token was found") {
                if let authSnapshot {
                    await notifyUnauthorized(authSnapshot)
                }
                if let selfHostedOverride {
                    let serverID = selfHostedOverride.serverID
                    let bearerToken = selfHostedOverride.bearerToken
                    await MainActor.run {
                        SelfHostedServerStore.shared.markTokenInvalidated(
                            forServerID: serverID,
                            matchingToken: bearerToken
                        )
                    }
                }
                if authSnapshot != nil || selfHostedOverride != nil {
                    throw AsmrAPIError.unauthorized
                }
            }
            if http.statusCode == 429 {
                throw AsmrAPIError.rateLimited(retryAfter: HTTPRetryAfter.deadline(http.value(forHTTPHeaderField: "Retry-After")))
            }
            throw AsmrAPIError.httpStatus(http.statusCode, String(body.prefix(200)))
        }

        if data.isEmpty, T.self == EmptyResponse.self {
            return EmptyResponse() as! T
        }

        // 每次请求独立创建解码器，避免并发共享可变实例。
        let localDecoder = JSONDecoder()
        do {
            return try localDecoder.decode(T.self, from: data)
        } catch {
            throw AsmrAPIError.decoding(error)
        }
    }

    // MARK: - 401 失效通知

    /// 使用请求捕获的回调处理令牌失效，并原子撤销对应认证快照与账户权威端点。
    /// 修订号校验可阻止过期请求清除后来建立的会话；回调在锁外异步执行。
    private func notifyUnauthorized(_ snapshot: AuthHandlers.Snapshot) async {
        guard authHandlers.revoke(snapshot, updateAuthority: { routingPolicy?.clearAuthority() }) else { return }
        if let callback = snapshot.onUnauthorized {
            await callback()
        }
    }

    // MARK: - 认证回执

    /// 执行认证 POST 并返回实际成功端点，供会话在凭据校验通过后提交端点绑定。
    func postWithEndpoint<T: Decodable>(_ path: String,
                                         body: Encodable? = nil,
                                         query: [URLQueryItem] = [],
                                         as type: T.Type,
                                         capability: RequestCapability,
                                         ignoresSelfHostedOverride: Bool = false) async throws -> EndpointBoundResponse<T> {
        try await routed(capability: capability,
                         method: "POST", body: body, as: type, validator: nil,
                         ignoresSelfHostedOverride: ignoresSelfHostedOverride) { endpoint in
            try buildURL(endpoint: endpoint, path: path, query: query)
        }
    }

    /// 执行认证 GET 并返回实际成功端点，供会话恢复校验后提交端点绑定。
    func getWithEndpoint<T: Decodable>(_ path: String,
                                        query: [URLQueryItem] = [],
                                        as type: T.Type,
                                        capability: RequestCapability,
                                        ignoresSelfHostedOverride: Bool = false) async throws -> EndpointBoundResponse<T> {
        try await routed(capability: capability,
                         method: "GET", body: nil, as: type, validator: nil,
                         ignoresSelfHostedOverride: ignoresSelfHostedOverride) { endpoint in
            try buildURL(endpoint: endpoint, path: path, query: query)
        }
    }

    /// 登录或恢复通过请求代次、响应有效性与 Keychain 检查后，绑定实际成功的认证端点。
    /// authority 由 `AuthSession` 管理，失败的认证操作不会覆盖现有绑定。
    func bindAuthority(forEndpoint endpoint: APIEndpoint) {
        authHandlers.updateAuthority { routingPolicy?.bindAuthority(forEndpoint: endpoint) }
    }

    // MARK: - 搜索 URL 构造

    /// 将搜索表达式编码为单个路径段，避免 `%` 被路径构造再次转义。
    func searchURL(expression: String, query: [URLQueryItem]) -> URL? {
        searchURL(expression: expression, query: query, baseURL: effectiveBaseURL)
    }

    /// 将搜索表达式编码为单个路径段；直接设置 percentEncodedPath，避免百分号二次转义。
    func searchURL(expression: String, query: [URLQueryItem], baseURL: URL) -> URL? {
        guard var components = URLComponents(url: baseURL,
                                             resolvingAgainstBaseURL: false) else {
            return nil
        }
        // 单 path segment 允许集：unreserved + !'()*（encodeURIComponent 保留集）
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        allowed.insert(charactersIn: "!'()*")
        let encoded = expression.addingPercentEncoding(withAllowedCharacters: allowed) ?? expression
        let base = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.percentEncodedPath = "\(base)/api/search/\(encoded)"
        if !query.isEmpty { components.queryItems = query }
        return components.url
    }

    /// 按请求能力执行搜索，并将表达式编码为单个 URL 路径段。
    /// `capability` 决定认证与镜像回退语义；`validator` 可用于检查列表响应的业务完整性。
    func search<T: Decodable>(expression: String,
                               query: [URLQueryItem] = [],
                               as type: T.Type,
                               capability: RequestCapability,
                               validator: ((T) -> BusinessValidation)? = nil,
                               pinnedEndpoint: APIEndpoint? = nil,
                               originRoute: APIOriginRoute? = nil,
                               ignoresLocalCache: Bool = false) async throws -> T {
        try await routed(capability: capability,
                         method: "GET", body: nil as Encodable?, as: type,
                         validator: validator,
                         candidateOverride: pinnedEndpoint.map { [$0] },
                         originRoute: originRoute,
                         ignoresLocalCache: ignoresLocalCache) { endpoint in
            guard let url = self.searchURL(expression: expression, query: query,
                                            baseURL: endpoint.baseURL) else {
                throw AsmrAPIError.invalidURL
            }
            return url
        }.value
    }

    // MARK: - URL 构造

    /// 构造封面 URL；可指定端点，使 URL 在测速或路由状态变化后保持稳定。
    /// `type` 支持 `main`、`sam`、`240x240` 与 `360x360`。
    func coverURL(workId: Int, type: String = "main", baseURL: URL? = nil) -> URL {
        let base = baseURL ?? effectiveBaseURL
        return base
            .appendingPathComponent("api/cover/\(workId)")
            .appendingQueryItem(URLQueryItem(name: "type", value: type))
    }

    func coverURL(workId: Int, type: String = "main", originRoute: APIOriginRoute?) -> URL {
        coverURL(workId: workId, type: type, baseURL: effectiveBaseURL(for: originRoute))
    }

    /// 构造自建 Kikoeru 自定义播放列表封面 URL。
    func playlistCustomCoverURL(id: String, version: String? = nil, baseURL: URL? = nil) -> URL {
        let base = baseURL ?? effectiveBaseURL
        var url = base.appendingPathComponent("api/playlists/\(id)/cover")
        if let version, !version.isEmpty {
            url = url.appendingQueryItem(URLQueryItem(name: "v", value: version))
        }
        return url
    }

    func playlistCustomCoverURL(id: String, version: String? = nil, originRoute: APIOriginRoute?) -> URL {
        playlistCustomCoverURL(id: id, version: version, baseURL: effectiveBaseURL(for: originRoute))
    }

    /// 构造流式播放 URL；可指定端点以固定 URL 的服务来源。
    func streamURL(workId: Int, fileId: String, baseURL: URL? = nil) -> URL {
        let base = baseURL ?? effectiveBaseURL
        return base
            .appendingPathComponent("api/media/stream")
            .appendingPathComponent("\(workId)")
            .appendingPathComponent(fileId)
    }

    /// 构造下载 URL；可指定端点以固定 URL 的服务来源。
    func downloadURL(workId: Int, fileId: String, baseURL: URL? = nil) -> URL {
        let base = baseURL ?? effectiveBaseURL
        return base
            .appendingPathComponent("api/media/download")
            .appendingPathComponent("\(workId)")
            .appendingPathComponent(fileId)
    }

    // MARK: - 常量

    static let browserUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/142.0.0.0 Safari/537.36"
}

// MARK: - 空响应

/// 表示请求成功但响应不包含模型数据的 API 操作。
struct EmptyResponse: Codable, Equatable {
    init() {}
    init(from decoder: Decoder) throws { self.init() }
    func encode(to encoder: Encoder) throws {}
}

// MARK: - 搜索 URL 验证（Debug）

#if DEBUG
extension APIClient {
    /// 校验搜索表达式编码为单个路径段，并覆盖多语言文本及结构化语法。
    static func assertSearchURLEncoding() {
        let client = APIClient()
        let cases: [(String, String)] = [
            ("纯爱", "中文"),
            ("\"纯爱\"", "引号"),
            ("-\"纯爱\"", "排除"),
            ("RJ01614939", "RJ编号"),
            ("大山チロル", "日文"),
            ("$tag:纯爱$", "结构化"),
            ("$tag:双声道立体声/人头麦$", "含斜杠"),
            ("$-age:adult$", "排除结构化"),
        ]
        for (expr, label) in cases {
            guard let url = client.searchURL(expression: expr, query: []) else {
                assertionFailure("searchURL 返回 nil：\(label)")
                continue
            }
            let s = url.absoluteString
            assert(!s.contains("%25"), "搜索 URL 二次编码：\(label) \(s)")
            assert(s.contains("/api/search/"), "搜索 URL 缺少 /api/search/ 前缀：\(label) \(s)")
            if let r = s.range(of: "/api/search/") {
                let after = String(s[r.upperBound...])
                assert(!after.contains("/"), "搜索 segment 含裸斜杠：\(label) \(s)")
                let decoded = after.removingPercentEncoding ?? after
                assert(decoded == expr, "解码后 segment 不等于原表达式：\(label) decoded=\(decoded) expr=\(expr)")
            }
            if expr.contains("$") { assert(s.contains("%24"), "$ 未编码：\(label) \(s)") }
            if expr.contains(":") { assert(s.contains("%3A"), ": 未编码：\(label) \(s)") }
            if expr.contains("\"") { assert(s.contains("%22"), "引号未编码：\(label) \(s)") }
            if expr.contains("/") { assert(s.contains("%2F"), "斜杠未编码为 %2F：\(label) \(s)") }
        }
    }
}
#endif

// MARK: - URL 辅助

private extension URL {
    func appendingQueryItem(_ item: URLQueryItem) -> URL {
        var components = URLComponents(url: self, resolvingAgainstBaseURL: false) ?? URLComponents()
        var items = components.queryItems ?? []
        items.append(item)
        components.queryItems = items
        return components.url ?? self
    }
}
