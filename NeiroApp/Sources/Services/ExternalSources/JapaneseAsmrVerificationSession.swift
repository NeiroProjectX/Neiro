import Foundation
import WebKit

/// 单站可见验证与 HTML 请求共用临时存储；不读取浏览器、主站或 URLSession 的 Cookie。
@MainActor
final class JapaneseAsmrVerificationSession {
    static let shared = JapaneseAsmrVerificationSession()
    let dataStore = WKWebsiteDataStore.nonPersistent()
    private var browserUserAgent: String?

    func request(for url: URL) async throws -> URLRequest {
        var request = try Self.anonymousRequest(for: url)
        guard let browserUserAgent else { return request }
        let cookies = await clearanceCookies(for: url)
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(HTTPCookie.requestHeaderFields(with: cookies)["Cookie"], forHTTPHeaderField: "Cookie")
        return request
    }

    /// 浏览器加载前读取真实 UA，避免验证 Cookie 被另一种浏览器身份使用。
    func setBrowserUserAgent(_ userAgent: String) throws {
        guard !userAgent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              userAgent.utf8.allSatisfy({ (0x20...0x7e).contains($0) }) else {
            throw ExternalSourceError.invalidResponse
        }
        browserUserAgent = userAgent
    }

    nonisolated static func isSourceURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return components.scheme?.lowercased() == "https"
            && components.host?.lowercased() == "japaneseasmr.com"
            && (components.port == nil || components.port == 443)
            && components.user == nil && components.password == nil
    }

    nonisolated static func anonymousRequest(for url: URL) throws -> URLRequest {
        guard isSourceURL(url) else { throw ExternalSourceError.invalidResponse }
        var request = try ExternalSourceRequestFactory.makeGET(url, accept: "text/html")
        request.httpShouldHandleCookies = false
        return request
    }

    nonisolated static func isSamePage(_ sourceURL: URL, _ targetURL: URL) -> Bool {
        guard isSourceURL(sourceURL), isSourceURL(targetURL),
              let source = URLComponents(url: sourceURL, resolvingAgainstBaseURL: false),
              let target = URLComponents(url: targetURL, resolvingAgainstBaseURL: false) else { return false }
        let sourcePath = source.percentEncodedPath.isEmpty ? "/" : source.percentEncodedPath
        let targetPath = target.percentEncodedPath.isEmpty ? "/" : target.percentEncodedPath
        return sourcePath == targetPath && source.queryItems == target.queryItems
    }

    nonisolated static func permittedClearanceCookies(_ cookies: [HTTPCookie], for url: URL,
                                                       now: Date = Date()) -> [HTTPCookie] {
        guard isSourceURL(url), let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return []
        }
        let requestPath = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        return cookies.filter { cookie in
            let domain = cookie.domain.lowercased()
            guard cookie.name == "cf_clearance", cookie.isSecure,
                  domain == "japaneseasmr.com" || domain == ".japaneseasmr.com",
                  cookie.expiresDate.map({ $0 > now }) ?? true,
                  cookie.portList.map({ $0.isEmpty || $0.contains { $0.intValue == 443 } }) ?? true,
                  cookie.path.hasPrefix("/"), !cookie.value.isEmpty,
                  cookie.value.utf8.allSatisfy({ (0x21...0x7e).contains($0) && ![0x22, 0x2c, 0x3b, 0x5c].contains($0) }) else {
                return false
            }
            return requestPath == cookie.path || (requestPath.hasPrefix(cookie.path)
                && (cookie.path.hasSuffix("/") || requestPath.dropFirst(cookie.path.count).hasPrefix("/")))
        }.sorted { $0.path.count > $1.path.count }
    }

    private func clearanceCookies(for url: URL) async -> [HTTPCookie] {
        guard Self.isSourceURL(url) else { return [] }
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            dataStore.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
        return Self.permittedClearanceCookies(cookies, for: url)
    }
}

/// 与 Provider 原有页面身份约束一致，但在发送重定向请求前拒绝越界。
final class JapaneseAsmrHTMLRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        AppProxyAuthentication.respond(session: session, to: challenge, completion: completionHandler)
    }


    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(Self.resolve(original: task.originalRequest, proposed: request))
    }

    static func resolve(original: URLRequest?, proposed: URLRequest) -> URLRequest? {
        guard let original, let sourceURL = original.url, let targetURL = proposed.url,
              JapaneseAsmrVerificationSession.isSamePage(sourceURL, targetURL) else { return nil }
        var redirected = proposed
        redirected.httpShouldHandleCookies = false
        redirected.setValue(original.value(forHTTPHeaderField: "Cookie"), forHTTPHeaderField: "Cookie")
        redirected.setValue(original.value(forHTTPHeaderField: "User-Agent"), forHTTPHeaderField: "User-Agent")
        redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        redirected.setValue(nil, forHTTPHeaderField: "Proxy-Authorization")
        return redirected
    }
}

/// Detects the Cloudflare interstitial that requires an in-app browser session.
enum CloudflareBrowserChallenge {
    static func isRequired(response: URLResponse, html: String? = nil) -> Bool {
        if ExternalHTTPValidator.header(response, name: "cf-mitigated")?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "challenge" { return true }
        guard let html else { return false }
        return html.range(of: #"<title\b[^>]*>\s*Just a moment\.{0,3}\s*</title\s*>"#,
                          options: [.regularExpression, .caseInsensitive]) != nil
            && html.contains("/cdn-cgi/challenge-platform/")
            && html.range(of: #"window\._cf_chl_opt\s*="#, options: .regularExpression) != nil
    }
}
