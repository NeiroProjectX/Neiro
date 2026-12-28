import Foundation
import Observation

/// 挂载于网络路由层的自建服务器快照；不涉及主 actor 隔离开销。
struct SelfHostedRouteOverride: Sendable, Equatable, Hashable {
    let serverID: UUID
    let baseURL: URL
    let displayName: String
    let username: String?
    let requiresAuth: Bool
    let bearerToken: String?
    let cookieHeader: String?

    var additionalHeaders: [String: String] {
        var headers: [String: String] = [:]
        if let bearerToken, !bearerToken.isEmpty {
            headers["Authorization"] = "Bearer \(bearerToken)"
        }
        if let cookieHeader, !cookieHeader.isEmpty {
            headers["Cookie"] = cookieHeader
        }
        return headers
    }

    var endpoint: APIEndpoint {
        APIEndpoint(baseURL: baseURL, displayName: displayName, kind: .selfHosted)
    }
}

/// 用户配置的单台自建 Kikoeru 服务器档案（敏感凭据不入普通配置，统一存 Keychain）。
struct SelfHostedServerProfile: Identifiable, Codable, Equatable, Hashable, Sendable {
    static let standardKikoeruSearchNamespaces: [String] = ["plain", "tag", "circle", "va"]

    let id: UUID
    var name: String
    var baseURLString: String
    var username: String?
    var requiresAuth: Bool
    var supportsDirectories: Bool
    var directoryLabel: String?
    var supportedSearchNamespaces: [String]?
    var supportsExcludeSearch: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, baseURLString, username, requiresAuth, supportsDirectories, directoryLabel
        case supportedSearchNamespaces, supportsExcludeSearch
    }

    init(
        id: UUID = UUID(),
        name: String,
        baseURLString: String,
        username: String? = nil,
        requiresAuth: Bool = false,
        supportsDirectories: Bool = false,
        directoryLabel: String? = nil,
        supportedSearchNamespaces: [String]? = nil,
        supportsExcludeSearch: Bool = false
    ) {
        self.id = id
        self.name = name
        self.baseURLString = baseURLString
        self.username = username
        self.requiresAuth = requiresAuth
        self.supportsDirectories = supportsDirectories
        self.directoryLabel = directoryLabel
        self.supportedSearchNamespaces = Self.normalizedSearchNamespaces(supportedSearchNamespaces)
        self.supportsExcludeSearch = supportsExcludeSearch
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        baseURLString = try c.decode(String.self, forKey: .baseURLString)
        username = try c.decodeIfPresent(String.self, forKey: .username)
        requiresAuth = try c.decodeIfPresent(Bool.self, forKey: .requiresAuth) ?? false
        supportsDirectories = try c.decodeIfPresent(Bool.self, forKey: .supportsDirectories) ?? false
        directoryLabel = try c.decodeIfPresent(String.self, forKey: .directoryLabel)
        let rawNamespaces = try c.decodeIfPresent([String].self, forKey: .supportedSearchNamespaces)
        supportedSearchNamespaces = Self.normalizedSearchNamespaces(rawNamespaces)
        supportsExcludeSearch = try c.decodeIfPresent(Bool.self, forKey: .supportsExcludeSearch) ?? false
    }

    var resolvedSearchNamespaces: [String] {
        if let supportedSearchNamespaces, !supportedSearchNamespaces.isEmpty {
            return supportedSearchNamespaces
        }
        return Self.standardKikoeruSearchNamespaces
    }

    var supportsExtendedSearchDSL: Bool {
        if supportsExcludeSearch { return true }
        return resolvedSearchNamespaces.contains { ns in
            !Self.standardKikoeruSearchNamespaces.contains(ns)
        }
    }

    private static func normalizedSearchNamespaces(_ raw: [String]?) -> [String]? {
        guard let raw else { return nil }
        var seen = Set<String>()
        let clean = raw
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        return clean.isEmpty ? nil : clean
    }

    var baseURL: URL? {
        URL(string: baseURLString)
    }

    var shortHostDisplay: String {
        guard let url = baseURL, let host = url.host else { return baseURLString }
        if let port = url.port {
            return "\(host):\(port)"
        }
        return host
    }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? shortHostDisplay : trimmed
    }

    var badgeText: String {
        SelfHostedServerStore.badgeMonogram(name: displayName, host: shortHostDisplay)
    }

    var storageAccountKey: String {
        "selfhosted_\(id.uuidString)"
    }
}

/// 自建服务器连通与鉴权状态快照。
struct SelfHostedProbeSnapshot: Equatable, Sendable {
    let latency: TimeInterval
    let isReachable: Bool
    let requiresAuth: Bool?
    let errorKey: String?
    let capabilities: SelfHostedCapabilitiesPayload?

    init(
        latency: TimeInterval,
        isReachable: Bool,
        requiresAuth: Bool? = nil,
        errorKey: String? = nil,
        capabilities: SelfHostedCapabilitiesPayload? = nil
    ) {
        self.latency = latency
        self.isReachable = isReachable
        self.requiresAuth = requiresAuth
        self.errorKey = errorKey
        self.capabilities = capabilities
    }
}

/// 管理用户自定义的 Kikoeru 服务器列表、开关状态（默认关闭）、活动源切换与连通探针。
@MainActor
@Observable
final class SelfHostedServerStore {
    static let shared = SelfHostedServerStore()

    static let enabledStorageKey = "neiro.selfHostedServer.enabled"
    static let serversStorageKey = "neiro.selfHostedServer.profiles.v1"
    static let activeServerIDStorageKey = "neiro.selfHostedServer.activeID"
    static let playlistCountsStorageKey = "neiro.selfHostedServer.playlistCounts.v1"
    static let loginRequestedNotification = Notification.Name("neiro.selfHostedServer.loginRequested")
    private static let keychainService = "com.neiro.selfhosted"

    private(set) var isEnabled: Bool
    private(set) var servers: [SelfHostedServerProfile]
    private(set) var activeServerID: UUID?
    private(set) var snapshots: [UUID: SelfHostedProbeSnapshot] = [:]
    private(set) var listeningSecondsByServer: [UUID: Double] = [:]
    private(set) var ownedPlaylistCountByServer: [UUID: Int] = [:]
    private(set) var isMeasuring = false
    /// 每次源切换递增，用于驱动首页与根存储重新绑定。
    private(set) var switchRevision: UInt64 = 0
    /// 每次自建凭据写入或失效时递增，用于驱动视图门禁重新评估登录状态。
    private(set) var tokenRevision: UInt64 = 0
    private(set) var discoveredCapabilitiesByURL: [String: SelfHostedCapabilitiesPayload] = [:]

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let keychain: AccountTokenKeychain
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private var measurementTask: Task<Void, Never>?
    @ObservationIgnored private var routingPolicy: EndpointRoutingPolicy?

    init(
        defaults: UserDefaults = .standard,
        keychain: AccountTokenKeychain = KeychainStore(service: SelfHostedServerStore.keychainService, account: "selfhosted"),
        session: URLSession? = nil
    ) {
        self.defaults = defaults
        self.keychain = keychain
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 8
            config.timeoutIntervalForResource = 10
            self.session = AppNetworkSessions.shared.make(configuration: config)
        }
        self.isEnabled = defaults.bool(forKey: SelfHostedServerStore.enabledStorageKey)
        self.servers = Self.loadProfiles(from: defaults)
        self.ownedPlaylistCountByServer = Self.loadPlaylistCounts(from: defaults)
        if let rawID = defaults.string(forKey: SelfHostedServerStore.activeServerIDStorageKey),
           let parsedID = UUID(uuidString: rawID),
           self.servers.contains(where: { $0.id == parsedID }) {
            self.activeServerID = parsedID
        } else {
            self.activeServerID = nil
        }
        if !self.isEnabled {
            self.activeServerID = nil
        }
    }

    // MARK: - 路由协同

    func attachRoutingPolicy(_ policy: EndpointRoutingPolicy) {
        self.routingPolicy = policy
        syncRoutingPolicy()
    }

    var activeServer: SelfHostedServerProfile? {
        guard isEnabled, let activeServerID else { return nil }
        return servers.first { $0.id == activeServerID }
    }

    var isSelfHostedActive: Bool {
        activeServer != nil
    }

    var hasConfiguredServers: Bool {
        isEnabled && !servers.isEmpty
    }

    var isActiveServerAuthenticated: Bool {
        _ = tokenRevision
        guard let server = activeServer else { return false }
        return !server.requiresAuth || hasSavedToken(forServerID: server.id)
    }

    func server(forID id: UUID) -> SelfHostedServerProfile? {
        servers.first { $0.id == id }
    }

    func isAuthenticated(forServerID id: UUID) -> Bool {
        _ = tokenRevision
        guard let server = server(forID: id) else { return false }
        return !server.requiresAuth || hasSavedToken(forServerID: server.id)
    }

    func routeOverride(forServerID id: UUID) -> SelfHostedRouteOverride? {
        _ = tokenRevision
        guard let server = server(forID: id), let url = server.baseURL else { return nil }
        return SelfHostedRouteOverride(
            serverID: server.id,
            baseURL: url,
            displayName: server.displayName,
            username: server.username,
            requiresAuth: server.requiresAuth,
            bearerToken: readToken(forServerID: server.id),
            cookieHeader: readCookie(forServerID: server.id)
        )
    }

    var currentRouteOverride: SelfHostedRouteOverride? {
        guard let server = activeServer, let url = server.baseURL else { return nil }
        return SelfHostedRouteOverride(
            serverID: server.id,
            baseURL: url,
            displayName: server.displayName,
            username: server.username,
            requiresAuth: server.requiresAuth,
            bearerToken: readToken(forServerID: server.id),
            cookieHeader: readCookie(forServerID: server.id)
        )
    }

    var activeImageRequestContext: SourceRequestContext {
        guard let override = currentRouteOverride else { return .asmrOne }
        return .selfHosted(headers: override.additionalHeaders)
    }

    /// 根据资源 URL 的协议/主机/端口（及可选路径前缀）匹配对应已保存自建服的实时鉴权覆盖，
    /// 即便用户已切换回官方主站或其他站点，仍能为常驻播放器和封面请求提供正确凭据。
    func routeOverride(forURL url: URL?) -> SelfHostedRouteOverride? {
        _ = tokenRevision
        guard let url,
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased() else {
            return nil
        }
        let targetPort = Self.effectivePort(for: url, scheme: scheme)
        let targetPath = url.path

        var bestMatch: (server: SelfHostedServerProfile, baseURL: URL, pathScore: Int)?
        for server in servers {
            guard let base = server.baseURL,
                  let baseScheme = base.scheme?.lowercased(),
                  let baseHost = base.host?.lowercased(),
                  baseScheme == scheme,
                  baseHost == host,
                  Self.effectivePort(for: base, scheme: baseScheme) == targetPort else {
                continue
            }
            var basePath = base.path
            while basePath.hasSuffix("/") {
                basePath.removeLast()
            }
            if !basePath.isEmpty {
                guard targetPath == basePath || targetPath.hasPrefix(basePath + "/") else {
                    continue
                }
            }
            let score = basePath.count
            let candidateHasCreds = !server.requiresAuth || hasSavedToken(forServerID: server.id)
            if let existing = bestMatch {
                let existingHasCreds = !existing.server.requiresAuth || hasSavedToken(forServerID: existing.server.id)
                let prefersCandidate = score > existing.pathScore
                    || (score == existing.pathScore
                        && (server.id == activeServerID
                            || (existing.server.id != activeServerID && candidateHasCreds && !existingHasCreds)))
                if prefersCandidate {
                    bestMatch = (server, base, score)
                }
            } else {
                bestMatch = (server, base, score)
            }
        }
        guard let match = bestMatch else { return nil }
        return SelfHostedRouteOverride(
            serverID: match.server.id,
            baseURL: match.baseURL,
            displayName: match.server.displayName,
            username: match.server.username,
            requiresAuth: match.server.requiresAuth,
            bearerToken: readToken(forServerID: match.server.id),
            cookieHeader: readCookie(forServerID: match.server.id)
        )
    }

    /// 按资源 URL 解析实时图片请求上下文；未命中已配置自建服时可选回退到当前活动源。
    func imageRequestContext(forURL url: URL?, fallbackToActive: Bool = false) -> SourceRequestContext {
        if let override = routeOverride(forURL: url) {
            return .selfHosted(headers: override.additionalHeaders)
        }
        if fallbackToActive {
            return activeImageRequestContext
        }
        return .asmrOne
    }

    private nonisolated static func effectivePort(for url: URL, scheme: String) -> Int? {
        if let port = url.port { return port }
        if scheme == "https" { return 443 }
        if scheme == "http" { return 80 }
        return nil
    }

    // MARK: - 开关与切换

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: Self.enabledStorageKey)
        if !enabled {
            cancelMeasurement()
            if activeServerID != nil {
                activeServerID = nil
                defaults.removeObject(forKey: Self.activeServerIDStorageKey)
                switchRevision &+= 1
            }
        }
        syncRoutingPolicy()
    }

    /// 传入 nil 表示切回 ASMR.ONE 官方集群。
    func selectServer(_ id: UUID?) {
        let resolvedID: UUID?
        if let id, isEnabled, servers.contains(where: { $0.id == id }) {
            resolvedID = id
        } else {
            resolvedID = nil
        }
        guard activeServerID != resolvedID else { return }
        activeServerID = resolvedID
        if let resolvedID {
            defaults.set(resolvedID.uuidString, forKey: Self.activeServerIDStorageKey)
        } else {
            defaults.removeObject(forKey: Self.activeServerIDStorageKey)
        }
        switchRevision &+= 1
        syncRoutingPolicy()
    }

    func selectOfficialCluster() {
        selectServer(nil)
    }

    /// 拖动调整自建服务器显示顺序。
    func moveServers(fromOffsets source: IndexSet, toOffset destination: Int) {
        servers.move(fromOffsets: source, toOffset: destination)
        saveProfiles()
        switchRevision &+= 1
    }

    // MARK: - 服务器 CRUD 与凭据管理

    func upsertServer(
        _ profile: SelfHostedServerProfile,
        token: String?,
        cookie: String?,
        activateImmediately: Bool = false
    ) {
        if let idx = servers.firstIndex(where: { $0.id == profile.id }) {
            servers[idx] = profile
        } else {
            servers.append(profile)
        }
        saveProfiles()

        if let token {
            let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedToken.isEmpty {
                try? keychain.deleteToken(forAccountKey: Self.tokenKeychainAccount(profile.id))
            } else {
                try? keychain.saveToken(trimmedToken, forAccountKey: Self.tokenKeychainAccount(profile.id))
            }
            tokenRevision &+= 1
        }
        if let cookie {
            let trimmedCookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedCookie.isEmpty {
                try? keychain.deleteToken(forAccountKey: Self.cookieKeychainAccount(profile.id))
            } else {
                try? keychain.saveToken(trimmedCookie, forAccountKey: Self.cookieKeychainAccount(profile.id))
            }
        }

        if activateImmediately && isEnabled {
            if activeServerID == profile.id {
                switchRevision &+= 1
                syncRoutingPolicy()
            } else {
                selectServer(profile.id)
            }
        } else if activeServerID == profile.id {
            switchRevision &+= 1
            syncRoutingPolicy()
        }
    }

    func removeServer(id: UUID) {
        servers.removeAll { $0.id == id }
        snapshots.removeValue(forKey: id)
        listeningSecondsByServer.removeValue(forKey: id)
        ownedPlaylistCountByServer.removeValue(forKey: id)
        savePlaylistCounts()
        saveProfiles()
        try? keychain.deleteToken(forAccountKey: Self.tokenKeychainAccount(id))
        try? keychain.deleteToken(forAccountKey: Self.cookieKeychainAccount(id))
        let scopeKey = AccountStorageScope.selfHostedAccountKey(serverID: id)
        ExternalPersonalLibraryStore.shared.clearSelfHostedScopeCompletely(.selfHosted(id))
        if let scopeDir = AccountStorageScope.scopeDirectory(forAccountKey: scopeKey) {
            if AudioPlayerService.shared.hasOpenAuxiliaryPersistenceScope(scopeKey) {
                Task { @MainActor in
                    await AudioPlayerService.shared.releaseAuxiliaryPersistenceScope(scopeKey, refreshTotals: false)
                    try? FileManager.default.removeItem(at: scopeDir)
                }
            } else {
                try? FileManager.default.removeItem(at: scopeDir)
            }
        }
        AvatarStore.deleteSavedAvatar(forAccountKey: AvatarStore.selfHostedAccountKey(serverID: id))
        SearchHistoryStore.shared.replaceEntries([], forScope: scopeKey, defaults: defaults)
        if activeServerID == id {
            activeServerID = nil
            defaults.removeObject(forKey: Self.activeServerIDStorageKey)
            switchRevision &+= 1
        }
        syncRoutingPolicy()
    }

    func readToken(forServerID id: UUID) -> String? {
        try? keychain.readToken(forAccountKey: Self.tokenKeychainAccount(id))
    }

    func readCookie(forServerID id: UUID) -> String? {
        try? keychain.readToken(forAccountKey: Self.cookieKeychainAccount(id))
    }

    func hasSavedToken(forServerID id: UUID) -> Bool {
        guard let token = readToken(forServerID: id) else { return false }
        return !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 当自建服务器接口返回 401 或令牌过期时撤销对应旧凭据，避免页面误判已登录。
    func markTokenInvalidated(forServerID id: UUID, matchingToken token: String?) {
        guard let index = servers.firstIndex(where: { $0.id == id }) else { return }
        let current = readToken(forServerID: id) ?? ""
        let failed = token ?? ""
        if !current.isEmpty, current != failed {
            return
        }
        if !current.isEmpty {
            try? keychain.deleteToken(forAccountKey: Self.tokenKeychainAccount(id))
        }
        if !servers[index].requiresAuth {
            servers[index].requiresAuth = true
            saveProfiles()
        }
        let latency = snapshots[id]?.latency ?? 0
        snapshots[id] = SelfHostedProbeSnapshot(
            latency: latency,
            isReachable: true,
            requiresAuth: true,
            errorKey: nil
        )
        tokenRevision &+= 1
        syncRoutingPolicy()
    }

    func listeningSeconds(forServerID id: UUID) -> Double? {
        listeningSecondsByServer[id]
    }

    func updateListeningSeconds(_ seconds: Double?, forServerID id: UUID) {
        guard let seconds else { return }
        let clamped = max(0, seconds)
        if listeningSecondsByServer[id] != clamped {
            listeningSecondsByServer[id] = clamped
        }
    }

    func ownedPlaylistCount(forServerID id: UUID) -> Int? {
        ownedPlaylistCountByServer[id]
    }

    func updateOwnedPlaylistCount(_ count: Int?, forServerID id: UUID) {
        guard let count else { return }
        let clamped = max(0, count)
        if ownedPlaylistCountByServer[id] != clamped {
            ownedPlaylistCountByServer[id] = clamped
            savePlaylistCounts()
        }
    }

    /// 备份恢复或外部偏好更新后重新从持久化存储载入自建配置，同时保留已有 Keychain 凭据。
    func reloadFromDefaults(_ sourceDefaults: UserDefaults? = nil) {
        let targetDefaults = sourceDefaults ?? defaults
        isEnabled = targetDefaults.bool(forKey: Self.enabledStorageKey)
        servers = Self.loadProfiles(from: targetDefaults)
        if isEnabled,
           let activeID = activeServerID,
           servers.contains(where: { $0.id == activeID }) {
            // 保留仍存在于恢复列表中的当前活动服务器
        } else {
            activeServerID = nil
            targetDefaults.removeObject(forKey: Self.activeServerIDStorageKey)
        }
        switchRevision &+= 1
        syncRoutingPolicy()
    }

    /// 规范化服务器地址为唯一匹配键，用于备份恢复时识别同台自建服务器并无损迁移本地凭据。
    nonisolated static func normalizedServerMatchKey(_ rawURLString: String) -> String? {
        let trimmed = rawURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !scheme.isEmpty, !host.isEmpty else {
            return nil
        }
        let port = effectivePort(for: url, scheme: scheme) ?? (scheme == "https" ? 443 : 80)
        var path = url.path
        while path.hasSuffix("/") { path.removeLast() }
        return "\(scheme)://\(host):\(port)\(path)"
    }

    /// 从迁移备份包恢复自建服务器档案列表（不含密钥），按地址自动迁移已登录凭据，并清理被覆盖的孤立旧目录。
    func restoreFromBackup(
        _ profiles: [SelfHostedServerProfile],
        isEnabled restoredEnabled: Bool?,
        overwriteExisting: Bool = true
    ) {
        let previousServers = servers
        let previousActiveID = activeServerID
        let restoredIDs = Set(profiles.map(\.id))

        var previousByURLAndUser: [String: SelfHostedServerProfile] = [:]
        for old in previousServers {
            if let key = Self.normalizedServerMatchKey(old.baseURLString) {
                let normUser = (old.username ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let compoundKey = "\(key)|\(normUser)"
                if previousByURLAndUser[compoundKey] == nil {
                    previousByURLAndUser[compoundKey] = old
                }
            }
        }

        var migratedActiveID: UUID?
        for restored in profiles {
            guard let key = Self.normalizedServerMatchKey(restored.baseURLString) else {
                continue
            }
            let normUser = (restored.username ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let old = previousByURLAndUser["\(key)|\(normUser)"],
                  old.id != restored.id else {
                continue
            }
            if !hasSavedToken(forServerID: restored.id),
               let oldToken = readToken(forServerID: old.id), !oldToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try? keychain.saveToken(oldToken, forAccountKey: Self.tokenKeychainAccount(restored.id))
            }
            if (readCookie(forServerID: restored.id) ?? "").isEmpty,
               let oldCookie = readCookie(forServerID: old.id), !oldCookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try? keychain.saveToken(oldCookie, forAccountKey: Self.cookieKeychainAccount(restored.id))
            }
            if previousActiveID == old.id {
                migratedActiveID = restored.id
            }
        }

        if overwriteExisting {
            for old in previousServers where !restoredIDs.contains(old.id) {
                try? keychain.deleteToken(forAccountKey: Self.tokenKeychainAccount(old.id))
                try? keychain.deleteToken(forAccountKey: Self.cookieKeychainAccount(old.id))
                let oldScopeKey = AccountStorageScope.selfHostedAccountKey(serverID: old.id)
                ExternalPersonalLibraryStore.shared.clearSelfHostedScopeCompletely(.selfHosted(old.id))
                if let oldDir = AccountStorageScope.scopeDirectory(forAccountKey: oldScopeKey) {
                    try? FileManager.default.removeItem(at: oldDir)
                }
                AvatarStore.deleteSavedAvatar(forAccountKey: AvatarStore.selfHostedAccountKey(serverID: old.id))
                SearchHistoryStore.shared.replaceEntries([], forScope: oldScopeKey, defaults: defaults)
            }
        }

        servers = profiles
        saveProfiles()
        if let restoredEnabled {
            isEnabled = restoredEnabled
            defaults.set(restoredEnabled, forKey: Self.enabledStorageKey)
        }
        if let migratedActiveID, isEnabled {
            activeServerID = migratedActiveID
            defaults.set(migratedActiveID.uuidString, forKey: Self.activeServerIDStorageKey)
        } else if !isEnabled || activeServerID.map({ id in !servers.contains(where: { $0.id == id }) }) == true {
            activeServerID = nil
            defaults.removeObject(forKey: Self.activeServerIDStorageKey)
        }
        snapshots = [:]
        listeningSecondsByServer = [:]
        ownedPlaylistCountByServer = [:]
        savePlaylistCounts()
        tokenRevision &+= 1
        switchRevision &+= 1
        syncRoutingPolicy()
    }

    private func syncRoutingPolicy() {
        routingPolicy?.updateSelfHostedOverride(currentRouteOverride)
    }

    // MARK: - 并发测速

    func startMeasurement() {
        cancelMeasurement()
        guard isEnabled,
              !servers.isEmpty,
              !UserDefaults.standard.bool(forKey: APIClient.pureOfflineModeKey) else { return }
        let targets = servers
        let probeSession = session
        isMeasuring = true
        measurementTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isMeasuring = false
                self.measurementTask = nil
            }
            await withTaskGroup(of: (UUID, SelfHostedProbeSnapshot)?.self) { group in
                for server in targets {
                    guard let baseURL = server.baseURL else { continue }
                    let cookie = self.readCookie(forServerID: server.id)
                    let token = self.readToken(forServerID: server.id)
                    group.addTask {
                        guard !Task.isCancelled else { return nil }
                        let snap = await Self.performProbe(
                            baseURL: baseURL,
                            cookie: cookie,
                            bearerToken: token,
                            session: probeSession
                        )
                        return (server.id, snap)
                    }
                }
                for await result in group {
                    guard !Task.isCancelled, let (id, snap) = result else { continue }
                    self.snapshots[id] = snap
                    if snap.isReachable {
                        self.applyCapabilities(snap.capabilities, forServerID: id)
                    }
                }
            }
        }
    }

    func cancelMeasurement() {
        measurementTask?.cancel()
        measurementTask = nil
        isMeasuring = false
    }

    // MARK: - 单机连接探测与登录

    func probeServer(baseURL: URL, cookie: String?, bearerToken: String?) async -> SelfHostedProbeSnapshot {
        let snap = await Self.performProbe(
            baseURL: baseURL,
            cookie: cookie,
            bearerToken: bearerToken,
            session: session
        )
        if let caps = snap.capabilities {
            discoveredCapabilitiesByURL[baseURL.absoluteString] = caps
        }
        return snap
    }

    func discoveredCapabilities(for baseURL: URL) -> SelfHostedCapabilitiesPayload? {
        discoveredCapabilitiesByURL[baseURL.absoluteString]
    }

    func applyCapabilities(_ capabilities: SelfHostedCapabilitiesPayload?, forServerID id: UUID) {
        guard let capabilities,
              let idx = servers.firstIndex(where: { $0.id == id }) else { return }
        let nextSupports = (capabilities.directories == true)
        let trimmedLabel = capabilities.directoryLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextLabel = (trimmedLabel?.isEmpty == false) ? trimmedLabel : nil
        let nextNamespaces: [String]? = {
            guard let raw = capabilities.advancedSearchNamespaces else { return nil }
            var seen = Set<String>()
            let cleaned = raw
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty && seen.insert($0).inserted }
            return cleaned.isEmpty ? nil : cleaned
        }()
        let nextExclude = capabilities.supportsExcludeSearch ?? false
        guard servers[idx].supportsDirectories != nextSupports
                || servers[idx].directoryLabel != nextLabel
                || servers[idx].supportedSearchNamespaces != nextNamespaces
                || servers[idx].supportsExcludeSearch != nextExclude else {
            return
        }
        servers[idx].supportsDirectories = nextSupports
        servers[idx].directoryLabel = nextLabel
        servers[idx].supportedSearchNamespaces = nextNamespaces
        servers[idx].supportsExcludeSearch = nextExclude
        saveProfiles()
    }

    /// 激活既有自建服后按需刷新一次 `/api/auth/me`，让旧配置也能无感发现服务端新增目录能力。
    func refreshActiveServerCapabilities() async {
        guard let server = activeServer, let baseURL = server.baseURL else { return }
        let snap = await Self.performProbe(
            baseURL: baseURL,
            cookie: readCookie(forServerID: server.id),
            bearerToken: readToken(forServerID: server.id),
            session: session
        )
        guard !Task.isCancelled else { return }
        snapshots[server.id] = snap
        if snap.isReachable {
            applyCapabilities(snap.capabilities, forServerID: server.id)
        }
    }

    func loginToServer(
        baseURL: URL,
        username: String,
        password: String,
        cookie: String?
    ) async throws -> (token: String, user: AccountUser) {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUser.isEmpty, !password.isEmpty else {
            throw AsmrAPIError.custom(NeiroLocalization.string("用户名和密码不能为空"))
        }
        let url = baseURL.appendingPathComponent("api/auth/me")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("Neiro", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let cookie = cookie?.trimmingCharacters(in: .whitespacesAndNewlines), !cookie.isEmpty {
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        let payload = ["name": trimmedUser, "password": password]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let activeSession = try AppNetworkSessions.shared.current(session, bypassProxy: true)
        let (data, response) = try await activeSession.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw AsmrAPIError.custom(NeiroLocalization.string("无 HTTP 响应"))
        }
        if http.statusCode == 401 {
            throw AsmrAPIError.unauthorized
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AsmrAPIError.httpStatus(http.statusCode, "")
        }

        // 兼容标准 Kikoeru（仅返回 {"token": "..."}）与主站格式（{"token": "...", "user": {...}}）。
        struct SelfHostedLoginPayload: Decodable {
            let token: String?
            let user: AccountUser?
            let capabilities: SelfHostedCapabilitiesPayload?
        }
        let loginPayload = try JSONDecoder().decode(SelfHostedLoginPayload.self, from: data)
        let trimmedToken = loginPayload.token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedToken.isEmpty else {
            throw AsmrAPIError.custom(NeiroLocalization.string("登录响应无效"))
        }
        if let caps = loginPayload.capabilities {
            discoveredCapabilitiesByURL[baseURL.absoluteString] = caps
        }

        if let user = loginPayload.user, user.loggedIn, user.isValid {
            return (trimmedToken, user)
        }

        // 尝试用刚拿到的 JWT 拉取 GET /api/auth/me 补全用户信息；若服务未返回则回落基本资料。
        var meReq = URLRequest(url: url)
        meReq.httpMethod = "GET"
        meReq.timeoutInterval = 8
        meReq.setValue("Neiro", forHTTPHeaderField: "User-Agent")
        meReq.setValue("application/json", forHTTPHeaderField: "Accept")
        meReq.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        if let cookie = cookie?.trimmingCharacters(in: .whitespacesAndNewlines), !cookie.isEmpty {
            meReq.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        if let (meData, meResp) = try? await activeSession.data(for: meReq),
           let meHTTP = meResp as? HTTPURLResponse,
           (200..<300).contains(meHTTP.statusCode),
           let mePayload = try? JSONDecoder().decode(AuthMeResponse.self, from: meData),
           mePayload.user.isValid {
            if let caps = mePayload.capabilities ?? loginPayload.capabilities {
                discoveredCapabilitiesByURL[baseURL.absoluteString] = caps
            }
            return (trimmedToken, mePayload.user)
        }

        let fallbackUser = AccountUser(
            loggedIn: true,
            name: trimmedUser,
            email: nil,
            group: "user",
            recommenderUuid: nil
        )
        return (trimmedToken, fallbackUser)
    }

    private nonisolated static func performProbe(
        baseURL: URL,
        cookie: String?,
        bearerToken: String?,
        session: URLSession
    ) async -> SelfHostedProbeSnapshot {
        if UserDefaults.standard.bool(forKey: APIClient.pureOfflineModeKey) {
            return SelfHostedProbeSnapshot(latency: 0, isReachable: false, requiresAuth: nil, errorKey: "已断网")
        }

        let start = CFAbsoluteTimeGetCurrent()

        func makeRequest(_ path: String) -> URLRequest {
            var req = URLRequest(url: baseURL.appendingPathComponent(path))
            req.httpMethod = "GET"
            req.timeoutInterval = 8
            req.setValue("Neiro", forHTTPHeaderField: "User-Agent")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            if let cookie = cookie?.trimmingCharacters(in: .whitespacesAndNewlines), !cookie.isEmpty {
                req.setValue(cookie, forHTTPHeaderField: "Cookie")
            }
            if let bearerToken = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines), !bearerToken.isEmpty {
                req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            }
            return req
        }

        do {
            // 自建服务器（局域网 / Tailscale 等）直接走系统网络通道，不套用 Neiro 内置主站代理。
            let activeSession = try AppNetworkSessions.shared.current(session, bypassProxy: true)
            // 先查 /api/health；若服务端未实现再探测 /api/auth/me。
            let (_, healthResp) = try await activeSession.data(for: makeRequest("api/health"))
            let elapsed = max(0.001, CFAbsoluteTimeGetCurrent() - start)
            let healthStatus = (healthResp as? HTTPURLResponse)?.statusCode ?? 0
            if !(200..<400).contains(healthStatus) && healthStatus != 401 && healthStatus != 404 && healthStatus != 405 {
                return SelfHostedProbeSnapshot(latency: elapsed, isReachable: false, requiresAuth: nil, errorKey: "服务异常")
            }

            let authStart = CFAbsoluteTimeGetCurrent()
            let (authData, authResp) = try await activeSession.data(for: makeRequest("api/auth/me"))
            let authElapsed = max(elapsed, CFAbsoluteTimeGetCurrent() - authStart)
            guard let http = authResp as? HTTPURLResponse else {
                return SelfHostedProbeSnapshot(latency: authElapsed, isReachable: false, requiresAuth: nil, errorKey: "无法连接")
            }

            if http.statusCode == 401 || http.statusCode == 403 {
                return SelfHostedProbeSnapshot(latency: authElapsed, isReachable: true, requiresAuth: true, errorKey: nil)
            }
            if (200..<300).contains(http.statusCode) {
                struct ProbeAuthEnvelope: Decodable {
                    let auth: Bool?
                    let capabilities: SelfHostedCapabilitiesPayload?
                }
                if let me = try? JSONDecoder().decode(AuthMeResponse.self, from: authData) {
                    return SelfHostedProbeSnapshot(
                        latency: authElapsed,
                        isReachable: true,
                        requiresAuth: me.auth,
                        errorKey: nil,
                        capabilities: me.capabilities
                    )
                }
                if let authOnly = try? JSONDecoder().decode(ProbeAuthEnvelope.self, from: authData),
                   let requiresAuthFlag = authOnly.auth {
                    return SelfHostedProbeSnapshot(
                        latency: authElapsed,
                        isReachable: true,
                        requiresAuth: requiresAuthFlag,
                        errorKey: nil,
                        capabilities: authOnly.capabilities
                    )
                }
                if !authData.isEmpty, (try? JSONSerialization.jsonObject(with: authData)) == nil {
                    return SelfHostedProbeSnapshot(latency: authElapsed, isReachable: false, requiresAuth: nil, errorKey: "服务异常")
                }
                return SelfHostedProbeSnapshot(latency: authElapsed, isReachable: true, requiresAuth: false, errorKey: nil)
            }
            return SelfHostedProbeSnapshot(latency: authElapsed, isReachable: false, requiresAuth: nil, errorKey: "服务异常")
        } catch let urlError as URLError {
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            switch urlError.code {
            case .appTransportSecurityRequiresSecureConnection:
                return SelfHostedProbeSnapshot(latency: elapsed, isReachable: false, requiresAuth: nil, errorKey: "需用 HTTPS")
            case .timedOut:
                return SelfHostedProbeSnapshot(latency: elapsed, isReachable: false, requiresAuth: nil, errorKey: "连接超时")
            case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
                return SelfHostedProbeSnapshot(latency: elapsed, isReachable: false, requiresAuth: nil, errorKey: "证书异常")
            default:
                return SelfHostedProbeSnapshot(latency: elapsed, isReachable: false, requiresAuth: nil, errorKey: "无法连接")
            }
        } catch {
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            return SelfHostedProbeSnapshot(latency: elapsed, isReachable: false, requiresAuth: nil, errorKey: "无法连接")
        }
    }

    // MARK: - 地址与徽标工具

    /// 规范化用户输入地址：自动补全协议（局域网补 http，公网补 https）并清理尾部斜杠。
    nonisolated static func normalizeServerURL(_ raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("://") {
            let hostCandidate = trimmed.split(separator: "/").first.map(String.init) ?? trimmed
            let bareHost = hostCandidate.split(separator: ":").first.map(String.init) ?? hostCandidate
            let scheme = isLocalHostOrPrivateNetwork(bareHost) ? "http" : "https"
            trimmed = "\(scheme)://\(trimmed)"
        }
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            return nil
        }
        components.scheme = scheme
        components.host = host.lowercased()
        while components.path.hasSuffix("/") && components.path != "/" {
            components.path.removeLast()
        }
        if components.path == "/" {
            components.path = ""
        }
        return components.url
    }

    nonisolated static func isLocalHostOrPrivateNetwork(_ host: String) -> Bool {
        let lower = host.lowercased()
        if lower == "localhost" || lower == "127.0.0.1" || lower == "::1" || lower.hasSuffix(".local") {
            return true
        }
        let octets = lower.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else {
            return false
        }
        if octets[0] == 10 { return true }
        if octets[0] == 192 && octets[1] == 168 { return true }
        if octets[0] == 172 && (16...31).contains(octets[1]) { return true }
        return false
    }

    nonisolated static func isPlainHTTPNonLocal(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "http" else { return false }
        let host = url.host ?? ""
        return !isLocalHostOrPrivateNetwork(host)
    }

    /// 将相对媒体/字幕路径解析为针对当前自建服务器地址的绝对 URL（保留反代子路径并兜底未转义字符）。
    nonisolated static func resolveURLString(_ raw: String, against baseURL: URL?) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let parsed = URL(string: trimmed), parsed.scheme != nil {
            return parsed
        }
        guard let baseURL else {
            if let direct = URL(string: trimmed) { return direct }
            if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                return URL(string: encoded)
            }
            return nil
        }
        var normalized = trimmed
        if normalized.hasPrefix("/") {
            let basePath = baseURL.path
            if !basePath.isEmpty && basePath != "/" {
                let cleanBasePath = basePath.hasSuffix("/") ? String(basePath.dropLast()) : basePath
                if !normalized.hasPrefix(cleanBasePath + "/") && normalized != cleanBasePath {
                    normalized = cleanBasePath + normalized
                }
            }
        }
        if let resolved = URL(string: normalized, relativeTo: baseURL)?.absoluteURL {
            return resolved
        }
        if let encoded = normalized.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            return URL(string: encoded, relativeTo: baseURL)?.absoluteURL
        }
        return nil
    }

    nonisolated static func badgeMonogram(name: String, host: String) -> String {
        let candidate = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = candidate.isEmpty ? host : candidate
        let chars = source.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
        let prefix = String(String.UnicodeScalarView(chars.prefix(2)))
        return prefix.isEmpty ? "KH" : prefix.uppercased()
    }

    // MARK: - 持久化

    private static func tokenKeychainAccount(_ id: UUID) -> String {
        "token.\(id.uuidString)"
    }

    private static func cookieKeychainAccount(_ id: UUID) -> String {
        "cookie.\(id.uuidString)"
    }

    private func saveProfiles() {
        guard let data = try? JSONEncoder().encode(servers) else { return }
        defaults.set(data, forKey: Self.serversStorageKey)
    }

    private func savePlaylistCounts() {
        let raw = Dictionary(uniqueKeysWithValues: ownedPlaylistCountByServer.map { ($0.key.uuidString, $0.value) })
        defaults.set(raw, forKey: Self.playlistCountsStorageKey)
    }

    private static func loadPlaylistCounts(from defaults: UserDefaults) -> [UUID: Int] {
        guard let raw = defaults.dictionary(forKey: Self.playlistCountsStorageKey) as? [String: Int] else {
            return [:]
        }
        var result: [UUID: Int] = [:]
        for (key, value) in raw {
            if let uuid = UUID(uuidString: key) {
                result[uuid] = max(0, value)
            }
        }
        return result
    }

    private static func loadProfiles(from defaults: UserDefaults) -> [SelfHostedServerProfile] {
        guard let data = defaults.data(forKey: Self.serversStorageKey),
              let decoded = try? JSONDecoder().decode([SelfHostedServerProfile].self, from: data) else {
            return []
        }
        return decoded
    }
}
