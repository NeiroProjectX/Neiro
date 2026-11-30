import XCTest
@testable import Neiro

/// 验证端点身份、序列化、请求分类与健康快照的边界。
/// 失败阶段与错误类别独立；取消和未授权不应计入健康故障。
final class EndpointRoutingModelsTests: XCTestCase {

    // MARK: - 测试辅助

    private var official: APIEndpoint { EndpointID.official.endpoint }
    private var mirror100: APIEndpoint { EndpointID.mirror100.endpoint }
    private var mirror200: APIEndpoint { EndpointID.mirror200.endpoint }
    private var mirror300: APIEndpoint { EndpointID.mirror300.endpoint }

    /// 自定义（非规范）端点，用于边界测试。
    private func customEndpoint(_ name: String, _ urlString: String,
                                _ kind: APIEndpoint.EndpointKind) throws -> APIEndpoint {
        APIEndpoint(baseURL: try XCTUnwrap(URL(string: urlString)),
                    displayName: name,
                    kind: kind)
    }

    private let measuredAt = Date(timeIntervalSince1970: 1_000)
    private let validUntil = Date(timeIntervalSince1970: 1_600)
    /// 有效窗口内的参考时间，用于 isUsable(at:)。
    private let inWindow = Date(timeIntervalSince1970: 1_200)

    // MARK: - APIEndpoint 身份语义（baseURL 为稳定身份）

    func testEndpointIdentityAndHost() {
        let e = official
        XCTAssertEqual(e.id, URL(string: "https://api.asmr.one"))
        XCTAssertEqual(e.host, "api.asmr.one")
        XCTAssertEqual(e.kind, .official)
    }

    func testEndpointEqualityByBaseURLIgnoresDisplayName() throws {
        // 相同 baseURL，不同 displayName → 相等（身份是 baseURL，展示名是元数据）
        let a = official
        let b = try customEndpoint("官方主站", "https://api.asmr.one", .official)
        XCTAssertEqual(a, b, "展示名变更不应破坏相等")
    }

    func testEndpointEqualityByBaseURLIgnoresKind() throws {
        // 相同 baseURL，不同 kind → 相等（kind 是分类元数据，不参与身份）
        let a = official
        let b = try customEndpoint("主站", "https://api.asmr.one", .mirror)
        XCTAssertEqual(a, b, "kind 变更不应破坏相等")
    }

    func testEndpointInequalityByBaseURL() throws {
        let a = official
        let d = mirror100
        XCTAssertNotEqual(a, d)
    }

    func testEndpointHashByBaseURLIgnoresDisplayName() throws {
        let a = official
        let b = try customEndpoint("其他名", "https://api.asmr.one", .official)
        XCTAssertEqual(a.hashValue, b.hashValue, "相同 baseURL 不同展示名须同 hash")
    }

    func testEndpointHashableInSetDedupByBaseURL() throws {
        // Set 按 baseURL 去重，展示名不同的同 baseURL 端点视为同一
        let a = official
        let b = try customEndpoint("别名", "https://api.asmr.one", .mirror)
        let set: Set<APIEndpoint> = [a, mirror100, mirror200, b]
        XCTAssertEqual(set.count, 3, "同 baseURL 不同展示名应去重")
    }

    // MARK: - id 与相等、哈希同源

    func testEndpointIDMatchesEqualityForTrailingSlash() throws {
        // 带尾斜杠与不带尾斜杠相等 → id 必须相同
        let withoutSlash = official
        let withSlash = try customEndpoint("主站", "https://api.asmr.one/", .official)
        XCTAssertEqual(withoutSlash, withSlash)
        XCTAssertEqual(withoutSlash.id, withSlash.id, "相等对象 id 必须相同")
    }

    func testEndpointIDMatchesEqualityForCaseInsensitiveSchemeHost() throws {
        // scheme/host 大小写差异 → 相等 → id 相同
        let lower = official
        let upper = try customEndpoint("主站", "HTTPS://API.ASMR.ONE", .official)
        XCTAssertEqual(lower, upper, "scheme/host 大小写不敏感")
        XCTAssertEqual(lower.id, upper.id)
    }

    func testEndpointIDMatchesEqualityForDefaultPort() throws {
        // 默认端口 443 可省略 → 相等 → id 相同
        let noPort = official
        let withDefaultPort = try customEndpoint("主站", "https://api.asmr.one:443", .official)
        XCTAssertEqual(noPort, withDefaultPort, "默认端口 443 可省略")
        XCTAssertEqual(noPort.id, withDefaultPort.id)
    }

    // MARK: - URLComponents 保守规范化

    func testEndpointNormalizationLowercasesOnlySchemeHost() throws {
        // scheme/host 小写，path 保留原大小写
        let e = try customEndpoint("自定义", "HTTPS://API.Example.COM/Path", .mirror)
        let s = e.normalizedBaseURLString
        XCTAssertTrue(s.hasPrefix("https://api.example.com"), "scheme/host 须小写")
        XCTAssertTrue(s.contains("/Path"), "path 保留原大小写")
    }

    func testEndpointNormalizationPreservesPathQueryCase() throws {
        // path/query 大小写保留，不被整体 lowercased
        let e = try customEndpoint("自定义", "https://api.example.com/Works?Sort=Desc", .mirror)
        let s = e.normalizedBaseURLString
        XCTAssertTrue(s.contains("/Works?Sort=Desc"), "path/query 大小写须保留")
        XCTAssertFalse(s.lowercased() == s, "不应被整体小写")
    }

    func testEndpointNormalizationRemovesDefaultPortHttp() throws {
        let e = try customEndpoint("自定义", "http://api.example.com:80/Items", .mirror)
        XCTAssertEqual(e.normalizedBaseURLString, "http://api.example.com/Items")
    }

    func testEndpointNormalizationRemovesDefaultPortHttps() throws {
        let e = try customEndpoint("自定义", "https://api.example.com:443/Items", .mirror)
        XCTAssertEqual(e.normalizedBaseURLString, "https://api.example.com/Items")
    }

    func testEndpointNormalizationKeepsNonDefaultPort() throws {
        let e = try customEndpoint("自定义", "https://api.example.com:8443/Items", .mirror)
        XCTAssertEqual(e.normalizedBaseURLString, "https://api.example.com:8443/Items")
    }

    func testEndpointNormalizationNonRootURLIdentityCaseSensitive() throws {
        // 非根 URL 身份策略明确：path 大小写敏感（HTTP 语义），/Works 与 /works 是不同身份
        let works = try customEndpoint("自定义", "https://api.example.com/Works", .mirror)
        let lowerWorks = try customEndpoint("自定义", "https://api.example.com/works", .mirror)
        XCTAssertNotEqual(works, lowerWorks, "path 大小写不同 → 不同身份")
        XCTAssertNotEqual(works.id, lowerWorks.id)
    }

    // MARK: - EndpointID（规范端点清单）

    func testEndpointIDCaseIterableCountIsFour() {
        XCTAssertEqual(EndpointID.allCases.count, 4)
        XCTAssertEqual(EndpointID.allCases, [.official, .mirror100, .mirror200, .mirror300])
    }

    func testEndpointIDRawValuesUniqueAndStable() {
        let rawValues = EndpointID.allCases.map { $0.rawValue }
        XCTAssertEqual(Set(rawValues).count, 4, "rawValue 须唯一")
        XCTAssertEqual(EndpointID.official.rawValue, "official")
        XCTAssertEqual(EndpointID.mirror100.rawValue, "mirror-100")
        XCTAssertEqual(EndpointID.mirror200.rawValue, "mirror-200")
        XCTAssertEqual(EndpointID.mirror300.rawValue, "mirror-300")
    }

    func testEndpointIDCanonicalURLs() {
        XCTAssertEqual(EndpointID.official.baseURL, URL(string: "https://api.asmr.one"))
        XCTAssertEqual(EndpointID.mirror100.baseURL, URL(string: "https://api.asmr-100.com"))
        XCTAssertEqual(EndpointID.mirror200.baseURL, URL(string: "https://api.asmr-200.com"))
        XCTAssertEqual(EndpointID.mirror300.baseURL, URL(string: "https://api.asmr-300.com"))
    }

    func testEndpointIDBaseURLsUnique() {
        let urls = EndpointID.allCases.map { $0.baseURL }
        XCTAssertEqual(Set(urls).count, 4, "规范 URL 须去重")
    }

    func testEndpointIDDisplayNames() {
        XCTAssertEqual(EndpointID.official.displayName, "主站")
        XCTAssertEqual(EndpointID.mirror100.displayName, "100")
        XCTAssertEqual(EndpointID.mirror200.displayName, "200")
        XCTAssertEqual(EndpointID.mirror300.displayName, "300")
    }

    func testEndpointIDKind() {
        XCTAssertEqual(EndpointID.official.kind, .official)
        XCTAssertEqual(EndpointID.mirror100.kind, .mirror)
        XCTAssertEqual(EndpointID.mirror200.kind, .mirror)
        XCTAssertEqual(EndpointID.mirror300.kind, .mirror)
    }

    func testEndpointIDEndpointResolvesAllFields() {
        let e = EndpointID.mirror200.endpoint
        XCTAssertEqual(e.baseURL, URL(string: "https://api.asmr-200.com"))
        XCTAssertEqual(e.displayName, "200")
        XCTAssertEqual(e.kind, .mirror)
    }

    func testEndpointIDAllEndpointsOrder() {
        let endpoints = EndpointID.allEndpoints
        XCTAssertEqual(endpoints.count, 4)
        XCTAssertEqual(endpoints[0].displayName, "主站")
        XCTAssertEqual(endpoints[1].displayName, "100")
        XCTAssertEqual(endpoints[2].displayName, "200")
        XCTAssertEqual(endpoints[3].displayName, "300")
    }

    func testEndpointIDLookupByCanonicalEndpoint() {
        XCTAssertEqual(EndpointID.id(for: official), .official)
        XCTAssertEqual(EndpointID.id(for: mirror100), .mirror100)
        XCTAssertEqual(EndpointID.id(for: mirror300), .mirror300)
    }

    func testEndpointIDLookupIgnoresDisplayNameChange() throws {
        // 反查按规范化 baseURL，展示名变更不应失败
        let changed = try customEndpoint("改了名", "https://api.asmr.one", .official)
        XCTAssertEqual(EndpointID.id(for: changed), .official)
    }

    func testEndpointIDLookupByTrailingSlashNormalized() throws {
        // 带尾斜杠的 baseURL 仍能反查（规范化去尾斜杠）
        let slashed = try customEndpoint("主站", "https://api.asmr.one/", .official)
        XCTAssertEqual(EndpointID.id(for: slashed), .official)
    }

    func testEndpointIDLookupReturnsNilForNonCanonical() throws {
        let custom = try customEndpoint("自建", "https://api.example.com", .mirror)
        XCTAssertNil(EndpointID.id(for: custom))
    }

    func testEndpointIDCodableRoundTrip() throws {
        for id in EndpointID.allCases {
            let encoded = try JSONEncoder().encode(id)
            let decoded = try JSONDecoder().decode(EndpointID.self, from: encoded)
            XCTAssertEqual(decoded, id)
        }
    }

    // MARK: - EndpointSelectionMode

    func testSelectionModeAuto() {
        let mode = EndpointSelectionMode.auto
        XCTAssertFalse(mode.isManual)
        XCTAssertTrue(mode.allowsAutomaticSwitch)
        XCTAssertNil(mode.pinnedEndpoint)
        XCTAssertNil(mode.pinnedEndpointID)
    }

    func testSelectionModeManual() {
        let mode = EndpointSelectionMode.manual(.mirror100)
        XCTAssertTrue(mode.isManual)
        XCTAssertFalse(mode.allowsAutomaticSwitch)
        XCTAssertEqual(mode.pinnedEndpoint, mirror100)
        XCTAssertEqual(mode.pinnedEndpointID, .mirror100)
    }

    func testSelectionModeEquality() {
        XCTAssertEqual(EndpointSelectionMode.auto, EndpointSelectionMode.auto)
        XCTAssertNotEqual(EndpointSelectionMode.auto, .manual(.official))
        XCTAssertEqual(EndpointSelectionMode.manual(.official),
                       EndpointSelectionMode.manual(.official))
        XCTAssertNotEqual(EndpointSelectionMode.manual(.official),
                          EndpointSelectionMode.manual(.mirror100))
    }

    // MARK: - EndpointSelectionMode 显式稳定 Codable

    func testSelectionModeAutoExactJSON() throws {
        let data = try JSONEncoder().encode(EndpointSelectionMode.auto)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(obj, ["mode": "auto"], "auto 须编码为 {\"mode\":\"auto\"}")
    }

    func testSelectionModeManualExactJSON() throws {
        let data = try JSONEncoder().encode(EndpointSelectionMode.manual(.mirror100))
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(obj, ["mode": "manual", "endpointID": "mirror-100"],
                       "manual 须编码为 {\"mode\":\"manual\",\"endpointID\":\"mirror-100\"}")
    }

    func testSelectionModeCodableRoundTrip() throws {
        let cases: [EndpointSelectionMode] = [
            .auto,
            .manual(.official),
            .manual(.mirror100),
            .manual(.mirror200),
            .manual(.mirror300)
        ]
        for mode in cases {
            let data = try JSONEncoder().encode(mode)
            let decoded = try JSONDecoder().decode(EndpointSelectionMode.self, from: data)
            XCTAssertEqual(decoded, mode)
            XCTAssertEqual(decoded.pinnedEndpointID, mode.pinnedEndpointID)
        }
    }

    func testSelectionModeUnknownModeThrows() throws {
        let json = try XCTUnwrap(#"{"mode":"future"}"#.data(using: .utf8))
        XCTAssertThrowsError(try JSONDecoder().decode(EndpointSelectionMode.self, from: json),
                             "未知 mode 须解码失败")
    }

    func testSelectionModeManualMissingEndpointIDThrows() throws {
        // manual 但缺 endpointID → 抛错
        let json = try XCTUnwrap(#"{"mode":"manual"}"#.data(using: .utf8))
        XCTAssertThrowsError(try JSONDecoder().decode(EndpointSelectionMode.self, from: json))
    }

    func testSelectionModeManualUnknownEndpointIDThrows() throws {
        // manual + 未知 endpointID → EndpointID 解码抛错
        let json = try XCTUnwrap(#"{"mode":"manual","endpointID":"mirror-400"}"#.data(using: .utf8))
        XCTAssertThrowsError(try JSONDecoder().decode(EndpointSelectionMode.self, from: json),
                             "未知 endpointID 须解码失败")
    }

    // MARK: - RequestCapability

    func testCapabilityReplayableAcrossMirrors() {
        XCTAssertTrue(RequestCapability.publicMetadataRead.isReplayableAcrossMirrors)
        XCTAssertTrue(RequestCapability.publicReadOnlyPost.isReplayableAcrossMirrors)
        XCTAssertTrue(RequestCapability.mediaRead.isReplayableAcrossMirrors)
        XCTAssertFalse(RequestCapability.accountRead.isReplayableAcrossMirrors)
        XCTAssertFalse(RequestCapability.accountMutation.isReplayableAcrossMirrors)
        XCTAssertFalse(RequestCapability.authentication.isReplayableAcrossMirrors)
    }

    func testCapabilityAllowsMirrorFallbackMatchesReplayable() {
        for cap in [RequestCapability.publicMetadataRead,
                    .publicReadOnlyPost,
                    .mediaRead] {
            XCTAssertTrue(cap.allowsMirrorFallback, "\(cap) 应允许 fallback")
        }
        for cap in [RequestCapability.accountRead, .accountMutation, .authentication] {
            XCTAssertFalse(cap.allowsMirrorFallback, "\(cap) 不应允许 fallback")
        }
        // 不变量：allowsMirrorFallback == isReplayableAcrossMirrors
        for cap in [RequestCapability.publicMetadataRead,
                    .publicReadOnlyPost,
                    .mediaRead,
                    .accountRead,
                    .accountMutation,
                    .authentication] {
            XCTAssertEqual(cap.allowsMirrorFallback, cap.isReplayableAcrossMirrors)
        }
    }

    func testCapabilityRequiresAuth() {
        XCTAssertFalse(RequestCapability.publicMetadataRead.requiresAuth)
        XCTAssertFalse(RequestCapability.publicReadOnlyPost.requiresAuth)
        XCTAssertFalse(RequestCapability.mediaRead.requiresAuth)
        XCTAssertTrue(RequestCapability.accountRead.requiresAuth)
        XCTAssertTrue(RequestCapability.accountMutation.requiresAuth)
        XCTAssertFalse(RequestCapability.authentication.requiresAuth)
    }

    func testCapabilityIsMutation() {
        XCTAssertFalse(RequestCapability.publicMetadataRead.isMutation)
        XCTAssertFalse(RequestCapability.publicReadOnlyPost.isMutation)
        XCTAssertFalse(RequestCapability.mediaRead.isMutation)
        XCTAssertFalse(RequestCapability.accountRead.isMutation)
        XCTAssertTrue(RequestCapability.accountMutation.isMutation)
        XCTAssertTrue(RequestCapability.authentication.isMutation)
    }

    func testCapabilityAuthenticationNotFallbackAndNotRequiresAuth() {
        let auth = RequestCapability.authentication
        XCTAssertFalse(auth.allowsMirrorFallback)
        XCTAssertFalse(auth.requiresAuth)
        XCTAssertTrue(auth.isMutation)
        XCTAssertNotEqual(auth, .accountMutation)
    }

    // MARK: - EndpointFailureCategory（HTTP 状态码映射）

    func testFailureFromHTTPStatus2xx() {
        XCTAssertEqual(EndpointFailureCategory(httpStatus: 200, businessValid: true), .none)
        XCTAssertEqual(EndpointFailureCategory(httpStatus: 204, businessValid: true), .none)
        XCTAssertEqual(EndpointFailureCategory(httpStatus: 200, businessValid: false), .business)
    }

    func testFailureFromHTTPStatusAuth() {
        XCTAssertEqual(EndpointFailureCategory(httpStatus: 401, businessValid: true), .unauthorized)
        XCTAssertEqual(EndpointFailureCategory(httpStatus: 403, businessValid: true), .unauthorized)
        XCTAssertFalse(EndpointFailureCategory.unauthorized.isEndpointHealthFailure)
    }

    func testFailureFromHTTPStatus4xx5xx() {
        XCTAssertEqual(EndpointFailureCategory(httpStatus: 404, businessValid: true), .clientError)
        XCTAssertEqual(EndpointFailureCategory(httpStatus: 429, businessValid: true), .clientError)
        XCTAssertEqual(EndpointFailureCategory(httpStatus: 500, businessValid: true), .serverError)
        XCTAssertEqual(EndpointFailureCategory(httpStatus: 503, businessValid: true), .serverError)
        XCTAssertTrue(EndpointFailureCategory.clientError.isEndpointHealthFailure)
        XCTAssertTrue(EndpointFailureCategory.serverError.isEndpointHealthFailure)
    }

    func testFailureFromHTTPStatusZeroOrNegative() {
        XCTAssertEqual(EndpointFailureCategory(httpStatus: 0, businessValid: false), .connectivity)
        XCTAssertEqual(EndpointFailureCategory(httpStatus: -1, businessValid: false), .connectivity)
        XCTAssertTrue(EndpointFailureCategory.connectivity.isEndpointHealthFailure)
    }

    // MARK: - 3xx 响应不归为连通故障

    func testFailureFromHTTPStatus3xxIsClientErrorNotConnectivity() {
        // 3xx 表示已收到 HTTP 响应，连通已成立，不应归 connectivity
        for code in [300, 301, 302, 304, 308] {
            XCTAssertEqual(EndpointFailureCategory(httpStatus: code, businessValid: true), .clientError,
                           "\(code) 应归 clientError 而非 connectivity")
        }
        XCTAssertTrue(EndpointFailureCategory.clientError.isEndpointHealthFailure)
        XCTAssertTrue(EndpointFailureCategory.clientError.isBusinessLayerFailure,
                      "clientError 属业务层，可经 businessProbeFailure 表达")
    }

    func testFailure3xxBusinessValidFalseStillClientError() {
        // 3xx + businessValid=false 仍归 clientError（3xx 不进入 2xx business 分支）
        XCTAssertEqual(EndpointFailureCategory(httpStatus: 301, businessValid: false), .clientError)
    }

    // MARK: - 1xx / >=600 非标准码（已收到 HTTP 响应，不归 connectivity）

    func testFailureFromHTTPStatus1xxIsUnexpectedHTTP() {
        // 1xx 信息响应：已收到 HTTP 响应，连通成立，归 unexpectedHTTP 而非 connectivity
        for code in [100, 101, 199] {
            XCTAssertEqual(EndpointFailureCategory(httpStatus: code, businessValid: true), .unexpectedHTTP,
                           "\(code) 应归 unexpectedHTTP 而非 connectivity")
        }
        XCTAssertTrue(EndpointFailureCategory.unexpectedHTTP.isEndpointHealthFailure)
        XCTAssertTrue(EndpointFailureCategory.unexpectedHTTP.isBusinessLayerFailure,
                      "unexpectedHTTP 属业务层，可经 businessProbeFailure 表达")
    }

    func testFailureFromHTTPStatus600PlusIsUnexpectedHTTP() {
        // >=600 非标准码：已收到 HTTP 响应，归 unexpectedHTTP 而非 connectivity
        for code in [600, 700, 999] {
            XCTAssertEqual(EndpointFailureCategory(httpStatus: code, businessValid: true), .unexpectedHTTP,
                           "\(code) 应归 unexpectedHTTP 而非 connectivity")
        }
    }

    func testFailureUnexpectedHTTPExpressibleViaBusinessFailure() throws {
        let s = try XCTUnwrap(EndpointHealthSnapshot.businessProbeFailure(
            endpoint: official, failure: .unexpectedHTTP, measuredAt: measuredAt, validUntil: validUntil
        ))
        XCTAssertTrue(s.connectivityOK, "unexpectedHTTP 连通已成立")
        XCTAssertFalse(s.businessOK)
        XCTAssertEqual(s.failure, .unexpectedHTTP)
        XCTAssertFalse(s.isUsable(at: inWindow))
    }

    // MARK: - EndpointFailureCategory（错误映射）

    func testFailureFromURLErrorTimeout() {
        XCTAssertEqual(EndpointFailureCategory(error: URLError(.timedOut)), .timeout)
    }

    func testFailureFromURLErrorCancelled() {
        XCTAssertEqual(EndpointFailureCategory(error: URLError(.cancelled)), .cancelled)
        XCTAssertFalse(EndpointFailureCategory.cancelled.isEndpointHealthFailure)
    }

    func testFailureFromURLErrorConnectivityVariants() {
        let codes: [URLError.Code] = [
            .notConnectedToInternet,
            .networkConnectionLost,
            .cannotConnectToHost,
            .cannotFindHost,
            .dnsLookupFailed
        ]
        for code in codes {
            XCTAssertEqual(EndpointFailureCategory(error: URLError(code)), .connectivity,
                           "\(code) 应映射到 connectivity")
        }
    }

    func testFailureFromNonURLErrorIsDecode() {
        struct DecodeDummy: Error {}
        XCTAssertEqual(EndpointFailureCategory(error: DecodeDummy()), .decode)
        XCTAssertTrue(EndpointFailureCategory.decode.isEndpointHealthFailure)
    }

    // MARK: - CancellationError（Swift async Task 取消）

    func testFailureFromCancellationErrorIsCancelled() {
        // Swift async Task 取消常抛 CancellationError（非 URLError），须识别为 cancelled 而非 decode
        XCTAssertEqual(EndpointFailureCategory(error: CancellationError()), .cancelled)
        XCTAssertFalse(EndpointFailureCategory.cancelled.isEndpointHealthFailure)
    }

    func testCancellationErrorRejectedByAllSnapshotFactories() {
        // cancelled 不被任何健康快照工厂接受
        let cancelled = EndpointFailureCategory(error: CancellationError())
        XCTAssertEqual(cancelled, .cancelled)
        XCTAssertNil(EndpointHealthSnapshot.connectionProbeFailure(
            endpoint: official, failure: cancelled, measuredAt: measuredAt, validUntil: validUntil))
        XCTAssertNil(EndpointHealthSnapshot.businessProbeFailure(
            endpoint: official, failure: cancelled, measuredAt: measuredAt, validUntil: validUntil))
    }

    func testFailureBusinessIsHealthFailure() {
        XCTAssertTrue(EndpointFailureCategory.business.isEndpointHealthFailure)
        XCTAssertFalse(EndpointFailureCategory.none.isEndpointHealthFailure)
    }

    // MARK: - EndpointFailureCategory 分层分类

    func testFailureConnectivityLayerClassification() {
        XCTAssertTrue(EndpointFailureCategory.connectivity.isConnectivityLayerFailure)
        XCTAssertTrue(EndpointFailureCategory.timeout.isConnectivityLayerFailure)
        XCTAssertFalse(EndpointFailureCategory.business.isConnectivityLayerFailure)
        XCTAssertFalse(EndpointFailureCategory.clientError.isConnectivityLayerFailure)
        XCTAssertFalse(EndpointFailureCategory.serverError.isConnectivityLayerFailure)
        XCTAssertFalse(EndpointFailureCategory.decode.isConnectivityLayerFailure)
        XCTAssertFalse(EndpointFailureCategory.cancelled.isConnectivityLayerFailure)
        XCTAssertFalse(EndpointFailureCategory.unauthorized.isConnectivityLayerFailure)
        XCTAssertFalse(EndpointFailureCategory.none.isConnectivityLayerFailure)
        XCTAssertFalse(EndpointFailureCategory.unexpectedHTTP.isConnectivityLayerFailure)
    }

    func testFailureBusinessLayerClassification() {
        XCTAssertTrue(EndpointFailureCategory.business.isBusinessLayerFailure)
        XCTAssertTrue(EndpointFailureCategory.clientError.isBusinessLayerFailure)
        XCTAssertTrue(EndpointFailureCategory.serverError.isBusinessLayerFailure)
        XCTAssertTrue(EndpointFailureCategory.decode.isBusinessLayerFailure)
        XCTAssertTrue(EndpointFailureCategory.unexpectedHTTP.isBusinessLayerFailure)
        XCTAssertFalse(EndpointFailureCategory.connectivity.isBusinessLayerFailure)
        XCTAssertFalse(EndpointFailureCategory.timeout.isBusinessLayerFailure)
        XCTAssertFalse(EndpointFailureCategory.cancelled.isBusinessLayerFailure)
        XCTAssertFalse(EndpointFailureCategory.unauthorized.isBusinessLayerFailure)
        XCTAssertFalse(EndpointFailureCategory.none.isBusinessLayerFailure)
    }

    // MARK: - EndpointHealthSnapshot healthy

    func testHealthSnapshotHealthyUsableInWindow() throws {
        let s = try XCTUnwrap(EndpointHealthSnapshot.healthy(
            endpoint: official, latency: 0.3, measuredAt: measuredAt, validUntil: validUntil
        ))
        XCTAssertTrue(s.isUsable(at: inWindow))
        XCTAssertTrue(s.connectivityOK)
        XCTAssertTrue(s.businessOK)
        XCTAssertEqual(s.failure, .none)
    }

    func testHealthSnapshotHealthyExpiredNotUsable() throws {
        let s = try XCTUnwrap(EndpointHealthSnapshot.healthy(
            endpoint: official, latency: 0.3, measuredAt: measuredAt, validUntil: validUntil
        ))
        XCTAssertFalse(s.isUsable(at: validUntil))
        XCTAssertFalse(s.isUsable(at: Date(timeIntervalSince1970: 9_999)))
    }

    func testHealthSnapshotExpiryBoundary() throws {
        let s = try XCTUnwrap(EndpointHealthSnapshot.healthy(
            endpoint: official, latency: 0.3, measuredAt: measuredAt, validUntil: validUntil
        ))
        XCTAssertFalse(s.isExpired(at: inWindow))
        XCTAssertTrue(s.isExpired(at: validUntil))
        XCTAssertTrue(s.isExpired(at: Date(timeIntervalSince1970: 9_999)))
    }

    // MARK: - 可用区间 [measuredAt, validUntil)

    func testHealthSnapshotUsableAtMeasuredAtBoundary() throws {
        // referenceDate == measuredAt → usable（区间包含起点）
        let s = try XCTUnwrap(EndpointHealthSnapshot.healthy(
            endpoint: official, latency: 0.3, measuredAt: measuredAt, validUntil: validUntil
        ))
        XCTAssertTrue(s.isUsable(at: measuredAt), "起点 measuredAt 应可用")
    }

    func testHealthSnapshotNotUsableBeforeMeasuredAt() throws {
        // 未来快照：referenceDate < measuredAt → 不可提前使用
        let s = try XCTUnwrap(EndpointHealthSnapshot.healthy(
            endpoint: official, latency: 0.3, measuredAt: measuredAt, validUntil: validUntil
        ))
        let before = Date(timeIntervalSince1970: 999)
        XCTAssertLessThan(before, measuredAt)
        XCTAssertFalse(s.isUsable(at: before), "未来快照不可提前使用")
    }

    func testHealthSnapshotNotUsableAtValidUntilBoundary() throws {
        // referenceDate == validUntil → 已失效（区间右开）
        let s = try XCTUnwrap(EndpointHealthSnapshot.healthy(
            endpoint: official, latency: 0.3, measuredAt: measuredAt, validUntil: validUntil
        ))
        XCTAssertFalse(s.isUsable(at: validUntil), "validUntil 边界不可用")
    }

    // MARK: - connectionProbeFailure（第一层探针失败，两层 false）

    func testConnectionProbeFailureForConnectivity() throws {
        let s = try XCTUnwrap(EndpointHealthSnapshot.connectionProbeFailure(
            endpoint: official, failure: .connectivity, measuredAt: measuredAt, validUntil: validUntil
        ))
        XCTAssertFalse(s.connectivityOK)
        XCTAssertFalse(s.businessOK)
        XCTAssertEqual(s.failure, .connectivity)
        XCTAssertFalse(s.isUsable(at: inWindow))
    }

    func testConnectionProbeFailureForTimeout() throws {
        let s = try XCTUnwrap(EndpointHealthSnapshot.connectionProbeFailure(
            endpoint: official, failure: .timeout, measuredAt: measuredAt, validUntil: validUntil, latency: 0.5
        ))
        XCTAssertFalse(s.connectivityOK)
        XCTAssertFalse(s.businessOK)
        XCTAssertEqual(s.failure, .timeout)
        XCTAssertEqual(s.latency, 0.5)
        XCTAssertFalse(s.isUsable(at: inWindow))
    }

    func testConnectionProbeFailureAcceptsAllHealthFailureCategories() throws {
        // 正交化：第一层探针也接受 HTTP/解码/业务类别（第一层 health 探针可能收到 HTTP 错误或解码失败）
        let accepted: [EndpointFailureCategory] = [
            .connectivity, .timeout, .clientError, .serverError, .decode, .business, .unexpectedHTTP
        ]
        for f in accepted {
            let s = try XCTUnwrap(EndpointHealthSnapshot.connectionProbeFailure(
                endpoint: official, failure: f, measuredAt: measuredAt, validUntil: validUntil
            ), "\(f) 应被 connectionProbeFailure 接受")
            XCTAssertFalse(s.connectivityOK, "\(f) 第一层失败 connectivityOK=false")
            XCTAssertFalse(s.businessOK)
            XCTAssertEqual(s.failure, f)
        }
    }

    func testConnectionProbeFailureRejectsNoneCancelledUnauthorized() {
        let rejected: [EndpointFailureCategory] = [.none, .cancelled, .unauthorized]
        for f in rejected {
            let s = EndpointHealthSnapshot.connectionProbeFailure(
                endpoint: official, failure: f, measuredAt: measuredAt, validUntil: validUntil
            )
            XCTAssertNil(s, "\(f) 不应被 connectionProbeFailure 接受")
        }
    }

    // MARK: - businessProbeFailure（第二层探针失败，connectivityOK=true）

    func testBusinessProbeFailureForBusiness() throws {
        let s = try XCTUnwrap(EndpointHealthSnapshot.businessProbeFailure(
            endpoint: official, failure: .business, measuredAt: measuredAt, validUntil: validUntil
        ))
        XCTAssertTrue(s.connectivityOK, "第二层失败时第一层已成功")
        XCTAssertFalse(s.businessOK)
        XCTAssertEqual(s.failure, .business)
        XCTAssertFalse(s.isUsable(at: inWindow))
    }

    func testBusinessProbeFailureForServerError() throws {
        let s = try XCTUnwrap(EndpointHealthSnapshot.businessProbeFailure(
            endpoint: mirror200, failure: .serverError, measuredAt: measuredAt, validUntil: validUntil
        ))
        XCTAssertTrue(s.connectivityOK)
        XCTAssertFalse(s.businessOK)
        XCTAssertEqual(s.failure, .serverError)
    }

    // 正交性核心：第二层探针可发生连通类故障（timeout/connectivity），但仍 connectivityOK=true

    func testBusinessProbeFailureForTimeoutKeepsConnectivityOK() throws {
        // 第一层 health 已成功，第二层 works 探针超时：
        // connectivityOK=true（第一层已成功）、businessOK=false、failure=.timeout
        let s = try XCTUnwrap(EndpointHealthSnapshot.businessProbeFailure(
            endpoint: official, failure: .timeout, measuredAt: measuredAt, validUntil: validUntil, latency: 0.8
        ))
        XCTAssertTrue(s.connectivityOK, "第一层已成功，第二层 timeout 不应回退 connectivityOK")
        XCTAssertFalse(s.businessOK)
        XCTAssertEqual(s.failure, .timeout)
        XCTAssertEqual(s.latency, 0.8)
        XCTAssertFalse(s.isUsable(at: inWindow))
    }

    func testBusinessProbeFailureForConnectivityKeepsConnectivityOK() throws {
        // 第一层 health 已成功，第二层 works 探针断连：
        // connectivityOK=true、businessOK=false、failure=.connectivity
        let s = try XCTUnwrap(EndpointHealthSnapshot.businessProbeFailure(
            endpoint: mirror100, failure: .connectivity, measuredAt: measuredAt, validUntil: validUntil
        ))
        XCTAssertTrue(s.connectivityOK, "第一层已成功，第二层 connectivity 不应回退 connectivityOK")
        XCTAssertFalse(s.businessOK)
        XCTAssertEqual(s.failure, .connectivity)
    }

    func testBusinessProbeFailureAcceptsAllHealthFailureCategories() throws {
        // 正交化：第二层探针接受所有健康故障类别
        let accepted: [EndpointFailureCategory] = [
            .connectivity, .timeout, .clientError, .serverError, .decode, .business, .unexpectedHTTP
        ]
        for f in accepted {
            let s = try XCTUnwrap(EndpointHealthSnapshot.businessProbeFailure(
                endpoint: official, failure: f, measuredAt: measuredAt, validUntil: validUntil
            ), "\(f) 应被 businessProbeFailure 接受")
            XCTAssertTrue(s.connectivityOK, "\(f) 第二层失败 connectivityOK=true")
            XCTAssertFalse(s.businessOK)
            XCTAssertEqual(s.failure, f)
        }
    }

    func testBusinessProbeFailureRejectsNoneCancelledUnauthorized() {
        let rejected: [EndpointFailureCategory] = [.none, .cancelled, .unauthorized]
        for f in rejected {
            let s = EndpointHealthSnapshot.businessProbeFailure(
                endpoint: official, failure: f, measuredAt: measuredAt, validUntil: validUntil
            )
            XCTAssertNil(s, "\(f) 不应被 businessProbeFailure 接受")
        }
    }

    // MARK: - 正交性：同类别在两层工厂的 connectivityOK 差异

    func testOrthogonalitySameFailureCategoryDifferentStage() throws {
        // 同一 failure 类别在 connectionProbeFailure 与 businessProbeFailure 下，
        // 唯一差异是 connectivityOK（阶段决定），failure 类别独立保留
        for f in [EndpointFailureCategory.timeout, .connectivity, .serverError, .decode] {
            let first = try XCTUnwrap(EndpointHealthSnapshot.connectionProbeFailure(
                endpoint: official, failure: f, measuredAt: measuredAt, validUntil: validUntil
            ))
            let second = try XCTUnwrap(EndpointHealthSnapshot.businessProbeFailure(
                endpoint: official, failure: f, measuredAt: measuredAt, validUntil: validUntil
            ))
            XCTAssertFalse(first.connectivityOK, "\(f) 第一层 connectivityOK=false")
            XCTAssertTrue(second.connectivityOK, "\(f) 第二层 connectivityOK=true")
            XCTAssertEqual(first.failure, second.failure, "\(f) 两层 failure 相同")
            XCTAssertEqual(first.businessOK, second.businessOK, "\(f) 两层 businessOK 相同（均 false）")
        }
    }

    // MARK: - cancelled / unauthorized / none 不生成端点健康故障

    func testCancelledUnauthorizedNoneProduceNoHealthSnapshot() {
        // cancelled / unauthorized / none 不是端点健康故障：两个探针失败工厂都不接受
        for f in [EndpointFailureCategory.cancelled, .unauthorized, .none] {
            XCTAssertNil(EndpointHealthSnapshot.connectionProbeFailure(
                endpoint: official, failure: f, measuredAt: measuredAt, validUntil: validUntil),
                "\(f) 不应由 connectionProbeFailure 生成健康快照")
            XCTAssertNil(EndpointHealthSnapshot.businessProbeFailure(
                endpoint: official, failure: f, measuredAt: measuredAt, validUntil: validUntil),
                "\(f) 不应由 businessProbeFailure 生成健康快照")
        }
    }

    // MARK: - 不变量：NaN / ±infinity latency / validUntil ≤ measuredAt

    func testHealthSnapshotRejectsNaNLatency() {
        let s = EndpointHealthSnapshot.healthy(
            endpoint: official, latency: .nan, measuredAt: measuredAt, validUntil: validUntil
        )
        XCTAssertNil(s, "NaN latency 须拒绝")
    }

    func testHealthSnapshotRejectsInfinityLatency() {
        let s = EndpointHealthSnapshot.healthy(
            endpoint: official, latency: .infinity, measuredAt: measuredAt, validUntil: validUntil
        )
        XCTAssertNil(s, "+infinity latency 须拒绝")
    }

    func testHealthSnapshotRejectsNegativeInfinityLatency() {
        let s = EndpointHealthSnapshot.healthy(
            endpoint: official, latency: -.infinity, measuredAt: measuredAt, validUntil: validUntil
        )
        XCTAssertNil(s, "-infinity latency 须拒绝")
    }

    func testHealthSnapshotRejectsValidUntilEqualsMeasuredAt() {
        // validUntil 必须严格晚于 measuredAt
        let s = EndpointHealthSnapshot.healthy(
            endpoint: official, latency: 0.3, measuredAt: measuredAt, validUntil: measuredAt
        )
        XCTAssertNil(s, "validUntil == measuredAt 须拒绝")
    }

    func testHealthSnapshotRejectsValidUntilBeforeMeasuredAt() {
        let s = EndpointHealthSnapshot.healthy(
            endpoint: official, latency: 0.3,
            measuredAt: Date(timeIntervalSince1970: 2_000),
            validUntil: Date(timeIntervalSince1970: 1_500)
        )
        XCTAssertNil(s, "validUntil < measuredAt 须拒绝")
    }

    func testConnectionProbeFailureRejectsNaNAndBadValidity() {
        XCTAssertNil(EndpointHealthSnapshot.connectionProbeFailure(
            endpoint: official, failure: .timeout, measuredAt: measuredAt, validUntil: validUntil,
            latency: .nan))
        XCTAssertNil(EndpointHealthSnapshot.connectionProbeFailure(
            endpoint: official, failure: .timeout, measuredAt: measuredAt, validUntil: measuredAt))
    }

    func testBusinessProbeFailureRejectsNaNAndBadValidity() {
        XCTAssertNil(EndpointHealthSnapshot.businessProbeFailure(
            endpoint: official, failure: .decode, measuredAt: measuredAt, validUntil: validUntil,
            latency: .infinity))
        XCTAssertNil(EndpointHealthSnapshot.businessProbeFailure(
            endpoint: official, failure: .decode,
            measuredAt: Date(timeIntervalSince1970: 2_000),
            validUntil: Date(timeIntervalSince1970: 1_500)))
    }

    // MARK: - 相等

    func testHealthSnapshotEquality() throws {
        let a = try XCTUnwrap(EndpointHealthSnapshot.healthy(
            endpoint: official, latency: 0.3, measuredAt: measuredAt, validUntil: validUntil
        ))
        let b = try XCTUnwrap(EndpointHealthSnapshot.healthy(
            endpoint: official, latency: 0.3, measuredAt: measuredAt, validUntil: validUntil
        ))
        XCTAssertEqual(a, b)

        let c = try XCTUnwrap(EndpointHealthSnapshot.healthy(
            endpoint: official, latency: 0.31, measuredAt: measuredAt, validUntil: validUntil
        ))
        XCTAssertNotEqual(a, c)
    }
}
