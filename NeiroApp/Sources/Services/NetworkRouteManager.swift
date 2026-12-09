import CFNetwork
import Foundation
import Observation
import Security

/// 代理连接模式
enum AppProxyMode: String, CaseIterable, Sendable {
    case direct = "direct"
    case http = "http"
    case socks5 = "socks5"

    var displayName: String {
        switch self {
        case .direct: return NeiroLocalization.string("直连")
        case .http: return "HTTP"
        case .socks5: return "SOCKS5"
        }
    }
}

/// 全局网络路由与代理协调器
@Observable
@MainActor
final class NetworkRouteManager {
    static let shared = NetworkRouteManager()

    private static let proxyModeKey = "neiro.network.proxyMode"
    private static let proxyHostKey = "neiro.network.proxyHost"
    private static let proxyPortKey = "neiro.network.proxyPort"
    private static let proxyAuthKey = "neiro.network.proxyAuthEnabled"
    private static let proxyUserKey = "neiro.network.proxyUsername"

    var proxyMode: AppProxyMode {
        didSet { UserDefaults.standard.set(proxyMode.rawValue, forKey: Self.proxyModeKey) }
    }

    var proxyHost: String {
        didSet { UserDefaults.standard.set(proxyHost, forKey: Self.proxyHostKey) }
    }

    var proxyPort: Int {
        didSet { UserDefaults.standard.set(proxyPort, forKey: Self.proxyPortKey) }
    }

    var isProxyAuthEnabled: Bool {
        didSet { UserDefaults.standard.set(isProxyAuthEnabled, forKey: Self.proxyAuthKey) }
    }

    var proxyUsername: String {
        didSet { UserDefaults.standard.set(proxyUsername, forKey: Self.proxyUserKey) }
    }

    private let proxyKeychain = KeychainStore(service: "com.neiro.network.proxy", account: "password")

    var credentialIssue: String?
    var proxyPassword: String {
        didSet {
            UserDefaults.standard.set(false, forKey: "neiro.network.proxyCredentialReady")
            do {
                if proxyPassword.isEmpty { try proxyKeychain.deleteToken() }
                else { try proxyKeychain.saveToken(proxyPassword) }
                UserDefaults.standard.set(true, forKey: "neiro.network.proxyCredentialReady")
                credentialIssue = nil
            } catch {
                credentialIssue = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
            }
        }
    }

    var configurationIssue: String? {
        // 绑定实际表单状态，确保配置错误随编辑更新。
        _ = (proxyMode, proxyHost, proxyPort, isProxyAuthEnabled, proxyUsername, proxyPassword)
        if proxyMode == .direct { return nil }
        if let credentialIssue { return credentialIssue }
        do { _ = try AppProxySettings.read(); return nil }
        catch { return NetworkErrorText.message(for: error, fallback: "操作失败，请稍后重试") }
    }

    var externalLatencies: [String: (latency: TimeInterval, isOK: Bool)] = [:]
    var isMeasuringExternal = false
    private var externalMeasurementTask: Task<Void, Never>?
    private static let externalProbeByteLimit = 64 * 1024

    func startExternalMeasurement() {
        guard !isMeasuringExternal, !isPureOfflineMode else { return }
        isMeasuringExternal = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let session = ExternalSourceRequestFactory.makeSession()
            defer {
                AppNetworkSessions.shared.invalidate(session)
                self.isMeasuringExternal = false
                self.externalMeasurementTask = nil
            }
            await withTaskGroup(of: (String, TimeInterval, Bool)?.self) { group in
                for site in ExternalSourcePingItem.allSites {
                    group.addTask {
                        guard !Task.isCancelled, !UserDefaults.standard.bool(forKey: APIClient.pureOfflineModeKey) else {
                            return nil
                        }
                        let start = CFAbsoluteTimeGetCurrent()
                        do {
                            var request = try ExternalSourceRequestFactory.makeGET(site.checkURL, accept: "text/html,*/*")
                            request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
                            request.timeoutInterval = 8
                            let (bytes, response) = try await AppNetworkSessions.shared.current(session).bytes(for: request)
                            let elapsed = CFAbsoluteTimeGetCurrent() - start
                            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                            let isOK = (200..<400).contains(status) || status == 206
                            if let length = (response as? HTTPURLResponse)?.expectedContentLength,
                               length > Int64(Self.externalProbeByteLimit) {
                                return (site.id, elapsed, false)
                            }
                            var received = 0
                            for try await _ in bytes {
                                received += 1
                                if received >= Self.externalProbeByteLimit { break }
                            }
                            guard !Task.isCancelled,
                                  !UserDefaults.standard.bool(forKey: APIClient.pureOfflineModeKey) else {
                                return nil
                            }
                            return (site.id, elapsed, isOK)
                        } catch {
                            let elapsed = CFAbsoluteTimeGetCurrent() - start
                            return (site.id, elapsed, false)
                        }
                    }
                }
                for await result in group {
                    guard let (id, elapsed, isOK) = result else { continue }
                    self.externalLatencies[id] = (elapsed, isOK)
                }
            }
        }
        externalMeasurementTask = task
    }

    func cancelExternalMeasurement() {
        externalMeasurementTask?.cancel()
        externalMeasurementTask = nil
        isMeasuringExternal = false
    }

    private var isPureOfflineMode: Bool {
        UserDefaults.standard.bool(forKey: APIClient.pureOfflineModeKey)
    }

    private init() {
        let defaults = UserDefaults.standard
        let savedProxy = defaults.string(forKey: Self.proxyModeKey) ?? AppProxyMode.direct.rawValue
        self.proxyMode = AppProxyMode(rawValue: savedProxy) ?? .direct
        self.proxyHost = defaults.string(forKey: Self.proxyHostKey) ?? "127.0.0.1"
        self.proxyPort = defaults.object(forKey: Self.proxyPortKey) as? Int
            ?? (AppProxyMode(rawValue: savedProxy) == .socks5 ? 1080 : 7890)
        self.isProxyAuthEnabled = defaults.bool(forKey: Self.proxyAuthKey)
        self.proxyUsername = defaults.string(forKey: Self.proxyUserKey) ?? ""

        do {
            self.proxyPassword = try KeychainStore(service: "com.neiro.network.proxy", account: "password").readToken()
        } catch KeychainError.missing {
            self.proxyPassword = ""
        } catch {
            self.proxyPassword = ""
            self.credentialIssue = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
        }
    }
}

// MARK: - 外部音源连通性探测模型

struct ExternalSourcePingItem: Identifiable, Sendable {
    let id: String
    let name: String
    let badgeText: String
    let checkURL: URL

    static let allSites: [ExternalSourcePingItem] = [
        ExternalSourcePingItem(id: "jasmr", name: "JASMR", badgeText: "JM", checkURL: URL(string: "https://www.jasmr.net")!),
        ExternalSourcePingItem(id: "hentai-asmr", name: "HENTAI-ASMR", badgeText: "HA", checkURL: URL(string: "https://hentaiasmr.moe")!),
        ExternalSourcePingItem(id: "asmr18fans", name: "ASMR18FANS", badgeText: "AF", checkURL: URL(string: "https://asmr18.fans")!),
        ExternalSourcePingItem(id: "japanese-asmr", name: "JAPANESE-ASMR", badgeText: "JA", checkURL: URL(string: "https://japaneseasmr.com")!),
        ExternalSourcePingItem(id: "asmr-hentai", name: "ASMR-HENTAI", badgeText: "AH", checkURL: URL(string: "https://asmrhentai.net")!),
        ExternalSourcePingItem(id: "asmrmoon", name: "ASMRMOON", badgeText: "MN", checkURL: URL(string: "https://asmrmoon.com")!),
        ExternalSourcePingItem(id: "asmrgay", name: "ASMRGAY", badgeText: "AG", checkURL: URL(string: "https://www.asmrgay.com")!)
    ]
}
