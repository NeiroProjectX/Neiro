import Foundation

// MARK: - 外部请求工厂

/// 统一构造外部音源请求：仅 HTTPS、固定超时、中性浏览器 UA。
/// 构造隔离网络请求，不注入主站凭据与外站 Cookie。
enum ExternalSourceRequestFactory {
    /// 中性桌面浏览器 UA；实测简化 UA 曾被站点的防护拒绝。
    static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    static let requestTimeout: TimeInterval = 15
    static let resourceTimeout: TimeInterval = 30

    /// 媒体请求与解析请求共用的会话；禁用 Cookie 与凭据缓存，避免跨源泄漏。
    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout

        return AppNetworkSessions.shared.make(configuration: configuration)
    }

    /// 构造 GET 请求；非 HTTPS 直接抛错，不做协议降级。
    static func makeGET(_ url: URL, accept: String? = nil) throws -> URLRequest {
        try makeRequest(url, method: "GET", accept: accept)
    }

    /// 构造 POST 请求，用于 AList 的 `fs/*` 接口。
    static func makePOST(_ url: URL, body: Data, accept: String? = nil) throws -> URLRequest {
        var request = try makeRequest(url, method: "POST", accept: accept)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    /// 构造仅探测存在性的 HEAD 请求。
    static func makeHEAD(_ url: URL) throws -> URLRequest {
        try makeRequest(url, method: "HEAD", accept: nil)
    }

    private static func makeRequest(_ url: URL, method: String, accept: String?) throws -> URLRequest {
        guard url.scheme?.lowercased() == "https" else {
            throw ExternalSourceError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if let accept {
            request.setValue(accept, forHTTPHeaderField: "Accept")
        }
        return request
    }
}

// MARK: - 响应校验

/// 外部响应校验：状态分类、内容类型前缀与响应体大小上限。
enum ExternalHTTPValidator {
    /// HTML 与 JSON 响应的字节上限，超出即视为异常内容。
    static let maximumBodyBytes = 2 * 1024 * 1024

    static func header(_ response: URLResponse, name: String) -> String? {
        (response as? HTTPURLResponse)?.value(forHTTPHeaderField: name)
    }

    static func statusCode(_ response: URLResponse) -> Int? {
        (response as? HTTPURLResponse)?.statusCode
    }

    /// 校验状态码与内容类型；403/429/503 归为防护拦截，不安排自动重试。
    static func validate(_ response: URLResponse, expectedContentTypePrefix: String? = nil) throws {
        guard let http = response as? HTTPURLResponse else {
            throw ExternalSourceError.invalidResponse
        }
        switch http.statusCode {
        case 200..<300:
            break
        case 401, 403, 429, 503:
            throw ExternalSourceError.blockedByProtection
        case 404:
            throw ExternalSourceError.workNotFound
        default:
            throw ExternalSourceError.remoteApplicationError(code: http.statusCode, message: "")
        }

        guard let expectedContentTypePrefix else { return }
        let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        guard contentType.hasPrefix(expectedContentTypePrefix.lowercased()) else {
            // 部分站点对缺失文件返回 HTML 错误页，需与真实成功响应区分。
            throw ExternalSourceError.invalidResponse
        }
    }

    /// 校验响应体大小，防止超大页面拖垮解析。
    static func validateBodySize(_ data: Data) throws {
        guard data.count <= maximumBodyBytes else {
            throw ExternalSourceError.invalidResponse
        }
    }

    /// 解码 UTF-8 文本响应；过大或非法编码统一归为无效响应。
    static func decodeText(_ data: Data) throws -> String {
        try validateBodySize(data)
        guard let text = String(data: data, encoding: .utf8) else {
            throw ExternalSourceError.invalidResponse
        }
        return text
    }
}
