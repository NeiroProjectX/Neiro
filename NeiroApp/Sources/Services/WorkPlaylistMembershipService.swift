import Foundation
import Observation

/// 共享按账户隔离的作品归属缓存，协调完整分页查询与本地归属更新。
@MainActor
@Observable
final class WorkPlaylistMembershipService {
    // MARK: - 状态

    /// 缺少键表示未知；存在集合也可能仅来自乐观更新。
    private(set) var membership: [Int: Set<String>] = [:]

    private(set) var nonSystemMembership: [Int: Set<String>] = [:]

    private(set) var loadingWorks: Set<Int> = []

    private(set) var errors: [Int: String] = [:]

    // MARK: - 依赖

    private let api: AsmrAPI
    private let auth: AuthSession

    private var accountKey: String?

    /// 账户边界推进且不重置，防止旧请求重新匹配新会话。
    private var sessionGeneration = 0
    /// per-work membership generation：add/remove 覆盖或重查时按 work 丢弃迟到响应。
    private var membershipGeneration: [Int: Int] = [:]

    init(api: AsmrAPI, auth: AuthSession) {
        self.api = api
        self.auth = auth
    }

    // MARK: - 账户生命周期

    private var currentAccountKey: String? { auth.effectiveCloudSessionKey }

    /// 同步认证或自建服务器身份与缓存生命周期；变化或退出时清空缓存。
    func ensureSynced() async {
        if auth.isCloudAuthenticated {
            guard let key = currentAccountKey, !key.isEmpty else { return }
            if key != accountKey {
                clearCaches()
                accountKey = key
            }
            return
        }
        if auth.isSelfHostedCloudSession {
            if accountKey != nil || !membership.isEmpty {
                clearCaches()
            }
            accountKey = nil
            return
        }
        switch auth.state {
        case .authenticated:
            break
        case .loggedOut, .expired:
            if accountKey != nil || !membership.isEmpty {
                clearCaches()
            }
            accountKey = nil
        case .restoring, .authenticating:
            break
        }
    }

    private func clearCaches() {
        sessionGeneration += 1
        membership.removeAll()
        nonSystemMembership.removeAll()
        loadingWorks.removeAll()
        errors.removeAll()
        membershipGeneration.removeAll()
    }

    private func isCurrentSession(_ token: Int) -> Bool {
        token == sessionGeneration
    }

    /// 确认缓存身份与实时认证身份一致，避免账户切换通知处理前接受旧账户操作。
    private func isCurrentIdentity(_ key: String?) -> Bool {
        guard let key, !key.isEmpty else { return false }
        return key == accountKey && key == currentAccountKey
    }

    // MARK: - 查询

    /// 查询本地归属；无缓存时返回 nil，有缓存不代表已完成完整分页查询。
    func isInPlaylist(workID: Int, playlistID: String) -> Bool? {
        guard let set = membership[workID] else { return nil }
        return set.contains(playlistID)
    }

    /// 判断是否已有缓存，不保证已完成权威分页查询。
    func isLoaded(_ workID: Int) -> Bool {
        membership[workID] != nil
    }

    /// 返回作品加入的非系统播放列表数；收藏与 marked 列表不计入。
    func nonSystemMembershipCount(workID: Int) -> Int {
        nonSystemMembership[workID]?.count ?? 0
    }

    /// 完整分页后才替换权威集合；超限、失败或响应过期均保留旧值，避免抹掉乐观更新。
    func loadMembership(workID: Int) async {
        guard auth.isCloudAuthenticated else { return }
        guard !loadingWorks.contains(workID) else { return }
        membershipGeneration[workID, default: 0] += 1
        let gen = membershipGeneration[workID]!
        let token = sessionGeneration
        let startKey = accountKey
        guard isCurrentIdentity(startKey) else { return }
        loadingWorks.insert(workID)
        errors[workID] = nil

        defer {
            if isCurrentSession(token) {
                loadingWorks.remove(workID)
            }
        }

        var set: Set<String> = []
        var nonSystem: Set<String> = []
        let pageSize = 100
        var page = 1
        let maxPages = 10  // 限制单次归属查询页数，避免列表过多时无限分页
        var complete = false
        while page <= maxPages {
            do {
                let resp = try await api.getWorkPlaylistMembership(
                    workID: workID, page: page, pageSize: pageSize
                )
                guard gen == (membershipGeneration[workID] ?? -1),
                      isCurrentSession(token),
                      isCurrentIdentity(startKey) else { return }
                for entry in resp.playlists where entry.exist {
                    set.insert(entry.id)
                    if !entry.name.hasPrefix("__SYS_PLAYLIST_") {
                        nonSystem.insert(entry.id)
                    }
                }
                if !resp.pagination.hasNextPage {
                    complete = true
                    break
                }
                page += 1
            } catch {
                guard gen == (membershipGeneration[workID] ?? -1),
                      isCurrentSession(token),
                      isCurrentIdentity(startKey) else { return }
                errors[workID] = friendlyError(error)
                return
            }
        }
        guard gen == (membershipGeneration[workID] ?? -1),
              isCurrentSession(token),
              isCurrentIdentity(startKey) else { return }
        if complete {
            membership[workID] = set
            nonSystemMembership[workID] = nonSystem
            errors[workID] = nil
        } else {
            errors[workID] = "列表过多，无法完整加载状态"
        }
    }

    // MARK: - 本地归属更新

    /// 记录加入并使此前 GET 失效，系统列表不计入自建列表数量。
    func markAdded(workID: Int, playlistID: String, isSystemPlaylist: Bool = false) {
        guard auth.isCloudAuthenticated, isCurrentIdentity(accountKey) else { return }
        membershipGeneration[workID, default: 0] += 1
        membership[workID, default: []].insert(playlistID)
        if !isSystemPlaylist { nonSystemMembership[workID, default: []].insert(playlistID) }
    }

    /// 乐观记录作品已从播放列表移除，并使此前的 GET 响应失效。
    func markRemoved(workID: Int, playlistID: String) {
        guard auth.isCloudAuthenticated, isCurrentIdentity(accountKey) else { return }
        membershipGeneration[workID, default: 0] += 1
        membership[workID, default: []].remove(playlistID)
        nonSystemMembership[workID, default: []].remove(playlistID)
    }

    /// 乐观更新作品是否位于收藏列表，并使此前的 GET 响应失效。
    func setFavourite(workID: Int, playlistID: String, isFavourite: Bool) {
        guard auth.isCloudAuthenticated, isCurrentIdentity(accountKey) else { return }
        membershipGeneration[workID, default: 0] += 1
        if isFavourite {
            membership[workID, default: []].insert(playlistID)
        } else {
            membership[workID, default: []].remove(playlistID)
        }
    }

    // MARK: - 辅助

    private func friendlyError(_ error: Error) -> String {
        guard let apiError = error as? AsmrAPIError else {
            return "无法查询列表状态"
        }
        switch apiError {
        case .unauthorized:
            return "登录已过期，请重新登录"
        case .transport:
            return "网络连接失败，请检查网络后重试"
        case .custom(let msg):
            return msg
        default:
            return "无法查询列表状态"
        }
    }
}
