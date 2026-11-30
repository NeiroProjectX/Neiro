import Foundation

// MARK: - 端点路由模型

// MARK: - APIEndpoint

/// 一个可路由的镜像端点。纯值类型，不持有 URLSession 或运行时状态。
///
/// 以规范化根 URL 为稳定身份，统一协议、主机、默认端口与根尾斜杠。
/// `displayName` 与 `kind` 为展示/分类元数据，不参与相等与哈希，
/// 因此展示名变更不影响 `EndpointID.id(for:)` 反查。
struct APIEndpoint: Sendable, Equatable, Hashable, Identifiable {
    let baseURL: URL
    let displayName: String
    let kind: EndpointKind

    /// 与相等及哈希使用同一规范化 URL，避免身份判定不一致。
    var id: URL { canonicalIdentityURL }

    var host: String? { baseURL.host }

    /// 规范化端点身份，统一 scheme、host、默认端口与根尾斜杠。
    /// path 和 query 保持大小写敏感；解析失败时保留原 URL。
    internal var canonicalIdentityURL: URL {
        guard var c = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return baseURL
        }
        c.scheme = c.scheme?.lowercased()
        c.host = c.host?.lowercased()
        if let port = c.port {
            let isDefault = (c.scheme == "https" && port == 443)
                || (c.scheme == "http" && port == 80)
            if isDefault { c.port = nil }
        }
        if c.path.isEmpty || c.path == "/" { c.path = "" }
        return c.url ?? baseURL
    }

    /// 规范化身份字符串：与 `canonicalIdentityURL` 同源，用于 `==`/`hash`/反查。
    internal var normalizedBaseURLString: String {
        canonicalIdentityURL.absoluteString
    }

    static func == (lhs: APIEndpoint, rhs: APIEndpoint) -> Bool {
        lhs.normalizedBaseURLString == rhs.normalizedBaseURLString
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(normalizedBaseURLString)
    }

    enum EndpointKind: String, Sendable, Equatable, Hashable {
        /// 官方主站（api.asmr.one）。
        case official
        /// 非官方镜像（100/200/300 等）。
        case mirror
    }
}

// MARK: - 规范端点清单

/// 规范端点标识。覆盖主站与 100/200/300 三镜像。
enum EndpointID: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case official    = "official"
    case mirror100   = "mirror-100"
    case mirror200   = "mirror-200"
    case mirror300   = "mirror-300"
}

extension EndpointID {
    var displayName: String {
        switch self {
        case .official:  return "主站"
        case .mirror100: return "100"
        case .mirror200: return "200"
        case .mirror300: return "300"
        }
    }

    var baseURL: URL {
        switch self {
        case .official:  return Self.requireURL("https://api.asmr.one")
        case .mirror100: return Self.requireURL("https://api.asmr-100.com")
        case .mirror200: return Self.requireURL("https://api.asmr-200.com")
        case .mirror300: return Self.requireURL("https://api.asmr-300.com")
        }
    }

    var kind: APIEndpoint.EndpointKind {
        switch self {
        case .official:  return .official
        case .mirror100, .mirror200, .mirror300: return .mirror
        }
    }

    var endpoint: APIEndpoint {
        APIEndpoint(baseURL: baseURL, displayName: displayName, kind: kind)
    }

    /// 规范端点全集（主站 + 三镜像），顺序固定，便于测试与设置页展示。
    static var allEndpoints: [APIEndpoint] {
        allCases.map { $0.endpoint }
    }

    /// 按规范化 URL 反查端点 ID，非内置端点返回 `nil`。
    static func id(for endpoint: APIEndpoint) -> EndpointID? {
        let target = endpoint.normalizedBaseURLString
        return allCases.first { $0.endpoint.normalizedBaseURLString == target }
    }

    /// 规范 URL 必然合法；非法为编程错误。
    private static func requireURL(_ s: String) -> URL {
        guard let u = URL(string: s) else { preconditionFailure("规范端点 URL 非法: \(s)") }
        return u
    }
}

// MARK: - EndpointSelectionMode

/// 端点选择模式。决定 UI 与路由层如何确定当前生效端点。
///
/// 通过 `EndpointID` 引用端点，使偏好可 Codable 持久化。
/// 采用**显式、版本稳定的编码协议**：`{"mode":"auto"}` 或
/// `{"mode":"manual","endpointID":"mirror-100"}`，不依赖自动合成结构。
/// 未知 `mode` 或未知 `endpointID` 解码失败（抛错），避免静默降级掩盖损坏数据。
enum EndpointSelectionMode: Sendable, Equatable, Hashable, Codable {
    /// 自动：由测速结果选择业务验证通过的最快端点。
    case auto
    /// 手动：固定到指定规范端点，不参与自动切换。
    case manual(EndpointID)

    var isManual: Bool {
        if case .manual = self { return true }
        return false
    }

    /// 是否允许自动切换。手动模式禁止自动切换，避免覆盖用户选择。
    var allowsAutomaticSwitch: Bool {
        !isManual
    }

    /// 手动模式下绑定的规范端点值；自动模式返回 nil。
    var pinnedEndpoint: APIEndpoint? {
        if case .manual(let id) = self { return id.endpoint }
        return nil
    }

    /// 手动模式下绑定的规范端点 ID；自动模式返回 nil。
    var pinnedEndpointID: EndpointID? {
        if case .manual(let id) = self { return id }
        return nil
    }

    // MARK: - 编码与解码

    private enum CodingKeys: String, CodingKey {
        case mode
        case endpointID
    }

    private enum Mode: String, Codable {
        case auto
        case manual
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let mode = try c.decode(Mode.self, forKey: .mode)
        switch mode {
        case .auto:
            self = .auto
        case .manual:
            let id = try c.decode(EndpointID.self, forKey: .endpointID)
            self = .manual(id)
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .auto:
            try c.encode(Mode.auto, forKey: .mode)
        case .manual(let id):
            try c.encode(Mode.manual, forKey: .mode)
            try c.encode(id, forKey: .endpointID)
        }
    }
}

// MARK: - RequestCapability

/// 按副作用与可重放性分类请求，决定鉴权和跨镜像重试边界。
enum RequestCapability: Sendable, Equatable, Hashable {
    /// 公开元数据读取（如 GET /api/works、/api/search）。无副作用、可重放。
    case publicMetadataRead
    /// 公开只读 POST（如热门池查询）。语义无副作用、可重放。
    case publicReadOnlyPost
    /// 媒体读取（音频流、封面、文件树）。GET 语义、可重放。
    case mediaRead
    /// 账户读取（用户信息、收藏列表等）。需鉴权，但不产生写副作用。
    case accountRead
    /// 账户写操作。需鉴权，不可跨端点重放。
    case accountMutation
    /// 认证请求。绑定 authority，不可跨镜像重放。
    case authentication
}

extension RequestCapability {
    /// 是否可安全跨镜像重放（无副作用且不绑定账户 authority）。
    var isReplayableAcrossMirrors: Bool {
        switch self {
        case .publicMetadataRead, .publicReadOnlyPost, .mediaRead:
            return true
        case .accountRead, .accountMutation, .authentication:
            return false
        }
    }

    /// 是否允许镜像 fallback。等价于可跨镜像重放。
    var allowsMirrorFallback: Bool { isReplayableAcrossMirrors }

    /// 是否需要携带已有鉴权令牌（Bearer）。
    var requiresAuth: Bool {
        switch self {
        case .accountRead, .accountMutation:
            return true
        case .publicMetadataRead, .publicReadOnlyPost, .mediaRead, .authentication:
            return false
        }
    }

    /// 是否为写操作（产生服务端状态变更）。
    var isMutation: Bool {
        switch self {
        case .accountMutation, .authentication:
            return true
        case .publicMetadataRead, .publicReadOnlyPost, .mediaRead, .accountRead:
            return false
        }
    }
}

// MARK: - EndpointFailureCategory

/// 端点失败类别，供健康探测与路由重试使用。
/// 鉴权失败不代表端点不健康，不能触发镜像切换。
enum EndpointFailureCategory: Sendable, Equatable, Hashable {
    case none
    /// 网络不可达：DNS、连接失败、断网等。
    case connectivity
    case timeout
    case cancelled
    /// 鉴权失败：401 / 403。不当健康故障，不 fallback。
    case unauthorized
    /// 其他 4xx 客户端错误。
    case clientError
    /// 5xx 服务端错误。
    case serverError
    case decode
    /// 业务验证失败：HTTP 2xx 但业务不可用（如空池、结构错误、works 为空）。
    case business
    /// 收到 HTTP 响应但状态码非预期（1xx 信息响应、>=600 非标准码）。
    /// 连通已成立，归业务层失败，可经 `businessProbeFailure` 表达。
    case unexpectedHTTP
}

extension EndpointFailureCategory {
    /// 依据 HTTP 状态码与业务有效性判定失败类别。
    ///
    /// - Parameters:
    ///   - httpStatus: HTTP 状态码；0 或负数视为无 HTTP 响应（连通失败）。
    ///   - businessValid: HTTP 2xx 时业务是否可解析可用。
    init(httpStatus: Int, businessValid: Bool) {
        switch httpStatus {
        case 200..<300:
            self = businessValid ? .none : .business
        case 300..<400:
            // 已收到 HTTP 重定向响应，说明基础连通成立；此处按客户端异常归类。
            self = .clientError
        case 401, 403:
            self = .unauthorized
        case 400..<500:
            self = .clientError
        case 500..<600:
            self = .serverError
        case 100..<200, 600...:
            // 非预期状态码仍是有效 HTTP 响应，不能据此认定网络不通。
            self = .unexpectedHTTP
        default:
            self = .connectivity
        }
    }

    /// 将网络与解码错误分类；显式识别任务取消，避免污染端点健康记录。
    init(error: Error) {
        if error is CancellationError {
            self = .cancelled
            return
        }
        guard let urlError = error as? URLError else {
            self = .decode
            return
        }
        switch urlError.code {
        case .timedOut:
            self = .timeout
        case .cancelled:
            self = .cancelled
        case .notConnectedToInternet,
             .networkConnectionLost,
             .cannotConnectToHost,
             .cannotFindHost,
             .dnsLookupFailed:
            self = .connectivity
        default:
            self = .connectivity
        }
    }

    /// 是否为端点健康故障（可触发 fallback 判定）。
    ///
    /// `unauthorized` 与 `none` 不属于健康故障；`cancelled` 是调用方主动行为，不当故障。
    var isEndpointHealthFailure: Bool {
        switch self {
        case .none, .unauthorized, .cancelled:
            return false
        case .connectivity, .timeout, .clientError, .serverError, .decode, .business, .unexpectedHTTP:
            return true
        }
    }

    /// 是否属于连通类故障；失败类别不决定探针失败阶段。
    /// 超时也可能发生在业务探针，不能据此否定已成功的基础连通性。
    var isConnectivityLayerFailure: Bool {
        self == .connectivity || self == .timeout
    }

    /// 是否属于业务类故障；探针失败阶段仍由快照工厂决定。
    var isBusinessLayerFailure: Bool {
        switch self {
        case .business, .clientError, .serverError, .decode, .unexpectedHTTP:
            return true
        case .none, .connectivity, .timeout, .cancelled, .unauthorized:
            return false
        }
    }
}

// MARK: - EndpointHealthSnapshot

/// 端点健康快照，记录分层探测结果、延迟和有效期，供路由选择使用。
///
/// 工厂方法分别确定失败阶段与基础连通性，错误类别独立保留。
/// 因此业务探针超时仍可保留基础连通成功的结果；取消与鉴权失败不生成故障快照。
struct EndpointHealthSnapshot: Sendable, Equatable, Hashable {
    let endpoint: APIEndpoint
    /// 基础连通：/api/health 可达且 HTTP < 500。
    let connectivityOK: Bool
    /// 业务可解析：业务探针（如 /api/works 非空）通过。
    let businessOK: Bool
    /// 测速耗时（秒）。有限且非负。
    let latency: TimeInterval
    let measuredAt: Date
    /// 结果失效期。严格晚于 measuredAt。
    let validUntil: Date
    let failure: EndpointFailureCategory

    /// 两层验证均通过且参考时间位于 `[measuredAt, validUntil)` 时可用。
    /// 显式传入参考时间，避免选择过期或来自未来的快照。
    func isUsable(at referenceDate: Date) -> Bool {
        connectivityOK && businessOK && failure == .none
            && referenceDate >= measuredAt
            && !isExpired(at: referenceDate)
    }

    /// 快照在指定参考时间是否已失效。纯函数，不读系统时钟。
    func isExpired(at referenceDate: Date) -> Bool {
        referenceDate >= validUntil
    }

    private init(
        endpoint: APIEndpoint,
        connectivityOK: Bool,
        businessOK: Bool,
        latency: TimeInterval,
        measuredAt: Date,
        validUntil: Date,
        failure: EndpointFailureCategory
    ) {
        self.endpoint = endpoint
        self.connectivityOK = connectivityOK
        self.businessOK = businessOK
        self.latency = latency
        self.measuredAt = measuredAt
        self.validUntil = validUntil
        self.failure = failure
    }

    /// 共享不变量：latency 有限且非负；validUntil 严格晚于 measuredAt。
    /// 不满足则工厂拒绝构造（返回 nil）。
    private static func satisfiesInvariants(
        latency: TimeInterval,
        measuredAt: Date,
        validUntil: Date
    ) -> Bool {
        guard latency.isFinite, latency >= 0 else { return false }
        guard validUntil > measuredAt else { return false }
        return true
    }
}

extension EndpointHealthSnapshot {
    /// 健康快照：两层验证均通过，无失败。
    ///
    /// 不变量违反（NaN/±infinity latency、validUntil ≤ measuredAt）时返回 nil。
    static func healthy(
        endpoint: APIEndpoint,
        latency: TimeInterval,
        measuredAt: Date,
        validUntil: Date
    ) -> EndpointHealthSnapshot? {
        guard satisfiesInvariants(latency: latency, measuredAt: measuredAt, validUntil: validUntil) else {
            return nil
        }
        return EndpointHealthSnapshot(
            endpoint: endpoint,
            connectivityOK: true,
            businessOK: true,
            latency: latency,
            measuredAt: measuredAt,
            validUntil: validUntil,
            failure: .none
        )
    }

    /// 构造基础连通探针失败的快照，两层验证均为失败。
    /// 保留具体健康故障类别；取消、鉴权失败及非法延迟或有效期返回 `nil`。
    static func connectionProbeFailure(
        endpoint: APIEndpoint,
        failure: EndpointFailureCategory,
        measuredAt: Date,
        validUntil: Date,
        latency: TimeInterval = 0
    ) -> EndpointHealthSnapshot? {
        guard failure.isEndpointHealthFailure,
              satisfiesInvariants(latency: latency, measuredAt: measuredAt, validUntil: validUntil) else {
            return nil
        }
        return EndpointHealthSnapshot(
            endpoint: endpoint,
            connectivityOK: false,
            businessOK: false,
            latency: latency,
            measuredAt: measuredAt,
            validUntil: validUntil,
            failure: failure
        )
    }

    /// 构造基础连通成功、业务探针失败的快照，保留具体健康故障类别。
    /// 取消、鉴权失败及非法延迟或有效期返回 `nil`。
    static func businessProbeFailure(
        endpoint: APIEndpoint,
        failure: EndpointFailureCategory,
        measuredAt: Date,
        validUntil: Date,
        latency: TimeInterval = 0
    ) -> EndpointHealthSnapshot? {
        guard failure.isEndpointHealthFailure,
              satisfiesInvariants(latency: latency, measuredAt: measuredAt, validUntil: validUntil) else {
            return nil
        }
        return EndpointHealthSnapshot(
            endpoint: endpoint,
            connectivityOK: true,
            businessOK: false,
            latency: latency,
            measuredAt: measuredAt,
            validUntil: validUntil,
            failure: failure
        )
    }
}
