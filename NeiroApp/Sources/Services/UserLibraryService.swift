import Foundation
import Observation

/// Manages liked-playlist discovery and favourite-list presentation for the authenticated session.
/// Membership is shared with WorkPlaylistMembershipService; account and request generations reject stale results.
@MainActor
@Observable
final class UserLibraryService {
    static let likedPlaylistName = "__SYS_PLAYLIST_LIKED"
    static let selfHostedMarkedPlaylistID = "__SELF_HOSTED_MARKED__"

    // MARK: - 状态

    private(set) var likedPlaylistId: String?

    enum DiscoverState: Equatable {
        case idle
        case discovering
        case discovered
        case notFound
        case error(String)
    }
    private(set) var discoverState: DiscoverState = .idle

    private(set) var toggleInFlight: Set<Int> = []
    /// Per-work toggle errors shown by detail views; membership errors belong to the shared service.
    private(set) var toggleErrors: [Int: String] = [:]

    enum ListState: Equatable {
        case idle
        case loading
        case loaded
        case error(String)
    }
    private(set) var favouritesWorks: [Work] = []
    private(set) var favouritesPage: Int = 1
    private(set) var favouritesPageSize: Int = 20
    private(set) var favouritesTotalPages: Int = 1
    private(set) var favouritesTotalCount: Int = 0
    private(set) var favouritesState: ListState = .idle

    // MARK: - 依赖

    private let api: AsmrAPI
    private let auth: AuthSession
    let membership: WorkPlaylistMembershipService

    /// AuthSession 的已认证会话标识；同账号重新登录也会使本地缓存失效。
    private var accountKey: String?

    /// 仅在清理账户缓存时递增且不重置，避免旧请求匹配后续会话。
    private var sessionGeneration = 0

    private var discoverGeneration = 0
    private var listGeneration = 0

    init(api: AsmrAPI, auth: AuthSession, membership: WorkPlaylistMembershipService) {
        self.api = api
        self.auth = auth
        self.membership = membership
    }

    // MARK: - 账户生命周期

    private var currentAccountKey: String? { auth.effectiveCloudSessionKey }

    /// 同步官方账户或自建 Kikoeru 服务器的收藏列表状态。
    func ensureSynced() async {
        if auth.isCloudAuthenticated {
            guard let key = currentAccountKey, !key.isEmpty else { return }
            if key != accountKey {
                clearCaches()
                accountKey = key
            }
            if auth.isSelfHostedCloudSession {
                likedPlaylistId = Self.selfHostedMarkedPlaylistID
                discoverState = .discovered
            } else if likedPlaylistId == Self.selfHostedMarkedPlaylistID || (likedPlaylistId == nil && discoverState != .discovering) {
                if likedPlaylistId == Self.selfHostedMarkedPlaylistID {
                    likedPlaylistId = nil
                }
                await discoverLikedPlaylist()
            }
            return
        }
        if auth.isSelfHostedCloudSession {
            if accountKey != nil || !membership.membership.isEmpty || likedPlaylistId != nil {
                clearCaches()
            }
            accountKey = nil
            return
        }
        switch auth.state {
        case .authenticated:
            break
        case .loggedOut, .expired:
            if accountKey != nil || !membership.membership.isEmpty || likedPlaylistId != nil {
                clearCaches()
            }
            accountKey = nil
        case .restoring, .authenticating:
            break
        }
    }

    /// Invalidates account requests and clears local list state; the shared membership service owns its own cleanup.
    private func clearCaches() {
        sessionGeneration += 1
        likedPlaylistId = nil
        discoverState = .idle
        toggleInFlight.removeAll()
        toggleErrors.removeAll()
        favouritesWorks.removeAll()
        favouritesPage = 1
        favouritesPageSize = 20
        favouritesTotalPages = 1
        favouritesTotalCount = 0
        favouritesState = .idle
        discoverGeneration += 1
        listGeneration += 1
    }

    private func isCurrentSession(_ token: Int) -> Bool {
        token == sessionGeneration && auth.isCloudAuthenticated && accountKey == currentAccountKey
    }

    // MARK: - 发现 liked playlist

    /// Finds the system liked playlist by paging through the account's playlists.
    /// Pagination is bounded; a missing playlist is reported as `notFound` rather than fabricated or created.
    func discoverLikedPlaylist() async {
        discoverGeneration += 1
        let gen = discoverGeneration
        let token = sessionGeneration
        discoverState = .discovering

        let pageSize = 50
        var page = 1
        let maxPages = 20  // 最多扫描 1000 个列表，限制发现请求的总量。

        while page <= maxPages {
            do {
                let resp = try await api.getUserPlaylists(page: page, pageSize: pageSize, filterBy: "all")
                guard gen == discoverGeneration, isCurrentSession(token) else { return }
                if let liked = resp.playlists.first(where: { $0.name == Self.likedPlaylistName }) {
                    likedPlaylistId = liked.id
                    discoverState = .discovered
                    return
                }
                if !resp.pagination.hasNextPage { break }
                page += 1
            } catch {
                guard gen == discoverGeneration, isCurrentSession(token) else { return }
                // 401 已由 APIClient/AuthSession 处理，这里只记录发现失败
                discoverState = .error(friendlyError(error))
                return
            }
        }
        guard gen == discoverGeneration, isCurrentSession(token) else { return }
        discoverState = .notFound
    }

    // MARK: - membership（委托共享 WorkPlaylistMembershipService）

    /// 查询共享收藏缓存；系统列表未发现或尚无归属缓存时返回 nil。
    func isFavourite(workID: Int) -> Bool? {
        guard let id = likedPlaylistId else { return nil }
        return membership.isInPlaylist(workID: workID, playlistID: id)
    }

    var membershipLoading: Set<Int> { membership.loadingWorks }

    /// Loads and caches a work's playlist membership when its detail view appears.
    func loadFavouriteStatus(workID: Int) async {
        await ensureSynced()
        guard auth.isCloudAuthenticated, likedPlaylistId != nil else { return }
        if auth.isSelfHostedCloudSession {
            let token = sessionGeneration
            let tokenAccountKey = accountKey
            guard let work = try? await api.getWork(id: workID),
                  isCurrentSession(token), tokenAccountKey == accountKey else { return }
            let isFav = work.progress == ReviewProgress.marked.rawValue
            membership.setFavourite(workID: workID, playlistID: Self.selfHostedMarkedPlaylistID, isFavourite: isFav)
            return
        }
        await membership.loadMembership(workID: workID)
    }

    /// Optimistically toggles a favourite and persists the change to the discovered playlist.
    /// Results are applied or rolled back only while the account and playlist identity still match.
    func toggleFavourite(workID: Int) async {
        guard auth.isCloudAuthenticated else { return }
        guard let playlistID = likedPlaylistId else { return }
        guard !toggleInFlight.contains(workID) else { return }

        let token = sessionGeneration
        let tokenAccountKey = accountKey
        let isSelfHosted = auth.isSelfHostedCloudSession

        let previous = membership.isInPlaylist(workID: workID, playlistID: playlistID) ?? false
        let newValue = !previous
        membership.setFavourite(workID: workID, playlistID: playlistID, isFavourite: newValue)
        toggleInFlight.insert(workID)
        toggleErrors[workID] = nil

        // A stale request must not clear a newer session's in-flight marker.
        defer {
            if isCurrentSession(token) {
                toggleInFlight.remove(workID)
            }
        }

        do {
            if isSelfHosted {
                try await api.updateReviewProgress(
                    workId: workID,
                    progress: newValue ? ReviewProgress.marked.rawValue : nil
                )
            } else if newValue {
                try await api.addWorksToPlaylist(playlistID: playlistID, works: [workID])
            } else {
                try await api.removeWorksFromPlaylist(playlistID: playlistID, works: [workID])
            }
            guard isCurrentSession(token),
                  likedPlaylistId == playlistID,
                  tokenAccountKey != nil,
                  tokenAccountKey == accountKey else {
                return
            }
            if !newValue {
                favouritesWorks.removeAll { $0.id == workID }
                favouritesTotalCount = max(0, favouritesTotalCount - 1)
                favouritesTotalPages = recalcTotalPages(count: favouritesTotalCount)
            } else {
                // 添加作品后需刷新才能取得完整模型，不以不完整数据插入列表。
                if favouritesState == .loaded { favouritesState = .idle }
            }
        } catch {
            // 仅回滚仍属于本请求的乐观值，避免覆盖后续的归属更新。
            if isCurrentSession(token),
               likedPlaylistId == playlistID,
               tokenAccountKey == accountKey,
               membership.isInPlaylist(workID: workID, playlistID: playlistID) == newValue {
                membership.setFavourite(workID: workID, playlistID: playlistID, isFavourite: previous)
            }
            if isCurrentSession(token), tokenAccountKey == accountKey {
                toggleErrors[workID] = friendlyError(error)
            }
        }
    }

    // MARK: - 收藏列表分页

    /// 翻页确认时同步置为加载态，避免回到顶部时先闪现旧页卡片。
    func beginFavouritesPageTransition() {
        guard auth.isCloudAuthenticated, likedPlaylistId != nil else { return }
        favouritesState = .loading
    }

    func loadFavourites(page: Int, pageSize: Int) async {
        guard auth.isCloudAuthenticated else {
            favouritesState = .idle
            return
        }
        guard let playlistID = likedPlaylistId else {
            favouritesState = .error("收藏列表不可用")
            return
        }
        listGeneration += 1
        let gen = listGeneration
        let token = sessionGeneration
        let isSelfHosted = auth.isSelfHostedCloudSession
        favouritesState = .loading
        favouritesPage = page
        favouritesPageSize = pageSize

        do {
            if isSelfHosted {
                let resp = try await api.getUserReviews(
                    filter: ReviewProgress.marked.rawValue,
                    page: page,
                    pageSize: pageSize
                )
                guard gen == listGeneration, isCurrentSession(token), likedPlaylistId == playlistID else { return }
                favouritesWorks = resp.works
                if resp.pagination.pageSize > 0 {
                    favouritesPageSize = resp.pagination.pageSize
                }
                favouritesTotalCount = resp.pagination.totalCount
                favouritesTotalPages = max(1, Pagination.pageCount(totalCount: resp.pagination.totalCount, pageSize: favouritesPageSize))
                favouritesState = .loaded
                return
            }
            let resp = try await api.getPlaylistWorks(id: playlistID, page: page, pageSize: pageSize)
            guard gen == listGeneration, isCurrentSession(token), likedPlaylistId == playlistID else { return }
            favouritesWorks = resp.works
            favouritesTotalCount = resp.pagination.totalCount
            favouritesTotalPages = resp.pagination.totalPages
            favouritesState = .loaded
        } catch {
            guard gen == listGeneration, isCurrentSession(token), likedPlaylistId == playlistID else { return }
            favouritesState = .error(friendlyError(error))
        }
    }

    func refreshFavourites() async {
        await loadFavourites(page: 1, pageSize: favouritesPageSize)
    }

    // MARK: - 辅助

    private func recalcTotalPages(count: Int) -> Int {
        guard favouritesPageSize > 0 else { return 1 }
        return Pagination.pageCount(totalCount: count, pageSize: favouritesPageSize)
    }

    // 只展示受控错误文案，不暴露服务端响应正文。
    private func friendlyError(_ error: Error) -> String {
        guard let apiError = error as? AsmrAPIError else {
            return "操作失败，请稍后重试"
        }
        switch apiError {
        case .unauthorized:
            return "登录已过期，请重新登录"
        case .transport:
            return "网络连接失败，请检查网络后重试"
        case .custom(let msg):
            return msg
        default:
            return "操作失败，请稍后重试"
        }
    }
}
