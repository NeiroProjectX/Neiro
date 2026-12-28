import Foundation
import Observation

/// 驱动兼容目录协议的自建服务器首页目录页签（通用多级文件夹 + 文件混排浏览）。
@Observable
@MainActor
final class SelfHostedDirectoryViewModel {
    struct DirectoryCrumb: Equatable, Hashable, Sendable {
        let path: String
        let name: String
    }

    static let defaultPageSize = 60

    private(set) var navigationStack: [DirectoryCrumb] = []
    var draftKeyword: String = ""
    var submittedKeyword: String = ""

    var items: [SelfHostedDirectoryEntry] = []
    var page: Int = 1
    var pageSize: Int = SelfHostedDirectoryViewModel.defaultPageSize
    var totalCount: Int = 0
    var isLoading: Bool = false
    /// 命中本地目录快照后在后台静默刷新的标记，避免列表整块变暗闪烁。
    private(set) var isRefreshingFromSnapshot: Bool = false
    var hasLoadedOnce: Bool = false
    var error: String?

    let api: AsmrAPI
    private let snapshotStore: CatalogSnapshotStore?
    private var memoryPages: [CatalogSnapshotStore.DirectoryKey: SelfHostedDirectoryResponse] = [:]
    private var requestGeneration: UInt64 = 0

    init(api: AsmrAPI, snapshotStore: CatalogSnapshotStore? = .shared) {
        self.api = api
        self.snapshotStore = snapshotStore
    }

    var currentPath: String {
        navigationStack.last?.path ?? ""
    }

    var totalPages: Int {
        Pagination.pageCount(totalCount: totalCount, pageSize: pageSize)
    }

    var isSearching: Bool {
        !submittedKeyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var currentFolderName: String? {
        navigationStack.last?.name
    }

    var breadcrumbPath: [String] {
        navigationStack.map(\.name)
    }

    var folders: [SelfHostedDirectoryEntry] {
        items.filter(\.isFolder)
    }

    var files: [SelfHostedDirectoryEntry] {
        items.filter { !$0.isFolder }
    }

    func loadInitialIfNeeded() async {
        guard !hasLoadedOnce && !isLoading else { return }
        await load(page: 1, bypassSnapshot: false)
    }

    func reload() async {
        await load(page: page, bypassSnapshot: true)
    }

    /// 跨设置收藏、进度、播放列表或继续收听跳转到指定自建目录，恢复完整面包屑并拉取目录内容。
    func navigateToDirectory(rawWorkKey: String, directoryPath: String, forceRefresh: Bool = true) async {
        draftKeyword = ""
        submittedKeyword = ""
        error = nil
        let trimmedRaw = rawWorkKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRoot = trimmedRaw.isEmpty || trimmedRaw == "root" || trimmedRaw == "/"
        if isRoot {
            navigationStack = []
        } else {
            let names = directoryPath
                .components(separatedBy: " / ")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let segments = trimmedRaw
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .split(separator: "/")
                .map(String.init)
            if !names.isEmpty && segments.count == names.count {
                let prefix = trimmedRaw.hasPrefix("/") ? "/" : ""
                navigationStack = segments.indices.map { index in
                    DirectoryCrumb(
                        path: prefix + segments[0...index].joined(separator: "/"),
                        name: names[index]
                    )
                }
            } else if segments.count > 1 {
                let prefix = trimmedRaw.hasPrefix("/") ? "/" : ""
                let leafName = names.last ?? segments[segments.count - 1]
                navigationStack = segments.indices.map { index in
                    DirectoryCrumb(
                        path: prefix + segments[0...index].joined(separator: "/"),
                        name: index == segments.count - 1 ? leafName : segments[index]
                    )
                }
            } else {
                let displayName = names.last ?? (segments.last ?? trimmedRaw)
                navigationStack = [DirectoryCrumb(path: trimmedRaw, name: displayName)]
            }
        }
        if !applyCachedDirectoryPageIfAvailable(path: currentPath, page: 1) {
            items = []
            totalCount = 0
        }
        await load(page: 1, bypassSnapshot: forceRefresh)
    }

    func openFolder(_ entry: SelfHostedDirectoryEntry) async {
        guard entry.isFolder else { return }
        submittedKeyword = ""
        draftKeyword = ""
        let targetPath = entry.path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetPath.isEmpty else {
            await goToRoot()
            return
        }
        if navigationStack.last?.path != targetPath {
            navigationStack.append(DirectoryCrumb(path: targetPath, name: entry.name))
        }
        if !applyCachedDirectoryPageIfAvailable(path: targetPath, page: 1) {
            items = []
            totalCount = 0
        }
        await load(page: 1)
    }

    func navigateToCrumb(at index: Int) async {
        guard navigationStack.indices.contains(index) else { return }
        let alreadyAtTarget = (index == navigationStack.count - 1) && !isSearching
        guard !alreadyAtTarget else { return }
        submittedKeyword = ""
        draftKeyword = ""
        navigationStack = Array(navigationStack.prefix(index + 1))
        if !applyCachedDirectoryPageIfAvailable(path: currentPath, page: 1) {
            items = []
            totalCount = 0
        }
        await load(page: 1)
    }

    func navigateUp() async {
        if navigationStack.count > 1 {
            await navigateToCrumb(at: navigationStack.count - 2)
        } else {
            await goToRoot()
        }
    }

    func goToRoot() async {
        guard !navigationStack.isEmpty || isSearching else { return }
        submittedKeyword = ""
        draftKeyword = ""
        navigationStack = []
        if !applyCachedDirectoryPageIfAvailable(path: "", page: 1) {
            items = []
            totalCount = 0
        }
        await load(page: 1)
    }

    func submitSearch() async {
        let trimmed = draftKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
        submittedKeyword = trimmed
        items = []
        totalCount = 0
        if trimmed.isEmpty {
            await load(page: 1)
        } else {
            await load(page: 1)
        }
    }

    func clearSearch() async {
        draftKeyword = ""
        guard isSearching else { return }
        isLoading = true
        error = nil
        submittedKeyword = ""
        items = []
        totalCount = 0
        await load(page: 1)
    }

    /// 翻页确认时同步应用目标页快照或置入骨架加载态，避免回到顶部先闪现旧页列表。
    func beginPageTransition(to targetPage: Int) {
        let clamped = min(max(1, targetPage), max(1, totalPages))
        error = nil
        page = clamped
        isLoading = true
        if isSearching || !applyCachedDirectoryPageIfAvailable(path: currentPath, page: clamped) {
            isRefreshingFromSnapshot = false
        }
    }

    func goToPage(_ targetPage: Int) async {
        let clamped = min(max(1, targetPage), max(1, totalPages))
        await load(page: clamped)
    }

    func changePageSize(_ newSize: Int) async {
        guard newSize > 0 else { return }
        pageSize = newSize
        await load(page: 1)
    }

    func reset() {
        requestGeneration &+= 1
        navigationStack = []
        draftKeyword = ""
        submittedKeyword = ""
        items = []
        page = 1
        pageSize = Self.defaultPageSize
        totalCount = 0
        isLoading = false
        isRefreshingFromSnapshot = false
        hasLoadedOnce = false
        error = nil
        memoryPages.removeAll()
    }

    func playbackQueue(for selectedEntry: SelfHostedDirectoryEntry) -> (tracks: [AudioTrack], startIndex: Int)? {
        let baseURL = api.client.effectiveBaseURL
        let route = api.client.preferredMediaRoute
        let serverID = SelfHostedServerStore.shared.routeOverride(forURL: baseURL)?.serverID
            ?? SelfHostedServerStore.shared.activeServer?.id
        let audioEntries = files.filter { $0.asTrackNode()?.isAudio == true }
        let key = currentPath.isEmpty ? "root" : currentPath
        let tracks = audioEntries.compactMap {
            $0.toAudioTrack(
                baseURL: baseURL,
                mediaRoute: route,
                directoryFolderName: currentFolderName,
                directoryKey: key,
                selfHostedServerID: serverID
            )
        }
        guard !tracks.isEmpty else { return nil }
        let targetHash = selectedEntry.hash ?? selectedEntry.path
        let startIdx = tracks.firstIndex(where: { $0.hash == targetHash }) ?? 0
        return (tracks, startIdx)
    }

    /// 收集当前自建目录下可连播的视频节点，供全屏分集切换与「只听音频」续播复用。
    func videoEpisodes(for selectedNode: TrackNode) -> (episodes: [NeiroVideoEpisode], initialIndex: Int) {
        let baseURL = api.client.effectiveBaseURL
        let route = api.client.preferredMediaRoute
        let serverID = SelfHostedServerStore.shared.routeOverride(forURL: baseURL)?.serverID
            ?? SelfHostedServerStore.shared.activeServer?.id
        let key = currentPath.isEmpty ? "root" : currentPath
        let videoEntries = files.filter { $0.asTrackNode()?.isNativelyPlayableVideoFile == true }
        let paired: [(node: TrackNode, track: AudioTrack?)] = videoEntries.compactMap { entry in
            guard let node = entry.asTrackNode() else { return nil }
            let track = entry.toAudioTrack(
                baseURL: baseURL,
                mediaRoute: route,
                directoryFolderName: currentFolderName,
                directoryKey: key,
                allowsPlayableVideo: true,
                selfHostedServerID: serverID
            )
            return (node, track)
        }
        guard !paired.isEmpty else {
            return ([NeiroVideoEpisode(node: selectedNode)], 0)
        }
        let idx = paired.firstIndex(where: {
            $0.node.id == selectedNode.id
                || (!(selectedNode.hash ?? "").isEmpty && $0.node.hash == selectedNode.hash)
                || $0.node.title == selectedNode.title
        }) ?? 0
        return (paired.map { NeiroVideoEpisode(node: $0.node, trackingTrack: $0.track) }, idx)
    }

    /// 为自建目录可播视频构造「只听音频」连续队列。
    func videoAudioOnlyPlaybackQueue(for node: TrackNode) -> (tracks: [AudioTrack], startIndex: Int)? {
        let baseURL = api.client.effectiveBaseURL
        let route = api.client.preferredMediaRoute
        let serverID = SelfHostedServerStore.shared.routeOverride(forURL: baseURL)?.serverID
            ?? SelfHostedServerStore.shared.activeServer?.id
        let videoEntries = files.filter { $0.asTrackNode()?.isNativelyPlayableVideoFile == true }
        let key = currentPath.isEmpty ? "root" : currentPath
        let tracks = videoEntries.compactMap {
            $0.toAudioTrack(
                baseURL: baseURL,
                mediaRoute: route,
                directoryFolderName: currentFolderName,
                directoryKey: key,
                allowsPlayableVideo: true,
                selfHostedServerID: serverID
            )
        }
        guard !tracks.isEmpty else { return nil }
        let targetHash = node.hash ?? ""
        let startIdx = tracks.firstIndex(where: {
            (!targetHash.isEmpty && $0.hash == targetHash) || $0.title == node.title
        }) ?? 0
        return (tracks, startIdx)
    }

    private func applyCachedDirectoryPageIfAvailable(path: String, page targetPage: Int) -> Bool {
        let key = CatalogSnapshotStore.DirectoryKey(
            scopeKey: CatalogSnapshotStore.scopeKey(for: api.client),
            path: path,
            page: max(1, targetPage),
            pageSize: pageSize
        )
        guard let cached = memoryPages[key] ?? snapshotStore?.directorySnapshot(for: key) else {
            return false
        }
        applyDirectoryResponse(cached, syncPageSize: false)
        isRefreshingFromSnapshot = true
        return true
    }

    private func load(page targetPage: Int, bypassSnapshot: Bool = false) async {
        requestGeneration &+= 1
        let gen = requestGeneration
        isLoading = true
        isRefreshingFromSnapshot = false
        error = nil
        page = max(1, targetPage)
        let trimmedQuery = submittedKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let directoryKey: CatalogSnapshotStore.DirectoryKey? = trimmedQuery.isEmpty
            ? CatalogSnapshotStore.DirectoryKey(
                scopeKey: CatalogSnapshotStore.scopeKey(for: api.client),
                path: currentPath,
                page: page,
                pageSize: pageSize
            )
            : nil
        if bypassSnapshot {
            let scope = CatalogSnapshotStore.scopeKey(for: api.client)
            snapshotStore?.clearScope(scopeKey: scope)
            memoryPages = memoryPages.filter { $0.key.scopeKey != scope }
        }
        if !bypassSnapshot,
           let directoryKey,
           let cached = memoryPages[directoryKey] ?? snapshotStore?.directorySnapshot(for: directoryKey) {
            applyDirectoryResponse(cached, syncPageSize: false)
            isRefreshingFromSnapshot = true
        }
        defer {
            if gen == requestGeneration {
                isLoading = false
                isRefreshingFromSnapshot = false
            }
        }
        do {
            let response: SelfHostedDirectoryResponse
            if trimmedQuery.isEmpty {
                response = try await api.getSelfHostedDirectories(path: currentPath, page: page, pageSize: pageSize, ignoresLocalCache: bypassSnapshot)
            } else {
                response = try await api.searchSelfHostedDirectories(keyword: trimmedQuery, page: page, pageSize: pageSize, ignoresLocalCache: bypassSnapshot)
            }
            guard gen == requestGeneration else { return }
            try Task.checkCancellation()
            applyDirectoryResponse(response, syncPageSize: true)
            if let directoryKey {
                memoryPages[directoryKey] = response
                snapshotStore?.saveDirectorySnapshot(response, for: directoryKey)
                if response.pagination.pageSize > 0, response.pagination.pageSize != directoryKey.pageSize {
                    let serverSizedKey = CatalogSnapshotStore.DirectoryKey(
                        scopeKey: directoryKey.scopeKey,
                        path: directoryKey.path,
                        page: directoryKey.page,
                        pageSize: response.pagination.pageSize
                    )
                    memoryPages[serverSizedKey] = response
                    snapshotStore?.saveDirectorySnapshot(response, for: serverSizedKey)
                }
            }
        } catch {
            guard gen == requestGeneration, !Task.isCancelled, !(error is CancellationError) else { return }
            self.error = NetworkErrorText.message(for: error)
            hasLoadedOnce = true
        }
    }

    private func applyDirectoryResponse(_ response: SelfHostedDirectoryResponse, syncPageSize: Bool) {
        let unchanged = !items.isEmpty && items == response.items && totalCount == response.pagination.totalCount
        if !unchanged {
            items = response.items
            totalCount = response.pagination.totalCount
        }
        if syncPageSize && response.pagination.pageSize > 0 {
            pageSize = response.pagination.pageSize
        }
        page = max(1, response.pagination.currentPage)
        hasLoadedOnce = true
    }
}
