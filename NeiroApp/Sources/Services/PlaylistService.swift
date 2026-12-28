import Foundation
import Observation
import SwiftUI

/// 播放列表筛选分区。
enum PlaylistFilter: String, CaseIterable, Identifiable {
    case all
    case owned
    case liked
    var id: String { rawValue }
    /// 界面文案：`Text` 只有拿到 `LocalizedStringKey` 才会查 `Localizable.strings`。
    var displayName: LocalizedStringKey {
        switch self {
        case .all: return "全部"
        case .owned: return "我的"
        case .liked: return "已收藏"
        }
    }
    var apiValue: String { rawValue }
}

/// 管理按账户隔离的播放列表、详情与关注状态；重复变更按操作键去重。
/// 作品归属由共享 membership 服务维护，本地权限检查不能替代服务端授权。
@MainActor
@Observable
final class PlaylistService {
    // MARK: - 列表分区状态

    /// 单个筛选分区的列表状态。
    struct ListPartition: Equatable {
        enum State: Equatable {
            case idle
            case loading
            case loaded
            case error(String)
        }
        var state: State = .idle
        var playlists: [PlaylistSummary] = []
        var page: Int = 1
        var pageSize: Int = 20
        var totalCount: Int = 0
        var totalPages: Int = 1
    }

    private(set) var listPartitions: [PlaylistFilter: ListPartition] = [:]

    // MARK: - 详情分区状态

    /// 单个播放列表详情状态。
    struct DetailPartition: Equatable {
        enum State: Equatable {
            case idle
            case loading
            case loaded
            case error(String)
        }
        var state: State = .idle
        var metadata: PlaylistMetadata?
        var works: [Work] = []
        var page: Int = 1
        var pageSize: Int = 20
        var totalCount: Int = 0
        var totalPages: Int = 1
        /// 播放列表变更后标记详情过期，页面再次显示时重新加载。
        var stale: Bool = false
        /// 元数据加载失败时的非阻断提示；作品仍可展示，后续加载可重试。
        var metadataWarning: String?
    }

    private(set) var detailPartitions: [String: DetailPartition] = [:]

    // MARK: - 变更状态

    /// 正在执行的列表变更，按目标去重以防重复提交。
    private(set) var inFlightMutations: Set<String> = []
    private(set) var isCreating: Bool = false
    /// 按目标记录的可展示错误，避免不同列表操作互相覆盖。
    private(set) var errors: [String: String] = [:]

    // MARK: - 关注状态（他人列表 liked）

    /// 他人列表的关注状态缓存；`nil` 表示尚未查询。变更时乐观更新，失败后回滚。
    private(set) var likedStatus: [String: Bool] = [:]
    private(set) var likedLoading: Set<String> = []

    // MARK: - 依赖

    private let api: AsmrAPI
    private let auth: AuthSession
    let membership: WorkPlaylistMembershipService

    private var accountKey: String?
    /// 会话代次；账户边界推进代次，使旧请求的迟到结果失效。
    private var sessionGeneration = 0
    private var listGeneration: [PlaylistFilter: Int] = [:]
    private var detailGeneration: [String: Int] = [:]

    init(api: AsmrAPI, auth: AuthSession, membership: WorkPlaylistMembershipService) {
        self.api = api
        self.auth = auth
        self.membership = membership
    }

    // MARK: - 账户生命周期

    private var currentAccountKey: String? { auth.effectiveCloudSessionKey }

    /// 同步缓存与认证或自建服身份；切换时清空旧源数据。
    /// 不主动加载列表，页面按需发起请求。
    func ensureSynced() async {
        if auth.isCloudAuthenticated {
            let key = currentAccountKey
            guard let key, !key.isEmpty else { return }
            if key != accountKey {
                clearCaches()
                accountKey = key
            }
            return
        }
        if auth.isSelfHostedCloudSession {
            if accountKey != nil || !listPartitions.isEmpty || !detailPartitions.isEmpty {
                clearCaches()
            }
            accountKey = nil
            return
        }
        switch auth.state {
        case .authenticated:
            break
        case .loggedOut, .expired:
            if accountKey != nil || !listPartitions.isEmpty || !detailPartitions.isEmpty {
                clearCaches()
            }
            accountKey = nil
        case .restoring, .authenticating:
            break
        }
    }

    private func clearCaches() {
        sessionGeneration += 1
        listPartitions.removeAll()
        detailPartitions.removeAll()
        inFlightMutations.removeAll()
        isCreating = false
        errors.removeAll()
        listGeneration.removeAll()
        detailGeneration.removeAll()
        likedStatus.removeAll()
        likedLoading.removeAll()
    }

    private func isCurrentSession(_ token: Int) -> Bool {
        token == sessionGeneration
    }

    /// 同时校验缓存账户键与认证会话的实时身份，关闭账户切换通知尚未到达时的写回窗口。
    private func isCurrentIdentity(_ key: String?) -> Bool {
        guard let key, !key.isEmpty else { return false }
        return key == accountKey && key == currentAccountKey
    }

    private func mutationKey(playlistID: String, workID: Int, op: String) -> String {
        "\(playlistID)|\(workID)|\(op)"
    }

    // MARK: - 列表加载

    private var currentUserName: String {
        auth.effectiveCloudUserName
    }

    /// 加载筛选分区的指定页，并丢弃过期的请求结果。
    func loadList(filter: PlaylistFilter, page: Int, pageSize: Int) async {
        guard auth.isCloudAuthenticated else {
            listPartitions[filter] = ListPartition(page: page, pageSize: pageSize)
            listPartitions[filter]?.state = .idle
            return
        }
        guard isCurrentIdentity(accountKey) else { return }
        listGeneration[filter, default: 0] += 1
        let gen = listGeneration[filter] ?? 0
        let token = sessionGeneration
        let tokenAccountKey = accountKey
        var partition = listPartitions[filter] ?? ListPartition(page: page, pageSize: pageSize)
        partition.state = .loading
        partition.page = page
        partition.pageSize = pageSize
        listPartitions[filter] = partition

        do {
            let resp = try await api.getUserPlaylists(
                page: page, pageSize: pageSize, filterBy: filter.apiValue
            )
            guard gen == (listGeneration[filter] ?? 0), isCurrentSession(token),
                  isCurrentIdentity(tokenAccountKey) else { return }
            partition.playlists = resp.playlists
            partition.totalCount = resp.pagination.totalCount
            partition.totalPages = resp.pagination.totalPages
            partition.state = .loaded
            listPartitions[filter] = partition
        } catch {
            guard gen == (listGeneration[filter] ?? 0), isCurrentSession(token),
                  isCurrentIdentity(tokenAccountKey) else { return }
            partition.state = .error(friendlyError(error))
            listPartitions[filter] = partition
        }
    }

    func refreshList(filter: PlaylistFilter) async {
        let ps = listPartitions[filter]?.pageSize ?? 20
        await loadList(filter: filter, page: 1, pageSize: ps)
    }

    /// 返回筛选分区状态；尚未加载时返回初始状态。
    func partition(for filter: PlaylistFilter) -> ListPartition {
        listPartitions[filter] ?? ListPartition()
    }

    // MARK: - 详情加载

    /// 翻页确认时同步置为加载态，避免回到顶部时先闪现旧页卡片。
    func beginDetailPageTransition(playlistID: String) {
        guard auth.isCloudAuthenticated, isCurrentIdentity(accountKey) else { return }
        var detail = detailPartitions[playlistID] ?? DetailPartition()
        detail.state = .loading
        detailPartitions[playlistID] = detail
    }

    /// 并行加载列表元数据与指定页作品；作品失败会阻断详情，元数据失败仅产生警告。
    func loadDetail(playlistID: String, page: Int, pageSize: Int) async {
        guard auth.isCloudAuthenticated else { return }
        guard isCurrentIdentity(accountKey) else { return }
        detailGeneration[playlistID, default: 0] += 1
        let gen = detailGeneration[playlistID] ?? 0
        let token = sessionGeneration
        let tokenAccountKey = accountKey
        var detail = detailPartitions[playlistID] ?? DetailPartition()
        detail.state = .loading
        detail.page = page
        detail.pageSize = pageSize
        detail.stale = false
        detail.metadataWarning = nil
        detailPartitions[playlistID] = detail

        async let metadataAttempt = try api.getPlaylistMetadata(id: playlistID)
        async let worksAttempt = try api.getPlaylistWorks(id: playlistID, page: page, pageSize: pageSize)
        let worksResp: PlaylistWorksResponse
        do {
            worksResp = try await worksAttempt
        } catch {
            // 收束并行 metadata 子任务，保持作品请求的错误作为详情主错误。
            _ = try? await metadataAttempt
            guard gen == (detailGeneration[playlistID] ?? 0), isCurrentSession(token),
                  isCurrentIdentity(tokenAccountKey) else { return }
            detailPartitions[playlistID]?.state = .error(friendlyError(error))
            return
        }
        var metadata: PlaylistMetadata? = nil
        var metadataWarning: String? = nil
        do {
            metadata = try await metadataAttempt
        } catch {
            metadataWarning = "详情信息加载失败"
        }
        guard gen == (detailGeneration[playlistID] ?? 0), isCurrentSession(token),
              isCurrentIdentity(tokenAccountKey) else { return }
        detailPartitions[playlistID]?.metadata = metadata
        detailPartitions[playlistID]?.metadataWarning = metadataWarning
        detailPartitions[playlistID]?.works = worksResp.works
        detailPartitions[playlistID]?.totalCount = worksResp.pagination.totalCount
        detailPartitions[playlistID]?.totalPages = worksResp.pagination.totalPages
        detailPartitions[playlistID]?.state = .loaded
    }

    func refreshDetail(playlistID: String) async {
        let ps = detailPartitions[playlistID]?.pageSize ?? 20
        await loadDetail(playlistID: playlistID, page: 1, pageSize: ps)
    }

    /// 返回播放列表详情状态；尚未加载时返回初始状态。
    func detail(for playlistID: String) -> DetailPartition {
        detailPartitions[playlistID] ?? DetailPartition()
    }

    /// 使详情及包含该列表的摘要失效，以便后续重新加载服务端数据。
    func markDetailStale(playlistID: String) {
        detailGeneration[playlistID, default: 0] += 1
        detailPartitions[playlistID]?.stale = true
        for filter in PlaylistFilter.allCases {
            if listPartitions[filter]?.playlists.contains(where: { $0.id == playlistID }) == true {
                listGeneration[filter, default: 0] += 1
                listPartitions[filter]?.state = .idle
            }
        }
    }

    // MARK: - 创建

    /// 创建列表并刷新“我的”与“全部”分区；空白描述省略，成功返回服务端标识。
    @discardableResult
    func createPlaylist(name: String, privacy: Int, locale: String,
                        description: String?, works: [Int]) async -> String? {
        guard auth.isCloudAuthenticated else { return nil }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedLocale = locale.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedLocale.isEmpty else { return nil }
        guard (0...2).contains(privacy) else { return nil }
        guard !isCreating else { return nil }
        errors.removeValue(forKey: "create")
        guard isCurrentIdentity(accountKey) else { return nil }
        let token = sessionGeneration
        let tokenAccountKey = accountKey
        isCreating = true
        defer {
            if isCurrentSession(token) {
                isCreating = false
            }
        }

        do {
            let trimmedDesc = description?.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalDesc = (trimmedDesc?.isEmpty ?? true) ? nil : trimmedDesc
            let resp = try await api.createPlaylist(
                name: trimmedName, privacy: privacy, locale: trimmedLocale,
                description: finalDesc, works: works
            )
            guard isCurrentSession(token), isCurrentIdentity(tokenAccountKey) else { return nil }
            guard !resp.id.isEmpty else {
                errors["create"] = "创建失败，服务器未返回有效列表标识"
                return nil
            }
            errors.removeValue(forKey: "create")
            async let owned: Void = refreshList(filter: .owned)
            async let all: Void = refreshList(filter: .all)
            _ = await (owned, all)
            // 创建请求可能在账户切换前已成功，故刷新结束后再次校验，避免向新会话返回旧账户标识。
            guard isCurrentSession(token), isCurrentIdentity(tokenAccountKey) else { return nil }
            return resp.id
        } catch {
            guard isCurrentSession(token), isCurrentIdentity(tokenAccountKey) else { return nil }
            errors["create"] = friendlyError(error)
            return nil
        }
    }

    // MARK: - 作品增删

    /// 将作品添加到有权管理的播放列表；成功时同步共享归属状态。
    @discardableResult
    func addWork(playlistID: String, workID: Int) async -> Bool {
        await addWorks(playlistID: playlistID, workIDs: [workID])
    }

    @discardableResult
    func addWorks(playlistID: String, workIDs: [Int]) async -> Bool {
        await mutateWorks(playlistID: playlistID, workIDs: workIDs, op: "add")
    }

    /// 从有权管理的播放列表移除作品；成功时同步共享归属状态。
    @discardableResult
    func removeWork(playlistID: String, workID: Int) async -> Bool {
        await mutateWorks(playlistID: playlistID, workIDs: [workID], op: "remove")
    }

    @discardableResult
    private func mutateWorks(playlistID: String, workIDs: [Int], op: String) async -> Bool {
        guard auth.isCloudAuthenticated else { return false }
        let ids = Array(Set(workIDs)).sorted()
        guard !ids.isEmpty, ids.allSatisfy({ $0 > 0 }) else { return false }
        let keys = ids.map { mutationKey(playlistID: playlistID, workID: $0, op: op) }
        let key = keys[0]
        guard !inFlightMutations.contains(where: { $0.hasPrefix("\(playlistID)|") }) else { return false }

        guard let summary = playlistSummary(for: playlistID) else {
            errors[key] = "无法管理该列表"
            return false
        }
        guard summary.canManageWorks(by: currentUserName) else {
            errors[key] = "无权管理该列表"
            return false
        }
        guard isCurrentIdentity(accountKey) else { return false }
        let token = sessionGeneration
        let tokenAccountKey = accountKey
        inFlightMutations.formUnion(keys)
        defer {
            if isCurrentSession(token) {
                inFlightMutations.subtract(keys)
            }
        }

        let optimisticRemove = (op == "remove")
        // 保存完整详情快照，失败时可原子恢复分页与状态，而不只恢复作品数组。
        var previousDetail: DetailPartition? = nil
        if optimisticRemove, let d = detailPartitions[playlistID] {
            previousDetail = d
            detailPartitions[playlistID]?.works.removeAll { ids.contains($0.id) }
            if let cur = detailPartitions[playlistID], cur.totalCount > 0 {
                let newCount = max(0, cur.totalCount - ids.count)
                detailPartitions[playlistID]?.totalCount = newCount
                detailPartitions[playlistID]?.totalPages = cur.pageSize > 0
                    ? max(1, (newCount + cur.pageSize - 1) / cur.pageSize) : 1
            }
        }

        do {
            if op == "add" {
                try await api.addWorksToPlaylist(playlistID: playlistID, works: ids)
            } else {
                try await api.removeWorksFromPlaylist(playlistID: playlistID, works: ids)
            }
            // 会话代次变化表示缓存已切到新账户，不能再恢复或写入旧账户状态。
            guard isCurrentSession(token) else { return false }
            guard isCurrentIdentity(tokenAccountKey) else {
                if let prev = previousDetail { detailPartitions[playlistID] = prev }
                return false
            }
            let confirmed = op == "add"
                ? try await confirmedAddedWorks(playlistID: playlistID, workIDs: Set(ids), token: token, identity: tokenAccountKey)
                : Set(ids)
            guard isCurrentSession(token), isCurrentIdentity(tokenAccountKey) else { return false }
            for workID in ids where confirmed.contains(workID) {
                errors.removeValue(forKey: mutationKey(playlistID: playlistID, workID: workID, op: op))
                if op == "add" {
                    membership.markAdded(workID: workID, playlistID: playlistID, isSystemPlaylist: summary.isSystemPlaylist)
                } else {
                    membership.markRemoved(workID: workID, playlistID: playlistID)
                }
            }
            markDetailStale(playlistID: playlistID)
            await refreshSummaryAfterMutation(playlistID: playlistID, token: token, identity: tokenAccountKey)
            guard isCurrentSession(token), isCurrentIdentity(tokenAccountKey) else { return false }
            guard confirmed.count == ids.count else {
                errors[key] = "部分作品未确认加入，请重试未加入的作品"
                return false
            }
            // 移除后如果当前页越界，更新后的页数会让详情页钳制页码并重新加载。
            return true
        } catch {
            guard isCurrentSession(token) else { return false }
            guard isCurrentIdentity(tokenAccountKey) else {
                // 身份已切换但缓存尚未清理时，恢复旧账户的乐观状态而不记入新账户错误。
                if let prev = previousDetail { detailPartitions[playlistID] = prev }
                return false
            }
            if let prev = previousDetail {
                detailPartitions[playlistID] = prev
            }
            errors[key] = friendlyError(error)
            return false
        }
    }

    /// 2xx 只代表请求被接受；按目标列表的权威分页结果确认实际加入的作品。
    private func confirmedAddedWorks(playlistID: String, workIDs: Set<Int>, token: Int, identity: String?) async throws -> Set<Int> {
        var confirmed: Set<Int> = []
        var page = 1
        while true {
            let response = try await api.getPlaylistWorks(id: playlistID, page: page, pageSize: 100)
            guard isCurrentSession(token), isCurrentIdentity(identity) else { throw CancellationError() }
            guard response.pagination.currentPage == page else { throw URLError(.badServerResponse) }
            confirmed.formUnion(response.works.map(\.id).filter { workIDs.contains($0) })
            if confirmed == workIDs || !response.pagination.hasNextPage { return confirmed }
            guard !response.works.isEmpty else { throw URLError(.badServerResponse) }
            page += 1
        }
    }

    /// 封面和作品数以写入后的服务端元数据为准，不用选中顺序猜测“最新作品”。
    private func refreshSummaryAfterMutation(playlistID: String, token: Int, identity: String?) async {
        do {
            let updated = try await api.getPlaylistMetadata(id: playlistID)
            guard isCurrentSession(token), isCurrentIdentity(identity) else { return }
            detailPartitions[playlistID]?.metadata = updated
            for filter in PlaylistFilter.allCases {
                if let index = listPartitions[filter]?.playlists.firstIndex(where: { $0.id == playlistID }) {
                    listPartitions[filter]?.playlists[index] = updated
                }
            }
            errors["\(playlistID)|metadata"] = nil
        } catch {
            guard isCurrentSession(token), isCurrentIdentity(identity) else { return }
            errors["\(playlistID)|metadata"] = "作品已更新，封面信息刷新失败，请重新加载列表"
        }
    }

    // 权限判断优先使用详情元数据，其次使用已缓存的列表摘要。
    private func playlistSummary(for playlistID: String) -> PlaylistSummary? {
        if let md = detailPartitions[playlistID]?.metadata { return md }
        for filter in PlaylistFilter.allCases {
            if let p = listPartitions[filter]?.playlists.first(where: { $0.id == playlistID }) {
                return p
            }
        }
        return nil
    }

    // MARK: - 变更状态查询

    private func mutationKey(op: String, playlistID: String) -> String { "\(op)|\(playlistID)" }

    func isMutating(op: String, playlistID: String) -> Bool {
        inFlightMutations.contains(mutationKey(op: op, playlistID: playlistID))
    }

    func mutationError(op: String, playlistID: String) -> String? {
        errors[mutationKey(op: op, playlistID: playlistID)]
    }

    // MARK: - 关注状态

    /// 返回列表关注状态；`nil` 表示尚未查询。
    func liked(for playlistID: String) -> Bool? {
        likedStatus[playlistID]
    }

    /// 加载他人列表的关注状态；失败时保留已有值，并拒绝身份或列表标识不匹配的响应。
    func loadLikedStatus(playlistID: String) async {
        guard auth.isCloudAuthenticated else { return }
        guard !likedLoading.contains(playlistID) else { return }
        guard isCurrentIdentity(accountKey) else { return }
        let token = sessionGeneration
        let tokenAccountKey = accountKey
        // 将查询错误与关注变更错误分开，避免两种操作互相覆盖状态。
        let key = mutationKey(op: "likeQuery", playlistID: playlistID)
        likedLoading.insert(playlistID)
        errors.removeValue(forKey: key)
        defer {
            if isCurrentSession(token) { likedLoading.remove(playlistID) }
        }
        do {
            let resp = try await api.getLikedStatus(id: playlistID)
            guard isCurrentSession(token), isCurrentIdentity(tokenAccountKey) else { return }
            guard resp.id == playlistID else {
                errors[key] = "关注状态异常，请重试"
                return
            }
            likedStatus[playlistID] = resp.liked
            errors.removeValue(forKey: key)
        } catch {
            guard isCurrentSession(token), isCurrentIdentity(tokenAccountKey) else { return }
            errors[key] = friendlyError(error)
        }
    }

    // MARK: - 编辑元数据

    /// 编辑有权管理的播放列表名称、描述或隐私设置，并以服务端响应更新所有已缓存摘要。
    /// 忽略与请求列表标识不符的响应；失败时保留现有数据并记录针对该列表的错误。
    @discardableResult
    func editMetadata(playlistID: String, name: String,
                      description: String?, privacy: Int) async -> Bool {
        guard auth.isCloudAuthenticated else { return false }
        let key = mutationKey(op: "edit", playlistID: playlistID)
        guard !inFlightMutations.contains(key) else { return false }
        guard let summary = playlistSummary(for: playlistID) else {
            errors[key] = "无法编辑该列表"
            return false
        }
        guard summary.canEditMetadata(by: currentUserName) else {
            errors[key] = "无权编辑该列表"
            return false
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            errors[key] = "名称不能为空"
            return false
        }
        guard (0...2).contains(privacy) else {
            errors[key] = "隐私设置无效"
            return false
        }
        guard isCurrentIdentity(accountKey) else { return false }
        let token = sessionGeneration
        let tokenAccountKey = accountKey
        inFlightMutations.insert(key)
        defer { if isCurrentSession(token) { inFlightMutations.remove(key) } }
        guard isCurrentIdentity(tokenAccountKey) else { return false }
        do {
            let updated = try await api.editPlaylistMetadata(
                id: playlistID, name: trimmedName, privacy: privacy, description: description
            )
            guard isCurrentSession(token), isCurrentIdentity(tokenAccountKey) else { return false }
            guard updated.id == playlistID else {
                errors[key] = "编辑响应异常"
                return false
            }
            detailPartitions[playlistID]?.metadata = updated
            for filter in PlaylistFilter.allCases {
                if let idx = listPartitions[filter]?.playlists.firstIndex(where: { $0.id == playlistID }) {
                    listPartitions[filter]?.playlists[idx] = updated
                }
            }
            errors.removeValue(forKey: key)
            return true
        } catch {
            guard isCurrentSession(token), isCurrentIdentity(tokenAccountKey) else { return false }
            errors[key] = friendlyError(error)
            return false
        }
    }

    // MARK: - 删除播放列表

    /// 删除有权管理的播放列表，清除对应详情、摘要与关注缓存，并刷新已加载列表分区。
    /// 仅接受与请求列表标识匹配的成功响应；失败时保留缓存并记录错误。
    @discardableResult
    func deletePlaylist(playlistID: String) async -> Bool {
        guard auth.isCloudAuthenticated else { return false }
        let key = mutationKey(op: "delete", playlistID: playlistID)
        guard !inFlightMutations.contains(key) else { return false }
        guard let summary = playlistSummary(for: playlistID) else {
            errors[key] = "无法删除该列表"
            return false
        }
        guard summary.canDelete(by: currentUserName) else {
            errors[key] = "无权删除该列表"
            return false
        }
        guard isCurrentIdentity(accountKey) else { return false }
        let token = sessionGeneration
        let tokenAccountKey = accountKey
        inFlightMutations.insert(key)
        defer { if isCurrentSession(token) { inFlightMutations.remove(key) } }
        guard isCurrentIdentity(tokenAccountKey) else { return false }
        do {
            let resp = try await api.deletePlaylist(id: playlistID)
            guard isCurrentSession(token), isCurrentIdentity(tokenAccountKey) else { return false }
            guard resp.id == playlistID else {
                errors[key] = "删除响应异常"
                return false
            }
            detailPartitions.removeValue(forKey: playlistID)
            detailGeneration.removeValue(forKey: playlistID)
            for filter in PlaylistFilter.allCases {
                if let idx = listPartitions[filter]?.playlists.firstIndex(where: { $0.id == playlistID }) {
                    listPartitions[filter]?.playlists.remove(at: idx)
                    if let cur = listPartitions[filter], cur.totalCount > 0 {
                        let newCount = max(0, cur.totalCount - 1)
                        listPartitions[filter]?.totalCount = newCount
                        listPartitions[filter]?.totalPages = cur.pageSize > 0
                            ? max(1, (newCount + cur.pageSize - 1) / cur.pageSize) : 1
                    }
                }
            }
            likedStatus.removeValue(forKey: playlistID)
            errors.removeValue(forKey: key)
            await reloadLoadedPartitions([.all, .owned, .liked], token: token, identity: tokenAccountKey)
            return true
        } catch {
            guard isCurrentSession(token), isCurrentIdentity(tokenAccountKey) else { return false }
            errors[key] = friendlyError(error)
            return false
        }
    }

    // MARK: - 关注状态变更

    /// 乐观切换已知的关注状态，失败时回滚；成功后刷新已加载的关注与全部分区。
    @discardableResult
    func toggleLike(playlistID: String) async -> Bool {
        guard auth.isCloudAuthenticated else { return false }
        let key = mutationKey(op: "like", playlistID: playlistID)
        guard !inFlightMutations.contains(key) else { return false }
        guard isCurrentIdentity(accountKey) else { return false }
        // 未查询到明确状态时不猜测初值，避免把关注操作发成错误方向。
        guard let previous = likedStatus[playlistID] else {
            errors[key] = "关注状态未知，请重试"
            return false
        }
        let token = sessionGeneration
        let tokenAccountKey = accountKey
        let newValue = !previous
        inFlightMutations.insert(key)
        defer { if isCurrentSession(token) { inFlightMutations.remove(key) } }
        guard isCurrentIdentity(tokenAccountKey) else { return false }
        likedStatus[playlistID] = newValue
        errors.removeValue(forKey: key)
        do {
            if newValue {
                try await api.likePlaylist(id: playlistID)
            } else {
                try await api.removeLikePlaylist(id: playlistID)
            }
            // 会话代次变化意味着缓存属于另一账户；若仅实时身份变化，则撤销乐观值而不写入新会话错误。
            guard isCurrentSession(token) else { return false }
            guard isCurrentIdentity(tokenAccountKey) else {
                likedStatus[playlistID] = previous
                return false
            }
            // 关注会改变列表成员；本地无法构造完整摘要，需从服务端刷新已加载分区。
            await reloadLoadedPartitions([.liked, .all], token: token, identity: tokenAccountKey)
            errors.removeValue(forKey: key)
            return true
        } catch {
            guard isCurrentSession(token) else { return false }
            guard isCurrentIdentity(tokenAccountKey) else {
                likedStatus[playlistID] = previous
                return false
            }
            likedStatus[playlistID] = previous
            errors[key] = friendlyError(error)
            return false
        }
    }

    // MARK: - 辅助

    /// 刷新已加载分区的当前页并保留分页大小；失败只更新分区错误，不改变已完成的变更结果。
    /// 若服务端缩小总页数导致当前页越界，则加载最后一个有效页；账户切换时立即停止。
    private func reloadLoadedPartitions(_ filters: [PlaylistFilter], token: Int, identity: String?) async {
        for filter in filters {
            guard isCurrentSession(token), isCurrentIdentity(identity) else { return }
            guard let cur = listPartitions[filter] else { continue }
            let page = cur.page
            let pageSize = cur.pageSize
            await loadList(filter: filter, page: page, pageSize: pageSize)
            guard isCurrentSession(token), isCurrentIdentity(identity) else { return }
            if let after = listPartitions[filter], after.totalPages > 0, after.page > after.totalPages {
                let clamped = max(1, after.totalPages)
                await loadList(filter: filter, page: clamped, pageSize: pageSize)
            }
        }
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
