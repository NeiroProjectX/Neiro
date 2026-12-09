import Foundation
import WebKit

/// HentaiASMR 的站内验证会话；生产单例持久化隔离 Cookie/UA 并复用同指纹 WebKit 请求通道，测试实例保持内存隔离。
@MainActor
final class HentaiAsmrVerificationSession {
    static let shared = HentaiAsmrVerificationSession(
        persistentIdentifier: UUID(uuidString: "A6E7B9C1-4D2E-4F8A-9B3C-1E5D7F8A9C01")!,
        userDefaults: .standard,
        userAgentKey: "neiro.verification.hentaiasmr.ua"
    )

    let dataStore: WKWebsiteDataStore
    private let usesPersistentStore: Bool
    private let userDefaults: UserDefaults?
    private let userAgentKey: String?
    private var browserUserAgent: String?
    /// 默认优先走原生 URLSession（零进程与 Base64 开销）；仅当 CF 因 TLS 指纹拦截时升级至站内 WebKit。
    private var prefersOriginWebKitClient = false
    private lazy var originClient = VerifiedOriginWebKitClient(
        originURL: URL(string: "https://hentaiasmr.moe/")!,
        dataStore: dataStore,
        samePageCheck: { _, target in HentaiAsmrVerificationSession.isSourceURL(target) }
    )

    init(persistentIdentifier: UUID? = nil,
         userDefaults: UserDefaults? = nil,
         userAgentKey: String? = nil) {
        if let persistentIdentifier {
            self.dataStore = WKWebsiteDataStore(forIdentifier: persistentIdentifier)
            self.usesPersistentStore = true
        } else {
            self.dataStore = .nonPersistent()
            self.usesPersistentStore = false
        }
        self.userDefaults = userDefaults
        self.userAgentKey = userAgentKey
        if let userDefaults, let userAgentKey,
           let saved = userDefaults.string(forKey: userAgentKey),
           Self.isValidUserAgent(saved) {
            self.browserUserAgent = saved
        }
    }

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
        guard Self.isValidUserAgent(userAgent) else {
            throw ExternalSourceError.invalidResponse
        }
        browserUserAgent = userAgent
        prefersOriginWebKitClient = false
        originClient.resetHostWebView()
        if let userDefaults, let userAgentKey {
            userDefaults.set(userAgent, forKey: userAgentKey)
        }
    }

    func invalidateWebKitFallback() {
        prefersOriginWebKitClient = false
        originClient.resetHostWebView()
    }

    func hasValidClearanceCookie(for url: URL) async -> Bool {
        !(await clearanceCookies(for: url)).isEmpty
    }

    func performOriginGETIfPreferred(url: URL, accept: String? = nil) async throws -> (Data, URLResponse)? {
        guard prefersOriginWebKitClient else { return nil }
        return try await performOriginGETIfVerified(url: url, accept: accept)
    }

    func performWebKitFallbackIfVerified(url: URL, accept: String? = nil) async throws -> (Data, URLResponse)? {
        guard let result = try await performOriginGETIfVerified(url: url, accept: accept) else {
            return nil
        }
        prefersOriginWebKitClient = true
        return result
    }

    func performOriginGETIfVerified(url: URL, accept: String? = nil) async throws -> (Data, URLResponse)? {
        guard usesPersistentStore,
              url.host?.lowercased() == "hentaiasmr.moe",
              browserUserAgent != nil,
              await hasValidClearanceCookie(for: url) else {
            return nil
        }
        return try await originClient.fetchGET(url: url, accept: accept)
    }

    private nonisolated static func isValidUserAgent(_ userAgent: String) -> Bool {
        !userAgent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && userAgent.utf8.allSatisfy { (0x20...0x7e).contains($0) }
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
