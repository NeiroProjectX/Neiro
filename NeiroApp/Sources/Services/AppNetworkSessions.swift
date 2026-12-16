import CFNetwork
import Foundation

struct AppProxySettings: Equatable, Sendable {
    let mode: AppProxyMode
    let host: String
    let port: Int
    let username: String?
    let password: String?

    static func read(defaults: UserDefaults = .standard) throws -> AppProxySettings {
        let raw = defaults.string(forKey: "neiro.network.proxyMode") ?? AppProxyMode.direct.rawValue
        guard let mode = AppProxyMode(rawValue: raw) else { throw ConfigurationError.invalidMode }
        if mode == .direct { return AppProxySettings(mode: mode, host: "", port: 0, username: nil, password: nil) }
        let host = (defaults.string(forKey: "neiro.network.proxyHost") ?? "127.0.0.1")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let port = defaults.object(forKey: "neiro.network.proxyPort") as? Int ?? (mode == .http ? 7890 : 1080)
        var username: String?
        var password: String?
        if defaults.bool(forKey: "neiro.network.proxyAuthEnabled") {
            guard defaults.object(forKey: "neiro.network.proxyCredentialReady") as? Bool != false else {
                throw ConfigurationError.credentialsUnavailable
            }
            username = defaults.string(forKey: "neiro.network.proxyUsername") ?? ""
            do { password = try KeychainStore(service: "com.neiro.network.proxy", account: "password").readToken() }
            catch KeychainError.missing { throw ConfigurationError.credentialsUnavailable }
        }
        let settings = AppProxySettings(mode: mode, host: host, port: port, username: username, password: password)
        try settings.validate()
        return settings
    }

    func validate() throws {
        guard mode != .direct else { return }
        guard !host.isEmpty, host.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !host.contains("/"), !host.contains("@"), !host.contains("://"),
              (1...65535).contains(port) else { throw ConfigurationError.invalidAddress }
        var address = URLComponents()
        address.scheme = "http"
        address.host = host
        address.port = port
        guard address.url?.host != nil else { throw ConfigurationError.invalidAddress }
        if let username, username.isEmpty || password?.isEmpty != false {
            throw ConfigurationError.credentialsUnavailable
        }
    }

    func apply(to configuration: URLSessionConfiguration) throws {
        try validate()
        switch mode {
        case .direct: configuration.connectionProxyDictionary = nil
        case .http:
            configuration.connectionProxyDictionary = ["HTTPEnable": 1, "HTTPProxy": host, "HTTPPort": port,
                                                        "HTTPSEnable": 1, "HTTPSProxy": host, "HTTPSPort": port]
        case .socks5:
            var socks: [AnyHashable: Any] = [kCFStreamPropertySOCKSProxyHost: host,
                kCFStreamPropertySOCKSProxyPort: port, kCFStreamPropertySOCKSVersion: kCFStreamSocketSOCKSVersion5]
            if let username, let password {
                socks[kCFStreamPropertySOCKSUser] = username
                socks[kCFStreamPropertySOCKSPassword] = password
            }
            configuration.connectionProxyDictionary = [kCFStreamPropertySOCKSProxy: socks]
        }
    }

    func credential(for space: URLProtectionSpace, previousFailureCount: Int) -> URLCredential? {
        guard mode != .direct, space.isProxy(), previousFailureCount == 0,
              space.authenticationMethod != NSURLAuthenticationMethodServerTrust,
              space.host.caseInsensitiveCompare(host) == .orderedSame, space.port == port,
              let username, let password else { return nil }
        return URLCredential(user: username, password: password, persistence: .none)
    }

    enum ConfigurationError: LocalizedError {
        case invalidMode, invalidAddress, credentialsUnavailable
        var errorDescription: String? {
            switch self {
            case .invalidMode: return NeiroLocalization.string("代理模式无效。")
            case .invalidAddress: return NeiroLocalization.string("请输入有效的代理服务器和 1–65535 端口。")
            case .credentialsUnavailable: return NeiroLocalization.string("代理凭据不可用，请检查用户名和密码。")
            }
        }
    }
}

/// 纯离线模式下阻断所有非回环 HTTP/HTTPS 请求，放行 127.0.0.1 / localhost / ::1 本地播放。
final class PureOfflineBlockingURLProtocol: URLProtocol {
    static func isLoopbackHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    static func shouldBlock(_ request: URLRequest, isPureOffline: Bool = APIClient.isPureOfflineMode) -> Bool {
        guard isPureOffline else { return false }
        guard let url = request.url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return false
        }
        return !isLoopbackHost(url.host)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        shouldBlock(request)
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
}

/// 只管理应用创建的会话；注入的测试/专用会话保持原配置。
/// 设置变化后新请求换用新连接池，已有任务正常结束，不取消流式接收。
final class AppNetworkSessions: @unchecked Sendable {
    static let shared = AppNetworkSessions()
    static let defaultSession = AppNetworkSessions.shared.make(configuration: .default)
    private let lock = NSLock()
    private let settings: @Sendable () throws -> AppProxySettings
    private let isPureOffline: @Sendable () -> Bool
    private var entries: [ObjectIdentifier: Entry] = [:]
    private var authentication: [ObjectIdentifier: AuthenticationEntry] = [:]

    private final class AuthenticationEntry {
        weak var session: URLSession?
        let settings: AppProxySettings
        init(session: URLSession, settings: AppProxySettings) { self.session = session; self.settings = settings }
    }

    private final class Entry {
        weak var original: URLSession?
        let configuration: URLSessionConfiguration
        let delegate: URLSessionDelegate?
        var snapshot: AppProxySettings?
        var isPureOffline: Bool?
        var replacement: URLSession?
        var directPureOffline: Bool?
        var directReplacement: URLSession?
        init(session: URLSession, configuration: URLSessionConfiguration, delegate: URLSessionDelegate?) {
            original = session
            self.configuration = configuration
            self.delegate = delegate
        }
    }

    init(settings: @escaping @Sendable () throws -> AppProxySettings = { try AppProxySettings.read() },
         isPureOffline: @escaping @Sendable () -> Bool = { APIClient.isPureOfflineMode }) {
        self.settings = settings
        self.isPureOffline = isPureOffline
    }

    private static func applyPureOfflineProtocol(to configuration: URLSessionConfiguration) {
        var protocols = configuration.protocolClasses ?? []
        protocols.removeAll { $0 == PureOfflineBlockingURLProtocol.self }
        protocols.insert(PureOfflineBlockingURLProtocol.self, at: 0)
        configuration.protocolClasses = protocols
    }

    func make(configuration: URLSessionConfiguration, delegate: URLSessionDelegate? = nil) -> URLSession {
        let baseConfiguration = configuration.copy() as! URLSessionConfiguration
        let sessionConfiguration: URLSessionConfiguration
        if isPureOffline() {
            let offlineConfiguration = baseConfiguration.copy() as! URLSessionConfiguration
            Self.applyPureOfflineProtocol(to: offlineConfiguration)
            sessionConfiguration = offlineConfiguration
        } else {
            sessionConfiguration = baseConfiguration
        }
        let session = URLSession(configuration: sessionConfiguration, delegate: delegate, delegateQueue: nil)
        lock.withLock {
            entries[ObjectIdentifier(session)] = Entry(session: session, configuration: baseConfiguration, delegate: delegate)
        }
        return session
    }

    func current(_ session: URLSession, bypassProxy: Bool = false) throws -> URLSession {
        try lock.withLock {
            for key in Array(entries.keys) where entries[key]?.original == nil {
                let stale = entries.removeValue(forKey: key)
                stale?.replacement?.finishTasksAndInvalidate()
                stale?.directReplacement?.finishTasksAndInvalidate()
            }
            guard let entry = entries[ObjectIdentifier(session)], entry.original === session else { return session }
            authentication = authentication.filter { $0.value.session != nil }
            let offline = isPureOffline()
            if bypassProxy {
                if entry.directPureOffline == offline, let direct = entry.directReplacement {
                    return direct
                }
                let directSettings = AppProxySettings(mode: .direct, host: "", port: 0, username: nil, password: nil)
                let configuration = entry.configuration.copy() as! URLSessionConfiguration
                try directSettings.apply(to: configuration)
                if offline {
                    Self.applyPureOfflineProtocol(to: configuration)
                }
                let replacement = URLSession(
                    configuration: configuration,
                    delegate: entry.delegate,
                    delegateQueue: nil
                )
                entry.directReplacement?.finishTasksAndInvalidate()
                entry.directPureOffline = offline
                entry.directReplacement = replacement
                return replacement
            }
            let snapshot = offline
                ? AppProxySettings(mode: .direct, host: "", port: 0, username: nil, password: nil)
                : try settings()
            if entry.snapshot == snapshot, entry.isPureOffline == offline, let replacement = entry.replacement {
                return replacement
            }
            let configuration = entry.configuration.copy() as! URLSessionConfiguration
            try snapshot.apply(to: configuration)
            if offline {
                Self.applyPureOfflineProtocol(to: configuration)
            }
            let replacement = URLSession(configuration: configuration,
                delegate: entry.delegate ?? AppProxyAuthenticationDelegate(settings: snapshot), delegateQueue: nil)
            authentication[ObjectIdentifier(replacement)] = AuthenticationEntry(session: replacement, settings: snapshot)
            entry.replacement?.finishTasksAndInvalidate()
            entry.snapshot = snapshot
            entry.isPureOffline = offline
            entry.replacement = replacement
            return replacement
        }
    }

    internal func isManaged(_ session: URLSession) -> Bool {
        lock.withLock {
            guard let entry = entries[ObjectIdentifier(session)], entry.original === session else { return false }
            return true
        }
    }

    func invalidate(_ session: URLSession) {
        let removed = lock.withLock { entries.removeValue(forKey: ObjectIdentifier(session)) }
        removed?.replacement?.invalidateAndCancel()
        removed?.directReplacement?.invalidateAndCancel()
        session.invalidateAndCancel()
    }

    func proxySettings(for session: URLSession) -> AppProxySettings? {
        lock.withLock {
            guard let entry = authentication[ObjectIdentifier(session)], entry.session === session else { return nil }
            return entry.settings
        }
    }

}

enum AppProxyAuthentication {
    static func respond(session: URLSession, to challenge: URLAuthenticationChallenge,
                        settings: AppProxySettings? = nil,
                        completion: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.isProxy(),
              challenge.protectionSpace.authenticationMethod != NSURLAuthenticationMethodServerTrust else {
            completion(.performDefaultHandling, nil)
            return
        }
        guard let settings = settings ?? AppNetworkSessions.shared.proxySettings(for: session) else {
            completion(.performDefaultHandling, nil)
            return
        }
        if let credential = settings.credential(for: challenge.protectionSpace, previousFailureCount: challenge.previousFailureCount) {
            completion(.useCredential, credential)
        } else {
            completion(.cancelAuthenticationChallenge, nil)
        }
    }
}

private final class AppProxyAuthenticationDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let settings: AppProxySettings
    init(settings: AppProxySettings) { self.settings = settings }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        AppProxyAuthentication.respond(session: session, to: challenge, settings: settings, completion: completionHandler)
    }
}
