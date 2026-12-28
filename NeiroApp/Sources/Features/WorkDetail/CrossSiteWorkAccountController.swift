import Foundation
import Observation

/// 为跨站播放后打开的详情页维护独立于当前活动站的来源账户操作状态，
/// 确保收藏、进度、评价与歌单写入始终落在作品所属的原始站点。
@MainActor
@Observable
final class CrossSiteWorkAccountController {
    let originRoute: APIOriginRoute

    private(set) var isFavourite: Bool?
    private(set) var favouriteLoading = false
    private(set) var favouriteInFlight = false
    private(set) var favouriteError: String?
    private(set) var likedPlaylistID: String?

    private(set) var reviewSnapshot: ReviewSnapshot?
    private(set) var reviewLoading = false
    private(set) var progressWriting = false
    private(set) var reviewWriting = false
    private(set) var reviewError: String?

    private(set) var nonSystemPlaylistCount = 0

    var isWritingAnyReview: Bool { progressWriting || reviewWriting }

    private var operationGeneration = 0
    private var lastSessionIdentity: String?

    init(originRoute: APIOriginRoute) {
        self.originRoute = originRoute
    }

    var isSelfHosted: Bool {
        if case .selfHosted = originRoute { return true }
        return false
    }

    var selfHostedServerID: UUID? {
        if case .selfHosted(let override) = originRoute { return override.serverID }
        return nil
    }

    var selfHostedDisplayName: String {
        guard case .selfHosted(let override) = originRoute else { return "" }
        return SelfHostedServerStore.shared.server(forID: override.serverID)?.displayName ?? override.displayName
    }

    /// 每次发起请求时实时解析最新凭据，使跨站后补充登录的新 Token 立即生效。
    var liveOriginRoute: APIOriginRoute {
        switch originRoute {
        case .official:
            return .official
        case .selfHosted(let override):
            if let fresh = SelfHostedServerStore.shared.routeOverride(forServerID: override.serverID) {
                return .selfHosted(fresh)
            }
            return .selfHosted(override)
        }
    }

    func isOriginAuthenticated(auth: AuthSession) -> Bool {
        switch originRoute {
        case .official:
            return auth.state == .authenticated
        case .selfHosted(let override):
            return SelfHostedServerStore.shared.isAuthenticated(forServerID: override.serverID)
        }
    }

    func isVerifyingOrigin(auth: AuthSession) -> Bool {
        switch originRoute {
        case .official:
            return auth.isVerifyingAccount
        case .selfHosted:
            return false
        }
    }

    func originOwnerName(auth: AuthSession) -> String {
        switch originRoute {
        case .official:
            return auth.user?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        case .selfHosted(let override):
            let name = SelfHostedServerStore.shared.server(forID: override.serverID)?.username
                ?? override.username
                ?? ""
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "admin" : trimmed
        }
    }

    func sessionIdentity(auth: AuthSession) -> String {
        switch originRoute {
        case .official:
            return "official|\(auth.state)|\(auth.sessionRevision)"
        case .selfHosted(let override):
            let store = SelfHostedServerStore.shared
            let exists = store.server(forID: override.serverID) != nil
            return "selfhosted|\(override.serverID.uuidString)|\(exists)|\(store.tokenRevision)"
        }
    }

    func resetIfSessionChanged(auth: AuthSession) {
        let identity = sessionIdentity(auth: auth)
        guard identity != lastSessionIdentity else { return }
        lastSessionIdentity = identity
        operationGeneration += 1
        isFavourite = nil
        favouriteLoading = false
        favouriteInFlight = false
        favouriteError = nil
        likedPlaylistID = nil
        reviewSnapshot = nil
        reviewLoading = false
        progressWriting = false
        reviewWriting = false
        reviewError = nil
        nonSystemPlaylistCount = 0
    }

    func hydrate(from work: Work, auth: AuthSession) {
        resetIfSessionChanged(auth: auth)
        guard isOriginAuthenticated(auth: auth) else { return }
        if isSelfHosted, isFavourite == nil, let raw = work.progress {
            isFavourite = (raw == ReviewProgress.marked.rawValue)
        }
        guard reviewSnapshot?.completeness != .complete, !isWritingAnyReview else { return }
        let progress = work.progress.flatMap { ReviewProgress(rawValue: $0) }
        if progress != nil || work.userRating != nil || work.reviewText != nil {
            reviewSnapshot = ReviewSnapshot(
                progress: progress,
                rating: work.userRating,
                reviewText: work.reviewText,
                completeness: .partial
            )
        }
    }

    func loadAll(workID: Int, api: AsmrAPI, auth: AuthSession, forceRefresh: Bool = false) async {
        resetIfSessionChanged(auth: auth)
        guard isOriginAuthenticated(auth: auth) else { return }
        async let reviewTask: Void = ensureCompleteReview(workID: workID, api: api, auth: auth, forceRefresh: forceRefresh)
        async let favTask: Void = loadFavouriteAndMembership(workID: workID, api: api, auth: auth, forceRefresh: forceRefresh)
        _ = await (reviewTask, favTask)
    }

    func loadFavouriteAndMembership(workID: Int, api: AsmrAPI, auth: AuthSession, forceRefresh: Bool = false) async {
        resetIfSessionChanged(auth: auth)
        guard isOriginAuthenticated(auth: auth) else { return }
        let gen = operationGeneration
        let route = liveOriginRoute
        favouriteLoading = true
        defer {
            if gen == operationGeneration {
                favouriteLoading = false
            }
        }

        if isSelfHosted {
            if let fresh = try? await api.getWork(id: workID, originRoute: route, ignoresLocalCache: forceRefresh),
               gen == operationGeneration {
                isFavourite = (fresh.progress == ReviewProgress.marked.rawValue)
            } else if isFavourite == nil, gen == operationGeneration {
                isFavourite = (reviewSnapshot?.progress == .marked)
            }
            if let membership = try? await api.getWorkPlaylistMembership(workID: workID, originRoute: route),
               gen == operationGeneration {
                nonSystemPlaylistCount = membership.playlists
                    .filter { $0.exist && !$0.name.hasPrefix("__SYS_PLAYLIST_") }
                    .count
            }
            return
        }

        if likedPlaylistID == nil {
            likedPlaylistID = await discoverOfficialLikedPlaylistID(api: api, route: route, generation: gen)
        }
        guard gen == operationGeneration else { return }
        if let membership = try? await fetchAllOfficialMembership(workID: workID, api: api, route: route),
           gen == operationGeneration {
            if let likedID = likedPlaylistID {
                isFavourite = membership.allIDs.contains(likedID)
            }
            nonSystemPlaylistCount = membership.nonSystemIDs.count
        }
    }

    func ensureCompleteReview(workID: Int, api: AsmrAPI, auth: AuthSession, forceRefresh: Bool = false) async {
        resetIfSessionChanged(auth: auth)
        guard isOriginAuthenticated(auth: auth) else { return }
        if !forceRefresh, reviewSnapshot?.completeness == .complete { return }
        guard !reviewLoading else { return }
        let gen = operationGeneration
        let route = liveOriginRoute
        reviewLoading = true
        defer {
            if gen == operationGeneration {
                reviewLoading = false
            }
        }

        let pageSize = 100
        let maxPages = 10
        var page = 1
        var matched: Work?
        var exhausted = false
        do {
            while page <= maxPages {
                let resp = try await api.getUserReviews(
                    filter: nil, page: page, pageSize: pageSize, originRoute: route
                )
                guard gen == operationGeneration else { return }
                if let hit = resp.works.first(where: { $0.id == workID }) {
                    matched = hit
                    break
                }
                if !resp.pagination.hasNextPage || resp.works.isEmpty {
                    exhausted = true
                    break
                }
                page += 1
            }
        } catch {
            guard gen == operationGeneration else { return }
            if reviewSnapshot == nil {
                reviewSnapshot = ReviewSnapshot(progress: nil, rating: nil, reviewText: nil, completeness: .partial)
            }
            reviewError = friendlyError(error)
            return
        }

        guard gen == operationGeneration, !isWritingAnyReview else { return }
        if let hit = matched {
            let parsedProgress = hit.progress.flatMap { ReviewProgress(rawValue: $0) }
            reviewSnapshot = ReviewSnapshot(
                progress: parsedProgress,
                rating: hit.userRating,
                reviewText: hit.reviewText,
                completeness: .complete
            )
            if isSelfHosted {
                isFavourite = (parsedProgress == .marked)
            }
            reviewError = nil
        } else if exhausted {
            reviewSnapshot = ReviewSnapshot(progress: nil, rating: nil, reviewText: nil, completeness: .complete)
            if isSelfHosted && isFavourite == nil {
                isFavourite = false
            }
            reviewError = nil
        } else {
            if reviewSnapshot == nil {
                reviewSnapshot = ReviewSnapshot(progress: nil, rating: nil, reviewText: nil, completeness: .partial)
            }
            reviewError = "作品较多，暂无法验证完整状态"
        }
    }

    func retryCompleteReview(workID: Int, api: AsmrAPI, auth: AuthSession) async {
        reviewError = nil
        await ensureCompleteReview(workID: workID, api: api, auth: auth, forceRefresh: true)
    }

    func toggleFavourite(workID: Int, api: AsmrAPI, auth: AuthSession) async {
        resetIfSessionChanged(auth: auth)
        guard isOriginAuthenticated(auth: auth), !favouriteInFlight else { return }
        let gen = operationGeneration
        let route = liveOriginRoute
        if !isSelfHosted && likedPlaylistID == nil {
            likedPlaylistID = await discoverOfficialLikedPlaylistID(api: api, route: route, generation: gen)
        }
        guard gen == operationGeneration else { return }
        if !isSelfHosted && likedPlaylistID == nil {
            favouriteError = "操作失败，请稍后重试"
            return
        }

        let previousFav = isFavourite ?? false
        let newFav = !previousFav
        let previousSnapshot = reviewSnapshot
        isFavourite = newFav
        if isSelfHosted, let snap = reviewSnapshot {
            reviewSnapshot = ReviewSnapshot(
                progress: newFav ? .marked : nil,
                rating: snap.rating,
                reviewText: snap.reviewText,
                completeness: snap.completeness
            )
        }
        favouriteInFlight = true
        favouriteError = nil
        defer {
            if gen == operationGeneration {
                favouriteInFlight = false
            }
        }

        do {
            if isSelfHosted {
                try await api.updateReviewProgress(
                    workId: workID,
                    progress: newFav ? ReviewProgress.marked.rawValue : nil,
                    originRoute: route
                )
            } else if let likedID = likedPlaylistID {
                if newFav {
                    try await api.addWorksToPlaylist(playlistID: likedID, works: [workID], originRoute: route)
                } else {
                    try await api.removeWorksFromPlaylist(playlistID: likedID, works: [workID], originRoute: route)
                }
            }
        } catch {
            guard gen == operationGeneration else { return }
            isFavourite = previousFav
            if isSelfHosted {
                reviewSnapshot = previousSnapshot
            }
            favouriteError = friendlyError(error)
        }
    }

    func updateProgress(workID: Int, to newProgress: ReviewProgress?, api: AsmrAPI, auth: AuthSession) async {
        resetIfSessionChanged(auth: auth)
        guard isOriginAuthenticated(auth: auth), !isWritingAnyReview else { return }
        guard let draft = reviewSnapshot, draft.completeness == .complete else {
            reviewError = "正在加载作品状态，请稍后重试"
            return
        }
        let gen = operationGeneration
        let route = liveOriginRoute
        let previousFav = isFavourite
        reviewSnapshot = ReviewSnapshot(
            progress: newProgress,
            rating: draft.rating,
            reviewText: draft.reviewText,
            completeness: .complete
        )
        if isSelfHosted {
            isFavourite = (newProgress == .marked)
        }
        progressWriting = true
        reviewError = nil
        defer {
            if gen == operationGeneration {
                progressWriting = false
            }
        }

        do {
            try await api.updateReviewProgress(
                workId: workID,
                progress: newProgress?.rawValue,
                originRoute: route
            )
        } catch {
            guard gen == operationGeneration else { return }
            reviewSnapshot = draft
            if isSelfHosted {
                isFavourite = previousFav
            }
            reviewError = friendlyError(error)
        }
    }

    @discardableResult
    func saveReview(workID: Int, rating: Int, reviewText: String, progress: ReviewProgress?, api: AsmrAPI, auth: AuthSession) async -> Bool {
        resetIfSessionChanged(auth: auth)
        guard isOriginAuthenticated(auth: auth), !isWritingAnyReview else { return false }
        guard (0...5).contains(rating) else {
            reviewError = "评分超出范围"
            return false
        }
        guard let draft = reviewSnapshot, draft.completeness == .complete else {
            reviewError = "正在加载作品状态，请稍后重试"
            return false
        }
        let gen = operationGeneration
        let route = liveOriginRoute
        let sendRating: Int? = rating > 0 ? rating : nil
        let trimmedText = reviewText.trimmingCharacters(in: .whitespacesAndNewlines)
        let sendText: String? = trimmedText.isEmpty ? nil : reviewText
        let updatesProgress = progress != draft.progress

        reviewSnapshot = ReviewSnapshot(
            progress: progress,
            rating: sendRating,
            reviewText: sendText,
            completeness: .complete
        )
        reviewWriting = true
        if updatesProgress { progressWriting = true }
        reviewError = nil
        defer {
            if gen == operationGeneration {
                reviewWriting = false
                if updatesProgress { progressWriting = false }
            }
        }

        do {
            try await api.updateReviewFull(
                workId: workID,
                rating: sendRating,
                reviewText: sendText,
                progress: progress?.rawValue,
                originRoute: route
            )
            guard gen == operationGeneration else { return false }
            return true
        } catch {
            guard gen == operationGeneration else { return false }
            reviewSnapshot = draft
            reviewError = friendlyError(error)
            return false
        }
    }

    func updatePlaylistMembershipCount(_ count: Int) {
        nonSystemPlaylistCount = max(0, count)
    }

    // MARK: - 私有辅助

    private func discoverOfficialLikedPlaylistID(api: AsmrAPI, route: APIOriginRoute, generation: Int) async -> String? {
        let pageSize = 50
        var page = 1
        while page <= 20 {
            guard generation == operationGeneration else { return nil }
            guard let resp = try? await api.getUserPlaylists(
                page: page, pageSize: pageSize, filterBy: "all", originRoute: route
            ) else {
                return nil
            }
            if let liked = resp.playlists.first(where: { $0.name == UserLibraryService.likedPlaylistName }) {
                return liked.id
            }
            if !resp.pagination.hasNextPage { break }
            page += 1
        }
        return nil
    }

    private func fetchAllOfficialMembership(workID: Int, api: AsmrAPI, route: APIOriginRoute) async throws -> (allIDs: Set<String>, nonSystemIDs: Set<String>) {
        var allIDs = Set<String>()
        var nonSystemIDs = Set<String>()
        var page = 1
        while page <= 10 {
            let resp = try await api.getWorkPlaylistMembership(workID: workID, page: page, pageSize: 100, originRoute: route)
            for entry in resp.playlists where entry.exist {
                allIDs.insert(entry.id)
                if !entry.name.hasPrefix("__SYS_PLAYLIST_") {
                    nonSystemIDs.insert(entry.id)
                }
            }
            if !resp.pagination.hasNextPage { break }
            page += 1
        }
        return (allIDs, nonSystemIDs)
    }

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

/// 按来源账户键从对应的隔离 SQLite 与画像元数据文件读取收听记录，不串用当前激活站点的全局容器。
enum OriginScopedTasteDataLoader {
    nonisolated static func load(
        scopeKey: String?,
        limit: Int = 1000
    ) async -> (sessions: [ListeningSessionRecord], metadataByID: [Int: WorkTasteMetadata]) {
        var sessions: [ListeningSessionRecord] = []
        if let dbURL = AccountStorageScope.playbackStoreURL(forAccountKey: scopeKey),
           FileManager.default.fileExists(atPath: dbURL.path),
           AccountStorageScope.sqliteStoreHasAnyRecords(at: dbURL),
           let container = PlaybackContainerBootstrap.make(url: dbURL).container {
            let store = PlaybackPersistenceStore(container: container)
            sessions = await store.fetchRecentSessions(limit: limit)
        }
        var metadataByID: [Int: WorkTasteMetadata] = [:]
        if let dir = AccountStorageScope.workMetadataDirectory(forAccountKey: scopeKey) {
            let records = WorkMetadataSnapshotStore.readMetadataRecords(inDirectory: dir)
            for rec in records {
                metadataByID[rec.workID] = rec
            }
        }
        return (sessions, metadataByID)
    }
}
