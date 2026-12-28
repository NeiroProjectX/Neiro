import Foundation
import Observation

/// 按账户加载个性化推荐，并动态发现 marked 列表；推荐状态不替代权威作品归属查询。
@Observable
@MainActor
final class RecommendationService {
    enum State: Equatable {
        case idle
        case loading
        case loaded
        case error(String)
        case unavailable
    }

    /// marked 系统列表发现状态。
    enum DiscoverState: Equatable {
        case idle
        case discovering
        case discovered
        case notFound
        case error
    }

    static let markedPlaylistName = "__SYS_PLAYLIST_MARKED"

    // MARK: - 状态

    private(set) var works: [Work] = []
    private(set) var state: State = .idle
    private(set) var currentPage: Int = 1
    private(set) var totalCount: Int = 0
    private(set) var pageSize: Int = 20
    private(set) var coverURLs: [Int: URL] = [:]
    private(set) var markedPlaylistId: String?
    private(set) var markedDiscoverState: DiscoverState = .idle

    var totalPages: Int {
        Pagination.pageCount(totalCount: totalCount, pageSize: pageSize)
    }

    /// 是否可展示个性化推荐（官方登录且 recommenderUuid 非空，自建服务器禁用）。
    var isAvailable: Bool { recommenderUuid != nil }

    /// restoring 也可能表示离线验证失败，界面须结合 auth.isOffline 提供重试。
    var isAwaitingAuthentication: Bool {
        !auth.isSelfHostedCloudSession && (auth.state == .restoring || auth.state == .authenticating)
    }

    // MARK: - 依赖

    private let api: AsmrAPI
    private let auth: AuthSession
    private let defaults: UserDefaults

    private var accountKey: String?
    /// 单调递增会话代次（账户边界递增，永不重置）。
    private var sessionGeneration = 0
    /// 列表请求代次（翻页/刷新丢弃旧响应）。
    private var requestGeneration = 0
    private var markedGeneration = 0
    private var loadedSubtitle: Int?
    private var isSyncing = false
    private var needsResync = false

    init(api: AsmrAPI, auth: AuthSession, defaults: UserDefaults = .standard) {
        self.api = api
        self.auth = auth
        self.defaults = defaults
        self.pageSize = InteractionPreferences.defaultHomePageSize(defaults: defaults)
    }

    // MARK: - 账户生命周期

    /// 同步账户并发现 marked 列表；退出时清空缓存，同步期间收到身份变化后重新同步。
    func ensureSynced() async {
        syncAccountState()
        if isSyncing {
            needsResync = true
            return
        }
        isSyncing = true
        defer { isSyncing = false }
        repeat {
            needsResync = false
            await syncOnce()
        } while needsResync
    }

    private func syncOnce() async {
        syncAccountState()
        guard isAvailable else { return }
        let key = accountIdentity
        if markedPlaylistId == nil,
           markedDiscoverState != .discovering,
           markedDiscoverState != .discovered {
            await discoverMarkedPlaylist()
            if accountIdentity != key { needsResync = true }
        }
    }

    /// 在任何网络等待之前绑定身份，避免迟到的生命周期同步清掉刚发出的推荐请求。
    private func syncAccountState() {
        let key = accountIdentity
        if key != accountKey {
            clearCaches()
            accountKey = key
        }
        if isAwaitingAuthentication {
            state = .idle
        } else if !isAvailable {
            state = .unavailable
        }
    }

    // MARK: - 推荐 API

    /// 自动进入页面时保留相同账户和筛选下的成功结果；手动刷新仍可强制请求。
    func loadFirstIfNeeded(subtitle: Int) async {
        syncAccountState()
        guard state != .loaded || loadedSubtitle != subtitle else { return }
        await loadFirst(subtitle: subtitle)
    }

    /// 加载第一页；只有请求代次和账户身份仍有效时才提交结果。
    func loadFirst(subtitle: Int) async {
        syncAccountState()
        guard !isAwaitingAuthentication else { return }
        guard let uuid = recommenderUuid else {
            state = .unavailable
            return
        }
        requestGeneration += 1
        let gen = requestGeneration
        let token = sessionGeneration
        let startIdentity = accountIdentity
        let previousPage = currentPage
        state = .loading
        currentPage = 1
        let withStatus = markedPlaylistId.map { [$0] } ?? []
        do {
            let resp = try await api.recommendForUser(
                recommenderUuid: uuid,
                page: 1,
                pageSize: pageSize,
                subtitle: subtitle,
                withPlaylistStatus: withStatus
            )
            guard gen == requestGeneration, isStillCurrent(token: token, identity: startIdentity) else { return }
            try Task.checkCancellation()
            applyResponse(resp, subtitle: subtitle)
            state = .loaded
        } catch {
            guard gen == requestGeneration, isStillCurrent(token: token, identity: startIdentity) else { return }
            currentPage = previousPage
            if error is CancellationError || Task.isCancelled {
                state = works.isEmpty ? .idle : .loaded
            } else {
                state = .error(friendlyError(error))
            }
        }
    }

    /// 翻页确认时在置顶前同步置为加载态，消除滚回顶部时的旧页闪现。
    func beginPageTransition() {
        syncAccountState()
        guard !isAwaitingAuthentication, recommenderUuid != nil else { return }
        state = .loading
    }

    /// 替换为指定页；请求失败时恢复页码并保留已展示作品。
    func goToPage(_ page: Int, subtitle: Int) async {
        syncAccountState()
        guard !isAwaitingAuthentication else { return }
        guard let uuid = recommenderUuid else {
            state = .unavailable
            return
        }
        let target = min(max(1, page), totalPages)
        requestGeneration += 1
        let gen = requestGeneration
        let token = sessionGeneration
        let startIdentity = accountIdentity
        let previousPage = currentPage
        state = .loading
        currentPage = target
        let withStatus = markedPlaylistId.map { [$0] } ?? []
        do {
            let resp = try await api.recommendForUser(
                recommenderUuid: uuid,
                page: target,
                pageSize: pageSize,
                subtitle: subtitle,
                withPlaylistStatus: withStatus
            )
            guard gen == requestGeneration, isStillCurrent(token: token, identity: startIdentity) else { return }
            try Task.checkCancellation()
            applyResponse(resp, subtitle: subtitle)
            state = .loaded
        } catch {
            guard gen == requestGeneration, isStillCurrent(token: token, identity: startIdentity) else { return }
            currentPage = previousPage
            if error is CancellationError || Task.isCancelled {
                state = works.isEmpty ? .idle : .loaded
            } else {
                state = .error(friendlyError(error))
            }
        }
    }

    /// 设置每页条数并重新加载第一页；忽略非正数。
    func changePageSize(_ size: Int, subtitle: Int) async {
        guard size > 0 else {
            if state == .loading { state = works.isEmpty ? .idle : .loaded }
            return
        }
        pageSize = size
        await loadFirst(subtitle: subtitle)
    }

    // MARK: - marked 系统列表发现

    /// 分页查找 `__SYS_PLAYLIST_MARKED` 的 UUID，不硬编码列表标识。
    /// 找不到时推荐仍可加载；账户切换后丢弃旧发现请求的结果。
    func discoverMarkedPlaylist() async {
        markedGeneration += 1
        let gen = markedGeneration
        let token = sessionGeneration
        let startIdentity = accountIdentity
        markedDiscoverState = .discovering

        let pageSize = 50
        var page = 1
        let maxPages = 20  // 限制发现请求总量，未找到时仍允许加载推荐。

        while page <= maxPages {
            do {
                let resp = try await api.getUserPlaylists(page: page, pageSize: pageSize, filterBy: "all")
                guard gen == markedGeneration, isStillCurrent(token: token, identity: startIdentity) else { return }
                if let marked = resp.playlists.first(where: { $0.name == Self.markedPlaylistName }) {
                    markedPlaylistId = marked.id
                    markedDiscoverState = .discovered
                    return
                }
                if !resp.pagination.hasNextPage { break }
                page += 1
            } catch {
                guard gen == markedGeneration, isStillCurrent(token: token, identity: startIdentity) else { return }
                markedDiscoverState = .error
                return
            }
        }
        guard gen == markedGeneration, isStillCurrent(token: token, identity: startIdentity) else { return }
        markedDiscoverState = .notFound
    }

    // MARK: - 内部

    private var recommenderUuid: String? {
        guard !auth.isSelfHostedCloudSession, auth.state == .authenticated else { return nil }
        guard let uuid = auth.user?.recommenderUuid else { return nil }
        let trimmed = uuid.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private var accountIdentity: String? {
        auth.isSelfHostedCloudSession ? "selfhosted" : auth.authenticatedSessionKey
    }

    private func isCurrentSession(_ token: Int) -> Bool {
        token == sessionGeneration
    }

    private func isStillCurrent(token: Int, identity: String?) -> Bool {
        isCurrentSession(token) && accountIdentity == identity
    }

    private func clearCaches() {
        sessionGeneration += 1
        works = []
        state = .idle
        loadedSubtitle = nil
        currentPage = 1
        pageSize = InteractionPreferences.defaultHomePageSize(defaults: defaults)
        totalCount = 0
        coverURLs.removeAll()
        markedPlaylistId = nil
        markedDiscoverState = .idle
        requestGeneration += 1
        markedGeneration += 1
    }

    private func applyResponse(_ resp: WorksResponse, subtitle: Int) {
        loadedSubtitle = subtitle
        works = resp.works
        totalCount = resp.pagination.totalCount
        coverURLs.removeAll()
        cacheCovers(for: resp.works)
    }

    private func cacheCovers(for works: [Work]) {
        for work in works {
            if coverURLs[work.id] == nil {
                coverURLs[work.id] = api.coverURL(workId: work.id, type: "main")
            }
        }
    }

    private func friendlyError(_ error: Error) -> String {
        guard let apiError = error as? AsmrAPIError else {
            return "推荐加载失败，请稍后重试"
        }
        switch apiError {
        case .unauthorized:
            return "登录已过期，请重新登录"
        case .transport:
            return "网络连接失败，请检查网络后重试"
        default:
            return "推荐加载失败，请稍后重试"
        }
    }
}
