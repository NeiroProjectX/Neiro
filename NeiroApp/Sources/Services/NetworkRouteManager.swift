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

    static let proxyModeKey = "neiro.network.proxyMode"
    static let proxyHostKey = "neiro.network.proxyHost"
    static let proxyPortKey = "neiro.network.proxyPort"
    static let proxyAuthKey = "neiro.network.proxyAuthEnabled"
    static let proxyUserKey = "neiro.network.proxyUsername"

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
    var measuringExternalSiteIDs: Set<String> = []
    private var externalMeasurementTask: Task<Void, Never>?
    private var externalBatchGeneration: UInt64 = 0
    private var externalSiteTasks: [String: Task<Void, Never>] = [:]
    private var externalSiteGenerations: [String: UInt64] = [:]
    private static let externalProbeByteLimit = 64 * 1024
    private static let externalProbeSniffLimit = 32 * 1024

    func isMeasuringExternalSite(_ id: String) -> Bool {
        measuringExternalSiteIDs.contains(id)
    }

    func clearExternalLatencies() {
        cancelExternalMeasurement()
        externalLatencies = [:]
    }

    /// 站点完成人机验证后清理此前缓存的失败测速，并在非批测状态下自动复测单站延迟。
    func refreshVerifiedSiteLatencyIfFailed(_ siteID: String) {
        guard let existing = externalLatencies[siteID], !existing.isOK else { return }
        externalLatencies.removeValue(forKey: siteID)
        guard !isMeasuringExternal, !isPureOfflineMode,
              let site = ExternalSourcePingItem.allSites.first(where: { $0.id == siteID }) else {
            return
        }
        measureExternalSite(site)
    }

    func startExternalMeasurement() {
        guard !isMeasuringExternal, !isPureOfflineMode else { return }
        for (siteID, task) in externalSiteTasks {
            task.cancel()
            externalSiteGenerations[siteID, default: 0] &+= 1
        }
        externalSiteTasks.removeAll()

        externalBatchGeneration &+= 1
        let batchGen = externalBatchGeneration
        isMeasuringExternal = true
        measuringExternalSiteIDs = Set(ExternalSourcePingItem.allSites.map(\.id))
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let session = ExternalSourceRequestFactory.makeSession()
            defer {
                AppNetworkSessions.shared.invalidate(session)
                if self.externalBatchGeneration == batchGen {
                    self.isMeasuringExternal = false
                    self.measuringExternalSiteIDs.removeAll()
                    self.externalMeasurementTask = nil
                }
            }
            await withTaskGroup(of: (String, (latency: TimeInterval, isOK: Bool)?).self) { group in
                for site in ExternalSourcePingItem.allSites {
                    group.addTask {
                        let result = await Self.probeExternalSite(site, session: session)
                        return (site.id, result)
                    }
                }
                for await (id, result) in group {
                    guard self.externalBatchGeneration == batchGen, !Task.isCancelled else { continue }
                    self.measuringExternalSiteIDs.remove(id)
                    if let result {
                        self.externalLatencies[id] = result
                    }
                }
            }
        }
        externalMeasurementTask = task
    }

    func measureExternalSite(_ site: ExternalSourcePingItem) {
        guard !isMeasuringExternal, !isPureOfflineMode else { return }
        externalSiteTasks[site.id]?.cancel()
        let nextGeneration = (externalSiteGenerations[site.id] ?? 0) &+ 1
        externalSiteGenerations[site.id] = nextGeneration
        measuringExternalSiteIDs.insert(site.id)

        externalSiteTasks[site.id] = Task { @MainActor [weak self] in
            guard let self else { return }
            let session = ExternalSourceRequestFactory.makeSession()
            defer {
                AppNetworkSessions.shared.invalidate(session)
                if self.externalSiteGenerations[site.id] == nextGeneration {
                    self.measuringExternalSiteIDs.remove(site.id)
                    self.externalSiteTasks[site.id] = nil
                }
            }
            let result = await Self.probeExternalSite(site, session: session)
            guard self.externalSiteGenerations[site.id] == nextGeneration,
                  !Task.isCancelled,
                  let result else {
                return
            }
            self.externalLatencies[site.id] = result
        }
    }

    /// 探测外部音源站点的实际连通性与往返延迟。
    nonisolated static func probeExternalSite(
        _ site: ExternalSourcePingItem,
        session: URLSession,
        channelOverride: ExternalSiteProbeChannel? = nil
    ) async -> (latency: TimeInterval, isOK: Bool)? {
        guard !Task.isCancelled,
              !UserDefaults.standard.bool(forKey: APIClient.pureOfflineModeKey) else {
            return nil
        }
        let channel = channelOverride ?? ExternalSiteProbeChannel.channel(for: site.id)
        let start = CFAbsoluteTimeGetCurrent()

        if let channel,
           let preferred = try? await channel.performOriginGETIfPreferred(site.checkURL) {
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            guard !Task.isCancelled,
                  !UserDefaults.standard.bool(forKey: APIClient.pureOfflineModeKey) else {
                return nil
            }
            if isChallengeResponse(data: preferred.0, response: preferred.1) {
                await channel.invalidateFallback()
                return (elapsed, false)
            }
            let status = (preferred.1 as? HTTPURLResponse)?.statusCode ?? 0
            return (elapsed, isSuccessHTTPStatus(status))
        }

        do {
            var request: URLRequest
            if let channel {
                request = try await channel.makeRequest(site.checkURL)
            } else {
                request = try ExternalSourceRequestFactory.makeGET(site.checkURL, accept: "text/html,*/*")
            }
            request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            request.timeoutInterval = 8

            let liveSession = try AppNetworkSessions.shared.current(session)
            let delegate = channel?.makeRedirectDelegate()
            let (bytes, response) = try await liveSession.bytes(for: request, delegate: delegate)

            var prefixData = Data()
            prefixData.reserveCapacity(4_096)
            var received = 0
            for try await byte in bytes {
                if prefixData.count < externalProbeSniffLimit {
                    prefixData.append(byte)
                }
                received += 1
                // 读取上限仅用于控制探测流量；命中后提前中止拉流而不把整页 HTML 判作失败。
                if received >= externalProbeByteLimit { break }
            }

            guard !Task.isCancelled,
                  !UserDefaults.standard.bool(forKey: APIClient.pureOfflineModeKey) else {
                return nil
            }

            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let hasChallenge = isChallengeResponse(data: prefixData, response: response)
            if let channel, hasChallenge || status == 403 {
                // 仅当用户已在对应站点完成过盾且原生连接被 TLS 指纹拦截时，才复用同指纹通道复核。
                let fallbackStart = CFAbsoluteTimeGetCurrent()
                if let fallback = try await channel.performFallbackIfVerified(site.checkURL) {
                    let fallbackElapsed = CFAbsoluteTimeGetCurrent() - fallbackStart
                    guard !Task.isCancelled,
                          !UserDefaults.standard.bool(forKey: APIClient.pureOfflineModeKey) else {
                        return nil
                    }
                    if isChallengeResponse(data: fallback.0, response: fallback.1) {
                        await channel.invalidateFallback()
                        return (fallbackElapsed, false)
                    }
                    let fallbackStatus = (fallback.1 as? HTTPURLResponse)?.statusCode ?? 0
                    return (fallbackElapsed, isSuccessHTTPStatus(fallbackStatus))
                }
            }

            let elapsed = CFAbsoluteTimeGetCurrent() - start
            return (elapsed, !hasChallenge && isSuccessHTTPStatus(status))
        } catch {
            guard !Task.isCancelled,
                  !UserDefaults.standard.bool(forKey: APIClient.pureOfflineModeKey) else {
                return nil
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            return (elapsed, false)
        }
    }

    private nonisolated static func isSuccessHTTPStatus(_ status: Int) -> Bool {
        (200..<400).contains(status) || status == 206
    }

    private nonisolated static func isChallengeResponse(data: Data, response: URLResponse) -> Bool {
        if CloudflareBrowserChallenge.isRequired(response: response) { return true }
        guard !data.isEmpty, let html = String(data: data, encoding: .utf8) else { return false }
        return CloudflareBrowserChallenge.isRequired(response: response, html: html)
    }

    func cancelExternalMeasurement() {
        externalBatchGeneration &+= 1
        externalMeasurementTask?.cancel()
        externalMeasurementTask = nil
        for (siteID, task) in externalSiteTasks {
            task.cancel()
            externalSiteGenerations[siteID, default: 0] &+= 1
        }
        externalSiteTasks.removeAll()
        measuringExternalSiteIDs.removeAll()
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

    /// 备份恢复后从 UserDefaults 同步刷新非凭据代理设置（不覆盖 Keychain 密码）。
    func reloadFromDefaults(_ defaults: UserDefaults = .standard) {
        let savedProxy = defaults.string(forKey: Self.proxyModeKey) ?? AppProxyMode.direct.rawValue
        let mode = AppProxyMode(rawValue: savedProxy) ?? .direct
        proxyMode = mode
        proxyHost = defaults.string(forKey: Self.proxyHostKey) ?? "127.0.0.1"
        proxyPort = defaults.object(forKey: Self.proxyPortKey) as? Int
            ?? (mode == .socks5 ? 1080 : 7890)
        isProxyAuthEnabled = defaults.bool(forKey: Self.proxyAuthKey)
        proxyUsername = defaults.string(forKey: Self.proxyUserKey) ?? ""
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
        ExternalSourcePingItem(id: "asmrgay", name: "ASMRGAY", badgeText: "AG", checkURL: URL(string: "https://www.asmrgay.com")!),
        ExternalSourcePingItem(id: "rainyasmr", name: "RAINYASMR", badgeText: "RA", checkURL: URL(string: "https://www.rainyasmr.com")!)
    ]
}

/// 持盾外源站点的请求构造与已验证同指纹回退适配器。
struct ExternalSiteProbeChannel: Sendable {
    let makeRequest: @Sendable (URL) async throws -> URLRequest
    let makeRedirectDelegate: @Sendable () -> (any URLSessionTaskDelegate & Sendable)?
    let performOriginGETIfPreferred: @Sendable (URL) async throws -> (Data, URLResponse)?
    let performFallbackIfVerified: @Sendable (URL) async throws -> (Data, URLResponse)?
    let invalidateFallback: @Sendable () async -> Void

    static func channel(for siteID: String) -> ExternalSiteProbeChannel? {
        switch siteID {
        case "hentai-asmr":
            return ExternalSiteProbeChannel(
                makeRequest: { url in
                    try await HentaiAsmrVerificationSession.shared.request(for: url, accept: "text/html,*/*")
                },
                makeRedirectDelegate: { HentaiAsmrRedirectDelegate() },
                performOriginGETIfPreferred: { url in
                    try await HentaiAsmrVerificationSession.shared.performOriginGETIfPreferred(url: url, accept: "text/html")
                },
                performFallbackIfVerified: { url in
                    try await HentaiAsmrVerificationSession.shared.performWebKitFallbackIfVerified(url: url, accept: "text/html")
                },
                invalidateFallback: {
                    await HentaiAsmrVerificationSession.shared.invalidateWebKitFallback()
                }
            )
        case "japanese-asmr":
            return ExternalSiteProbeChannel(
                makeRequest: { url in
                    try await JapaneseAsmrVerificationSession.shared.request(for: url)
                },
                makeRedirectDelegate: { JapaneseAsmrHTMLRedirectDelegate() },
                performOriginGETIfPreferred: { url in
                    try await JapaneseAsmrVerificationSession.shared.performOriginGETIfPreferred(url: url, accept: "text/html")
                },
                performFallbackIfVerified: { url in
                    try await JapaneseAsmrVerificationSession.shared.performWebKitFallbackIfVerified(url: url, accept: "text/html")
                },
                invalidateFallback: {
                    await JapaneseAsmrVerificationSession.shared.invalidateWebKitFallback()
                }
            )
        default:
            return nil
        }
    }
}
