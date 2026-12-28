import Foundation

/// 首页作品分页、自建目录树与作品详情的轻量化本地快照缓存（SWR：本地瞬时命中与后台静默更新）。
/// 快照统一落在 `Caches/neiro/catalog_snapshots`，按来源作用域隔离并受条目数与有效期约束。
@MainActor
final class CatalogSnapshotStore {
    static let shared = CatalogSnapshotStore()

    nonisolated static let defaultMaxAgeSeconds: TimeInterval = 7 * 86_400
    private nonisolated static let maximumEnvelopeBytes = 8 * 1024 * 1024
    private static let maxHomeEntries = 24
    private static let maxDirectoryEntries = 40
    private static let maxWorkDetailEntries = 40

    struct HomeFeedKey: Codable, Hashable, Sendable {
        let scopeKey: String
        let feedRawValue: String
        let orderRawValue: String
        let sortRawValue: String
        let subtitleOnly: Bool
        let page: Int
        let pageSize: Int
    }

    struct HomeFeedEntry: Codable, Sendable {
        let key: HomeFeedKey
        let response: WorksResponse
        var savedAt: Date
    }

    struct DirectoryKey: Codable, Hashable, Sendable {
        let scopeKey: String
        let path: String
        let page: Int
        let pageSize: Int
    }

    struct DirectoryEntry: Codable, Sendable {
        let key: DirectoryKey
        let response: SelfHostedDirectoryResponse
        var savedAt: Date
    }

    struct WorkDetailKey: Codable, Hashable, Sendable {
        let scopeKey: String
        let workID: Int
    }

    struct WorkDetailEntry: Codable, Sendable {
        let key: WorkDetailKey
        let work: Work
        let tracks: [TrackNode]
        var savedAt: Date
    }

    private struct Envelope: Codable, Sendable {
        let version: Int
        var homeEntries: [HomeFeedEntry]
        var directoryEntries: [DirectoryEntry]
        var workDetailEntries: [WorkDetailEntry]
    }

    private let directoryURL: URL?
    private let fileManager: FileManager
    private let now: () -> Date
    private let maxAgeSeconds: TimeInterval

    private var didLoad = false
    private var homeByKey: [HomeFeedKey: HomeFeedEntry] = [:]
    private var directoryByKey: [DirectoryKey: DirectoryEntry] = [:]
    private var detailByKey: [WorkDetailKey: WorkDetailEntry] = [:]
    private var pendingPersistTask: Task<Void, Never>?
    private var activeWriteTask: Task<Void, Never>?
    private var persistGeneration: UInt64 = 0

    private var snapshotFileURL: URL? {
        directoryURL?.appendingPathComponent("catalog_snapshots_v1.json", isDirectory: false)
    }

    init(
        directoryURL: URL? = CatalogSnapshotStore.defaultDirectoryURL(),
        fileManager: FileManager = .default,
        maxAgeSeconds: TimeInterval = CatalogSnapshotStore.defaultMaxAgeSeconds,
        now: @escaping () -> Date = { Date() }
    ) {
        self.directoryURL = directoryURL
        self.fileManager = fileManager
        self.maxAgeSeconds = maxAgeSeconds
        self.now = now
    }

    nonisolated static func defaultDirectoryURL(fileManager: FileManager = .default) -> URL? {
        guard let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return caches
            .appendingPathComponent("neiro", isDirectory: true)
            .appendingPathComponent("catalog_snapshots", isDirectory: true)
    }

    /// 构造包含服务器与基址信息的隔离作用域，防止切服、切号或测试桩之间串显旧列表。
    /// 主站多镜像共用同一数据源，统一归一化为共享簇标识，避免测速切换镜像导致快照失效。
    static func scopeKey(for client: APIClient, accountKey: String? = nil) -> String {
        let endpoint = client.effectiveBaseURL
        let scheme = endpoint.scheme?.lowercased() ?? "https"
        let host = endpoint.host?.lowercased() ?? "unknown"
        let port = endpoint.port ?? (scheme == "https" ? 443 : 80)
        if let activeServer = SelfHostedServerStore.shared.activeServer,
           SelfHostedServerStore.shared.isSelfHostedActive {
            return "selfhosted:\(activeServer.id.uuidString)|\(scheme)://\(host):\(port)"
        }
        let isOfficialCluster = EndpointID.allEndpoints.contains {
            $0.host?.caseInsensitiveCompare(host) == .orderedSame
        }
        let origin = isOfficialCluster ? "asmr-one-cluster" : "\(scheme)://\(host):\(port)"
        let accountSegment = (accountKey?.isEmpty == false ? accountKey! : "guest")
        return "official:\(accountSegment)|\(origin)"
    }

    /// 按显式来源路由计算快照作用域，保证播放器跨站打开作品详情时不会复用错站点的缓存。
    static func scopeKey(for client: APIClient, originRoute: APIOriginRoute?, accountKey: String? = nil) -> String {
        switch originRoute {
        case .selfHosted(let routeOverride):
            let endpoint = routeOverride.baseURL
            let scheme = endpoint.scheme?.lowercased() ?? "https"
            let host = endpoint.host?.lowercased() ?? "unknown"
            let port = endpoint.port ?? (scheme == "https" ? 443 : 80)
            return "selfhosted:\(routeOverride.serverID.uuidString)|\(scheme)://\(host):\(port)"
        case .official:
            let endpoint = client.effectiveBaseURL(for: .official)
            let scheme = endpoint.scheme?.lowercased() ?? "https"
            let host = endpoint.host?.lowercased() ?? "unknown"
            let port = endpoint.port ?? (scheme == "https" ? 443 : 80)
            let isOfficialCluster = EndpointID.allEndpoints.contains {
                $0.host?.caseInsensitiveCompare(host) == .orderedSame
            }
            let origin = isOfficialCluster ? "asmr-one-cluster" : "\(scheme)://\(host):\(port)"
            let accountSegment = (accountKey?.isEmpty == false ? accountKey! : "guest")
            return "official:\(accountSegment)|\(origin)"
        case nil:
            return scopeKey(for: client, accountKey: accountKey)
        }
    }

    // MARK: - 首页分页快照

    func homeSnapshot(for key: HomeFeedKey) -> WorksResponse? {
        loadIfNeeded()
        guard let entry = homeByKey[key] else { return nil }
        guard !isExpired(entry.savedAt) else {
            homeByKey.removeValue(forKey: key)
            schedulePersist()
            return nil
        }
        return entry.response
    }

    func saveHomeSnapshot(_ response: WorksResponse, for key: HomeFeedKey) {
        // 随机排序与本地导入页签不写入浏览快照，确保随机探索每次换批、本地始终读实时文件库。
        guard key.feedRawValue != HomeFeed.local.rawValue,
              key.feedRawValue != HomeFeed.personalized.rawValue,
              key.orderRawValue != WorkOrder.random.rawValue else {
            return
        }
        loadIfNeeded()
        homeByKey[key] = HomeFeedEntry(key: key, response: response, savedAt: now())
        trimHomeEntriesIfNeeded()
        schedulePersist()
    }

    // MARK: - 自建目录快照

    func directorySnapshot(for key: DirectoryKey) -> SelfHostedDirectoryResponse? {
        loadIfNeeded()
        guard let entry = directoryByKey[key] else { return nil }
        guard !isExpired(entry.savedAt) else {
            directoryByKey.removeValue(forKey: key)
            schedulePersist()
            return nil
        }
        return entry.response
    }

    func saveDirectorySnapshot(_ response: SelfHostedDirectoryResponse, for key: DirectoryKey) {
        loadIfNeeded()
        directoryByKey[key] = DirectoryEntry(key: key, response: response, savedAt: now())
        trimDirectoryEntriesIfNeeded()
        schedulePersist()
    }

    func removeDirectorySnapshots(scopeKey: String) {
        loadIfNeeded()
        let before = directoryByKey.count
        directoryByKey = directoryByKey.filter { $0.key.scopeKey != scopeKey }
        if directoryByKey.count != before {
            schedulePersist()
        }
    }

    // MARK: - 作品详情与文件树快照

    func workDetailSnapshot(for key: WorkDetailKey) -> (work: Work, tracks: [TrackNode])? {
        loadIfNeeded()
        guard let entry = detailByKey[key] else { return nil }
        guard !isExpired(entry.savedAt) else {
            detailByKey.removeValue(forKey: key)
            schedulePersist()
            return nil
        }
        return (entry.work, entry.tracks)
    }

    func saveWorkDetailSnapshot(work: Work, tracks: [TrackNode], for key: WorkDetailKey) {
        guard key.workID > 0, work.sourceMount == nil, !work.isLocalImported else { return }
        loadIfNeeded()
        detailByKey[key] = WorkDetailEntry(key: key, work: work, tracks: tracks, savedAt: now())
        trimWorkDetailEntriesIfNeeded()
        schedulePersist()
    }

    /// 作品在服务端确认 404/410 移除后，同步清掉其详情与列表快照中的残留引用。
    func removeWorkSnapshots(workID: Int, scopeKey: String? = nil) {
        guard workID > 0 else { return }
        loadIfNeeded()
        var changed = false

        let detailKeysToRemove = detailByKey.keys.filter { key in
            key.workID == workID && (scopeKey == nil || key.scopeKey == scopeKey)
        }
        for key in detailKeysToRemove {
            detailByKey.removeValue(forKey: key)
            changed = true
        }

        for (key, entry) in homeByKey {
            if let scopeKey, key.scopeKey != scopeKey { continue }
            let filteredWorks = entry.response.works.filter { $0.id != workID }
            if filteredWorks.count != entry.response.works.count {
                let updatedPagination = Pagination(
                    currentPage: entry.response.pagination.currentPage,
                    pageSize: entry.response.pagination.pageSize,
                    totalCount: max(0, entry.response.pagination.totalCount - (entry.response.works.count - filteredWorks.count))
                )
                homeByKey[key] = HomeFeedEntry(
                    key: key,
                    response: WorksResponse(works: filteredWorks, pagination: updatedPagination),
                    savedAt: entry.savedAt
                )
                changed = true
            }
        }

        if changed {
            schedulePersist()
        }
    }

    /// 清理指定作用域下的全部列表、目录与作品详情快照，供站点整页强制刷新使用。
    func clearScope(scopeKey: String) {
        loadIfNeeded()
        var changed = false
        for key in Array(homeByKey.keys) where key.scopeKey == scopeKey {
            homeByKey.removeValue(forKey: key)
            changed = true
        }
        for key in Array(directoryByKey.keys) where key.scopeKey == scopeKey {
            directoryByKey.removeValue(forKey: key)
            changed = true
        }
        for key in Array(detailByKey.keys) where key.scopeKey == scopeKey {
            detailByKey.removeValue(forKey: key)
            changed = true
        }
        if changed {
            schedulePersist()
        }
    }

    func clearAll() {
        didLoad = true
        pendingPersistTask?.cancel()
        pendingPersistTask = nil
        activeWriteTask?.cancel()
        activeWriteTask = nil
        persistGeneration &+= 1
        homeByKey.removeAll()
        directoryByKey.removeAll()
        detailByKey.removeAll()
        if let fileURL = snapshotFileURL {
            try? fileManager.removeItem(at: fileURL)
        }
    }

    // MARK: - 读写与淘汰

    private func isExpired(_ date: Date) -> Bool {
        let age = now().timeIntervalSince(date)
        return !age.isFinite || age < 0 || age > maxAgeSeconds
    }

    private func loadIfNeeded() {
        guard !didLoad else { return }
        didLoad = true
        guard let fileURL = snapshotFileURL,
              fileManager.fileExists(atPath: fileURL.path) else {
            return
        }
        if let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? NSNumber,
           size.intValue > Self.maximumEnvelopeBytes {
            try? fileManager.removeItem(at: fileURL)
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe),
              let envelope = try? decoder.decode(Envelope.self, from: data),
              envelope.version == 1 else {
            try? fileManager.removeItem(at: fileURL)
            return
        }
        for entry in envelope.homeEntries where !isExpired(entry.savedAt) {
            homeByKey[entry.key] = entry
        }
        for entry in envelope.directoryEntries where !isExpired(entry.savedAt) {
            directoryByKey[entry.key] = entry
        }
        for entry in envelope.workDetailEntries where !isExpired(entry.savedAt) {
            detailByKey[entry.key] = entry
        }
        trimHomeEntriesIfNeeded()
        trimDirectoryEntriesIfNeeded()
        trimWorkDetailEntriesIfNeeded()
    }

    private func trimHomeEntriesIfNeeded() {
        guard homeByKey.count > Self.maxHomeEntries else { return }
        let sorted = homeByKey.values.sorted { $0.savedAt > $1.savedAt }.prefix(Self.maxHomeEntries)
        homeByKey = Dictionary(uniqueKeysWithValues: sorted.map { ($0.key, $0) })
    }

    private func trimDirectoryEntriesIfNeeded() {
        guard directoryByKey.count > Self.maxDirectoryEntries else { return }
        let sorted = directoryByKey.values.sorted { $0.savedAt > $1.savedAt }.prefix(Self.maxDirectoryEntries)
        directoryByKey = Dictionary(uniqueKeysWithValues: sorted.map { ($0.key, $0) })
    }

    private func trimWorkDetailEntriesIfNeeded() {
        guard detailByKey.count > Self.maxWorkDetailEntries else { return }
        let sorted = detailByKey.values.sorted { $0.savedAt > $1.savedAt }.prefix(Self.maxWorkDetailEntries)
        detailByKey = Dictionary(uniqueKeysWithValues: sorted.map { ($0.key, $0) })
    }

    private func schedulePersist() {
        guard snapshotFileURL != nil else { return }
        persistGeneration &+= 1
        let gen = persistGeneration
        pendingPersistTask?.cancel()
        pendingPersistTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled, gen == self.persistGeneration else { return }
            await self.writeSnapshotToDisk(generation: gen)
        }
    }

    /// 供单元测试与显式落盘路径同步写入快照，避免短生命周期测试因防抖延迟漏落盘。
    func flushNow() async {
        persistGeneration &+= 1
        pendingPersistTask?.cancel()
        pendingPersistTask = nil
        await writeSnapshotToDisk(generation: persistGeneration)
    }

    private func writeSnapshotToDisk(generation: UInt64) async {
        let previousWrite = activeWriteTask
        let currentWrite = Task { @MainActor [weak self] in
            _ = await previousWrite?.value
            guard let self,
                  !Task.isCancelled,
                  generation == self.persistGeneration,
                  let fileURL = self.snapshotFileURL,
                  let dirURL = self.directoryURL else {
                return
            }
            let envelope = Envelope(
                version: 1,
                homeEntries: Array(self.homeByKey.values),
                directoryEntries: Array(self.directoryByKey.values),
                workDetailEntries: Array(self.detailByKey.values)
            )
            let maxBytes = Self.maximumEnvelopeBytes
            let encoderTask = Task.detached(priority: .utility) { [fileURL, dirURL, envelope, maxBytes] in
                guard !Task.isCancelled else { return }
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                guard let data = try? encoder.encode(envelope),
                      data.count <= maxBytes,
                      !Task.isCancelled else {
                    return
                }
                let fm = FileManager.default
                try? fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
                try? data.write(to: fileURL, options: .atomic)
            }
            await withTaskCancellationHandler {
                await encoderTask.value
            } onCancel: {
                encoderTask.cancel()
            }
        }
        activeWriteTask = currentWrite
        await currentWrite.value
    }
}
