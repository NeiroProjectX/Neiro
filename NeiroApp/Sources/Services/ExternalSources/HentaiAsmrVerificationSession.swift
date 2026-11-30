import Foundation
import WebKit

/// HentaiASMR 的站内验证会话，只保存本次运行期间的验证 Cookie。
@MainActor
final class HentaiAsmrVerificationSession {
    static let shared = HentaiAsmrVerificationSession()

    let dataStore = WKWebsiteDataStore.nonPersistent()
    private var browserUserAgent: String?

    func request(for url: URL, method: String = "GET", accept: String? = nil) async throws -> URLRequest {
        var request = try Self.anonymousRequest(for: url, method: method, accept: accept)
        request.httpShouldHandleCookies = false
        guard let browserUserAgent else { return request }
        let cookies = await clearanceCookies(for: url)
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(HTTPCookie.requestHeaderFields(with: cookies)["Cookie"],
                         forHTTPHeaderField: "Cookie")
        return request
    }

    func setBrowserUserAgent(_ userAgent: String) throws {
        guard !userAgent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              userAgent.utf8.allSatisfy({ (0x20...0x7e).contains($0) }) else {
            throw ExternalSourceError.invalidResponse
        }
        browserUserAgent = userAgent
    }

    nonisolated static func isSourceURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              components.port == nil || components.port == 443 else { return false }
        return ["hentaiasmr.moe", "cdn.hentaiasmr.moe"].contains(components.host?.lowercased())
    }

    nonisolated static func anonymousRequest(for url: URL, method: String = "GET",
                                             accept: String? = nil) throws -> URLRequest {
        guard isSourceURL(url) else { throw ExternalSourceError.invalidResponse }
        switch method.uppercased() {
        case "GET":
            return try ExternalSourceRequestFactory.makeGET(url, accept: accept)
        case "HEAD":
            return try ExternalSourceRequestFactory.makeHEAD(url)
        default:
            throw ExternalSourceError.invalidResponse
        }
    }

    nonisolated static func permittedClearanceCookies(_ cookies: [HTTPCookie], for url: URL,
                                                       now: Date = Date()) -> [HTTPCookie] {
        guard isSourceURL(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let requestHost = components.host?.lowercased() else {
            return []
        }
        let requestPath = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        return cookies.filter { cookie in
            let domain = cookie.domain.lowercased()
            // RFC 6265: host-only cookies match only their exact host; leading-dot cookies match subdomains.
            let domainMatches: Bool
            if domain == ".hentaiasmr.moe" {
                domainMatches = requestHost == "hentaiasmr.moe" || requestHost.hasSuffix(".hentaiasmr.moe")
            } else if domain == "hentaiasmr.moe" || domain == "cdn.hentaiasmr.moe" {
                domainMatches = requestHost == domain
            } else {
                domainMatches = false
            }
            guard cookie.name == "cf_clearance", cookie.isSecure,
                  domainMatches,
                  cookie.expiresDate.map({ $0 > now }) ?? true,
                  cookie.portList.map({ $0.isEmpty || $0.contains { $0.intValue == 443 } }) ?? true,
                  cookie.path.hasPrefix("/"), !cookie.value.isEmpty,
                  cookie.value.utf8.allSatisfy({ (0x21...0x7e).contains($0)
                      && ![0x22, 0x2c, 0x3b, 0x5c].contains($0) }) else {
                return false
            }
            return requestPath == cookie.path || (requestPath.hasPrefix(cookie.path)
                && (cookie.path.hasSuffix("/")
                    || requestPath.dropFirst(cookie.path.count).hasPrefix("/")))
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

/// 拦截重定向前的协议降级与跨主机跳转，并剥离 Cookie 与认证请求头。
final class HentaiAsmrRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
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
              HentaiAsmrVerificationSession.isSourceURL(sourceURL),
              HentaiAsmrVerificationSession.isSourceURL(targetURL),
              sourceURL.host?.lowercased() == targetURL.host?.lowercased() else {
            return nil
        }
        var redirected = proposed
        redirected.httpShouldHandleCookies = false
        redirected.setValue(nil, forHTTPHeaderField: "Cookie")
        redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        redirected.setValue(nil, forHTTPHeaderField: "Proxy-Authorization")
        redirected.setValue(original.value(forHTTPHeaderField: "User-Agent"), forHTTPHeaderField: "User-Agent")
        return redirected
    }
}
