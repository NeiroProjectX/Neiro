import Foundation
import Observation
import SwiftUI

/// 缓存官方完整榜单池并在本地筛选周期，生产分类固定为音声。
/// 有效空池也遵守缓存期限；刷新失败或空池不覆盖既有非空结果，取消恢复稳定状态。
@Observable
@MainActor
final class RankingService {
    /// 有非空缓存时使用 refreshing 和 refreshError；empty 表示整池为空，而非筛选无结果。
    enum State: Equatable {
        case idle
        case loading
        case refreshing
        case loaded
        case empty
        case error(String)
    }

    enum Term: String, CaseIterable, Identifiable {
        case day, week, month
        var id: String { rawValue }
        /// 界面文案：`Text` 只有拿到 `LocalizedStringKey` 才会查 `Localizable.strings`。
        var label: LocalizedStringKey {
            switch self {
            case .day:   return "日榜"
            case .week:  return "周榜"
            case .month: return "月榜"
            }
        }
        var rankingTerm: RankingTerm {
            switch self {
            case .day:   return .day
            case .week:  return .week
            case .month: return .month
            }
        }
    }

    enum Category: String, CaseIterable, Identifiable {
        case all, voice
        var id: String { rawValue }
        /// 保持 `String`：当前只被 `RankingServiceTests` 断言，界面未使用
        /// （`selectedCategory` 固定为 `.voice`），无漏翻风险，故不做类型改动。
        var label: String {
            switch self {
            case .all:   return "全部"
            case .voice: return "音声"
            }
        }
        var rankingCategory: RankingCategory {
            switch self {
            case .all:   return .all
            case .voice: return .voice
            }
        }
    }

    /// 依次接收页码、每页条数和字幕条件，允许注入数据来源。
    typealias RankingFetcher = (Int, Int, Int) async throws -> PopularRankingResponse

    // MARK: - 状态

    private(set) var state: State = .idle
    /// 缓存命中或取消不清除此提示；成功写入新缓存或重置才清除。
    private(set) var refreshError: String?
    private(set) var pool: PopularRankingResponse?
    private(set) var fetchedAt: Date?
    var selectedTerm: Term = .day
    var selectedCategory: Category { .voice }
    private(set) var coverURLs: [Int: URL] = [:]

    static let sourceLabel: String = "ASMR.ONE 官方排名记录"

    static let cacheTTLSeconds: TimeInterval = 60 * 10

    // MARK: - 依赖

    private let api: AsmrAPI
    private let now: () -> Date
    private let fetchRanking: RankingFetcher
    private var requestGeneration = 0

    init(api: AsmrAPI,
         now: @escaping () -> Date = { Date() },
         fetchRanking: RankingFetcher? = nil) {
        self.api = api
        self.now = now
        if let fetchRanking {
            self.fetchRanking = fetchRanking
        } else {
            self.fetchRanking = { [api] page, pageSize, subtitle in
                try await api.getPopularRanking(page: page, pageSize: pageSize, subtitle: subtitle)
            }
        }
    }

    // MARK: - 派生

    var leaderboard: [LeaderboardEntry] {
        guard let pool else { return [] }
        return pool.leaderboard(for: selectedTerm.rankingTerm,
                                category: Category.voice.rankingCategory)
    }

    /// 有效空池也算缓存，未过期时无需重复请求。
    var hasCachedResponse: Bool { pool != nil }

    /// 仅非空池受刷新失败和空响应保护，空池可被下一次响应替换。
    var hasNonEmptyValidPool: Bool { pool != nil && !(pool?.works.isEmpty ?? true) }

    /// 区分整池有内容但当前周期无结果，与整池为空。
    var isFilteredEmpty: Bool {
        guard let pool else { return false }
        return !pool.works.isEmpty && leaderboard.isEmpty
    }

    /// 缓存到期或时钟回拨均需重新请求，避免将未来时间戳误作新鲜缓存。
    var isCacheExpired: Bool {
        guard let fetchedAt else { return false }
        let age = now().timeIntervalSince(fetchedAt)
        return age < 0 || age >= Self.cacheTTLSeconds
    }

    var showsFullScreenLoading: Bool { state == .loading }

    var showsFullScreenError: Bool {
        if case .error = state { return true }
        return false
    }

    var showsEmptyBoard: Bool { state == .empty }

    // MARK: - 加载

    /// 未过期缓存（含空池）直接复用，forceRefresh 可绕过缓存期限。
    /// 失败或空响应保留非空缓存；取消恢复请求前展示状态和刷新提示，旧请求不得回写。
    func loadFirst(forceRefresh: Bool = false) async {
        if hasCachedResponse, !forceRefresh, !isCacheExpired {
            return
        }
        let stableState: State = hasNonEmptyValidPool ? .loaded : (hasCachedResponse ? .empty : .idle)
        let hadNonEmptyPool = hasNonEmptyValidPool
        let priorRefreshError = refreshError
        requestGeneration += 1
        let gen = requestGeneration
        state = hadNonEmptyPool ? .refreshing : .loading
        if !hadNonEmptyPool { refreshError = nil }
        do {
            let resp = try await fetchRanking(1, 100, 0)
            guard gen == requestGeneration else { return }
            applyResponse(resp, hadNonEmptyPool: hadNonEmptyPool)
        } catch {
            guard gen == requestGeneration else { return }
            if isCancellation(error) {
                state = stableState
                refreshError = priorRefreshError
                return
            }
            let msg = friendlyError(error)
            if hadNonEmptyPool {
                refreshError = msg
                state = .loaded
            } else {
                state = .error(msg)
            }
        }
    }

    func refresh() async {
        await loadFirst(forceRefresh: true)
    }

    /// 仅切换本地筛选周期，不重新请求。
    func selectTerm(_ term: Term) {
        selectedTerm = term
    }

    /// 清空缓存和提示并使在途结果失效；账户生命周期由调用方管理。
    func reset() {
        requestGeneration += 1
        pool = nil
        fetchedAt = nil
        coverURLs.removeAll()
        refreshError = nil
        selectedTerm = .day
        state = .idle
    }

    // MARK: - 内部

    // 空响应不能覆盖非空池，也不能延长其缓存期限；无非空池时，空响应是可缓存的有效结果。
    private func applyResponse(_ resp: PopularRankingResponse, hadNonEmptyPool: Bool) {
        let newIsEmpty = resp.works.isEmpty
        if newIsEmpty, hadNonEmptyPool {
            refreshError = "榜单暂时为空，已保留上次榜单"
            state = .loaded
            return
        }
        pool = resp
        fetchedAt = now()
        rebuildCovers(for: resp)
        refreshError = nil
        state = newIsEmpty ? .empty : .loaded
    }

    private func rebuildCovers(for resp: PopularRankingResponse) {
        coverURLs.removeAll()
        for rw in resp.works {
            let id = rw.work.id
            if coverURLs[id] == nil {
                coverURLs[id] = api.coverURL(workId: id, type: "main")
            }
        }
    }

    private func friendlyError(_ error: Error) -> String {
        guard let apiError = error as? AsmrAPIError else {
            return "榜单加载失败，请稍后重试"
        }
        switch apiError {
        case .unauthorized:
            // 公开接口的 401 不代表用户登录过期。
            return "公开榜单服务暂不可用，请稍后重试"
        case .transport:
            return "网络连接失败，请检查网络后重试"
        default:
            return "榜单加载失败，请稍后重试"
        }
    }

    // APIClient 可能把取消包装进 transport，须同时识别内层错误以免误报刷新失败。
    private func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        if let apiError = error as? AsmrAPIError, case .transport(let inner) = apiError {
            if inner is CancellationError { return true }
            if let urlError = inner as? URLError, urlError.code == .cancelled { return true }
        }
        return false
    }
}
