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

    private(set) var navigationStack: [DirectoryCrumb] = []
    var draftKeyword: String = ""
    var submittedKeyword: String = ""

    var items: [SelfHostedDirectoryEntry] = []
    var page: Int = 1
    var pageSize: Int = 60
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
        submittedKeyword = ""
        items = []
        totalCount = 0
        await load(page: 1)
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
        let audioEntries = files.filter { $0.asTrackNode()?.isAudio == true }
        let tracks = audioEntries.compactMap {
            $0.toAudioTrack(baseURL: baseURL, mediaRoute: route, directoryFolderName: currentFolderName)
        }
        guard !tracks.isEmpty else { return nil }
        let targetHash = selectedEntry.hash ?? selectedEntry.path
        let startIdx = tracks.firstIndex(where: { $0.hash == targetHash }) ?? 0
        return (tracks, startIdx)
    }

    /// 收集当前自建目录下可连播的视频节点，供全屏分集切换与「只听音频」续播复用。
    func videoEpisodes(for selectedNode: TrackNode) -> (episodes: [NeiroVideoEpisode], initialIndex: Int) {
        let videoNodes = files.compactMap { entry -> TrackNode? in
            guard let node = entry.asTrackNode(), node.isNativelyPlayableVideoFile else { return nil }
            return node
        }
        guard !videoNodes.isEmpty else {
            return ([NeiroVideoEpisode(node: selectedNode)], 0)
        }
        let idx = videoNodes.firstIndex(where: {
            $0.id == selectedNode.id
                || (!(selectedNode.hash ?? "").isEmpty && $0.hash == selectedNode.hash)
                || $0.title == selectedNode.title
        }) ?? 0
        return (videoNodes.map { NeiroVideoEpisode(node: $0) }, idx)
    }

    /// 为自建目录可播视频构造「只听音频」连续队列。
    func videoAudioOnlyPlaybackQueue(for node: TrackNode) -> (tracks: [AudioTrack], startIndex: Int)? {
        let baseURL = api.client.effectiveBaseURL
        let route = api.client.preferredMediaRoute
        let videoEntries = files.filter { $0.asTrackNode()?.isNativelyPlayableVideoFile == true }
        let tracks = videoEntries.compactMap {
            $0.toAudioTrack(
                baseURL: baseURL,
                mediaRoute: route,
                directoryFolderName: currentFolderName,
                allowsPlayableVideo: true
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
                response = try await api.getSelfHostedDirectories(path: currentPath, page: page, pageSize: pageSize)
            } else {
                response = try await api.searchSelfHostedDirectories(keyword: trimmedQuery, page: page, pageSize: pageSize)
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
        items = response.items
        totalCount = response.pagination.totalCount
        if syncPageSize && response.pagination.pageSize > 0 {
            pageSize = response.pagination.pageSize
        }
        page = max(1, response.pagination.currentPage)
        hasLoadedOnce = true
    }
}
