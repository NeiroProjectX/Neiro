import Foundation
import Observation

/// 保存 Review 字段及其完整性；只有评分和评语均已确认的快照才可用于整对象写入。
struct ReviewSnapshot: Equatable {
    enum Completeness: Equatable {
        /// 详情可能缺少评分或评语，不能据此写回整个 Review。
        case partial
        /// 经用户 Review 列表确认全部字段，包含已确认的空值。
        case complete
    }

    let progress: ReviewProgress?
    let rating: Int?
    let reviewText: String?
    let completeness: Completeness

    /// 仅完整草稿返回评分；nil 也可能表示草稿未确认，写入前仍须检查完整性。
    var safeRating: Int? { completeness == .complete ? rating : nil }
    /// 仅完整草稿返回评语；nil 不足以证明用户没有评语。
    var safeReviewText: String? { completeness == .complete ? reviewText : nil }
}

/// 管理当前账户的 Review 草稿、进度列表和写入，失败时回滚乐观状态。
/// 进度使用服务端的单字段更新；完整评价编辑要求确认评分和评语，避免丢失用户数据。
@MainActor
@Observable
final class UserReviewService {
    // MARK: - 状态

    private(set) var snapshots: [Int: ReviewSnapshot] = [:]
    private(set) var loadingWorks: Set<Int> = []
    /// 正在写入作品进度（想听/在听/已听等）的 ID；仅驱动顶部状态按钮的「更新中」指示。
    private(set) var progressWritingWorks: Set<Int> = []
    /// 正在写入个人评分或评语的 ID；与进度写入分开跟踪，避免点标记时联动评价区闪烁骨架。
    private(set) var reviewWritingWorks: Set<Int> = []
    /// 所有在途评价写入合集，供跨入口互斥防重与聚合状态查询使用。
    var writingWorks: Set<Int> { progressWritingWorks.union(reviewWritingWorks) }
    private(set) var errors: [Int: String] = [:]

    /// 我的进度列表分页状态。
    enum ListState: Equatable {
        case idle
        case loading
        case loaded
        case error(String)
    }
    private(set) var isBatchUpdating = false
    private(set) var myWorks: [Work] = []
    private(set) var myPage: Int = 1
    private(set) var myPageSize: Int = 20
    private(set) var myTotalPages: Int = 1
    private(set) var myTotalCount: Int = 0
    private(set) var myListState: ListState = .idle
    private(set) var myFilter: ReviewProgress?
    private(set) var myOrder: ReviewOrder = .markedAt
    private(set) var mySort: WorkSort = .desc
    /// 列表是否过期（详情页写入后置 true，MyProgressView 返回时刷新）。
    private(set) var myListStale: Bool = false
    /// 命中内存分页缓存后后台静默刷新的标记，避免命中缓存翻页或切回页签时重现骨架遮罩。
    private(set) var isRefreshingFromCache: Bool = false

    private struct MyProgressCacheEntry {
        let works: [Work]
        let pageSize: Int
        let totalPages: Int
        let totalCount: Int
    }
    /// 按筛选与分页键保留已加载列表，切换标签或从空筛选项切回时先展示旧数据，避免骨架屏闪烁。
    private var myPageCache: [String: MyProgressCacheEntry] = [:]

    // MARK: - 依赖

    private let api: AsmrAPI
    private let auth: AuthSession

    private var accountKey: String?
    /// 单调递增会话代次（账户边界递增，永不重置）。
    private var sessionGeneration = 0
    private var listGeneration = 0
    private var statusGeneration: [Int: Int] = [:]
    /// 当前会话已完整扫完过 `/api/review` 且未触及分页上限时，未命中记录可直接视为已确认空状态。
    private var hasExhaustedFullIndex = false

    init(api: AsmrAPI, auth: AuthSession) {
        self.api = api
        self.auth = auth
    }

    // MARK: - 账户生命周期

    private var currentAccountKey: String? { auth.effectiveCloudSessionKey }

    /// 同步账户或自建服缓存生命周期；退出、过期或切换服务器时清空缓存。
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
            if accountKey != nil || !snapshots.isEmpty {
                clearCaches()
            }
            accountKey = nil
            return
        }
        switch auth.state {
        case .authenticated:
            break
        case .loggedOut, .expired:
            if accountKey != nil || !snapshots.isEmpty {
                clearCaches()
            }
            accountKey = nil
        case .restoring, .authenticating:
            break
        }
    }

    private func clearCaches() {
        sessionGeneration += 1
        snapshots.removeAll()
        loadingWorks.removeAll()
        progressWritingWorks.removeAll()
        reviewWritingWorks.removeAll()
        errors.removeAll()
        isBatchUpdating = false
        myWorks.removeAll()
        myPage = 1
        myPageSize = 20
        myTotalPages = 1
        myTotalCount = 0
        myListState = .idle
        myListStale = false
        isRefreshingFromCache = false
        myFilter = nil
        myPageCache.removeAll()
        listGeneration += 1
        statusGeneration.removeAll()
        hasExhaustedFullIndex = false
    }

    private func isCurrentSession(_ token: Int) -> Bool {
        token == sessionGeneration && auth.isCloudAuthenticated && accountKey == currentAccountKey
    }

    // MARK: - 单作品状态查询

    /// 返回草稿快照；nil 表示尚无缓存。
    func snapshot(for workID: Int) -> ReviewSnapshot? {
        snapshots[workID]
    }

    /// 便捷查询：仅返回 progress（兼容 UI 展示）。nil 可能是未加载或已确认无状态，
    /// 调用方需配合 `snapshot(for:)?.completeness` 区分。
    func progress(for workID: Int) -> ReviewProgress? {
        snapshots[workID]?.progress
    }

    /// 从作品详情初始化待确认草稿，仅用于展示进度。
    /// 详情可能缺少评分或评语，写入前须先通过 `ensureCompleteReview` 确认完整字段。
    func hydrate(from work: Work) {
        guard auth.isCloudAuthenticated else { return }
        // 完整草稿不能被详情中的不完整字段覆盖；已有错误提示时不抹掉重试状态。
        if let existing = snapshots[work.id], existing.completeness == .complete { return }
        guard errors[work.id] == nil else { return }
        let p: ReviewProgress? = (work.progress.flatMap { ReviewProgress(rawValue: $0) })
        snapshots[work.id] = ReviewSnapshot(
            progress: p,
            rating: work.userRating,
            reviewText: work.reviewText,
            completeness: .partial
        )
    }

    /// 分页确认完整草稿；先查第 1 页并按总页数有限并发补齐余页，全量扫完后本会话内未命中作品可直接判空。
    func ensureCompleteReview(for workID: Int, forceRefresh: Bool = false) async {
        guard auth.isCloudAuthenticated else { return }
        await ensureSynced()
        guard auth.isCloudAuthenticated else { return }
        if !forceRefresh, let s = snapshots[workID], s.completeness == .complete { return }
        if !forceRefresh, hasExhaustedFullIndex, !writingWorks.contains(workID) {
            let hasPartialData = snapshots[workID].map {
                $0.progress != nil || $0.rating != nil || !($0.reviewText ?? "").isEmpty
            } ?? false
            if !hasPartialData {
                snapshots[workID] = ReviewSnapshot(
                    progress: nil, rating: nil, reviewText: nil, completeness: .complete
                )
                errors[workID] = nil
                return
            }
        }
        guard !loadingWorks.contains(workID) else { return }
        if forceRefresh {
            hasExhaustedFullIndex = false
        }
        let token = sessionGeneration
        let tokenAccountKey = accountKey
        statusGeneration[workID, default: 0] += 1
        let gen = statusGeneration[workID] ?? 0
        loadingWorks.insert(workID)
        defer {
            if isCurrentSession(token) {
                loadingWorks.remove(workID)
            }
        }

        let pageSize = 100
        let maxPages = 10  // 超出上限时不假设草稿为空。
        let batchConcurrency = 4
        var exhausted = false

        func isStillValid() -> Bool {
            isCurrentSession(token) && tokenAccountKey == accountKey && gen == (statusGeneration[workID] ?? 0)
        }

        func recordWorks(_ works: [Work]) {
            for w in works where (forceRefresh || snapshots[w.id]?.completeness != .complete) && !writingWorks.contains(w.id) {
                snapshots[w.id] = ReviewSnapshot(
                    progress: w.progress.flatMap { ReviewProgress(rawValue: $0) },
                    rating: w.userRating,
                    reviewText: w.reviewText,
                    completeness: .complete
                )
            }
        }

        do {
            let firstResp = try await api.getUserReviews(
                filter: nil, page: 1, pageSize: pageSize
            )
            guard isStillValid() else { return }
            recordWorks(firstResp.works)

            if !firstResp.pagination.hasNextPage || firstResp.works.isEmpty {
                exhausted = true
            }

            if firstResp.works.contains(where: { $0.id == workID }) {
                if exhausted { hasExhaustedFullIndex = true }
                errors[workID] = nil
                return
            }

            if !exhausted {
                let targetEndPage = min(maxPages, max(2, firstResp.pagination.totalPages))
                var nextPage = 2
                while nextPage <= targetEndPage && !exhausted {
                    guard isStillValid() else { return }
                    let batchEnd = min(targetEndPage, nextPage + batchConcurrency - 1)
                    let batchPages = Array(nextPage...batchEnd)
                    let apiClient = self.api

                    var foundTarget = false
                    var batchExhausted = false
                    try await withThrowingTaskGroup(of: WorksResponse.self) { group in
                        for page in batchPages {
                            group.addTask {
                                try await apiClient.getUserReviews(
                                    filter: nil, page: page, pageSize: pageSize
                                )
                            }
                        }
                        for try await resp in group {
                            guard isStillValid() else {
                                group.cancelAll()
                                return
                            }
                            recordWorks(resp.works)
                            if resp.works.contains(where: { $0.id == workID }) {
                                foundTarget = true
                            }
                            if !resp.pagination.hasNextPage || resp.works.isEmpty {
                                batchExhausted = true
                            }
                            if foundTarget {
                                group.cancelAll()
                                break
                            }
                        }
                    }

                    if !isStillValid() { return }
                    if foundTarget {
                        if batchExhausted { hasExhaustedFullIndex = true }
                        errors[workID] = nil
                        return
                    }
                    if batchExhausted {
                        exhausted = true
                    } else {
                        nextPage = batchEnd + 1
                    }
                }
            }
        } catch {
            guard isStillValid() else { return }
            if snapshots[workID] == nil {
                snapshots[workID] = ReviewSnapshot(
                    progress: nil, rating: nil, reviewText: nil, completeness: .partial
                )
            }
            errors[workID] = friendlyError(error)
            return
        }

        guard isStillValid() else { return }

        // 列表可能已补全此草稿，甚至已有后续写入；非强制刷新时迟到的穷尽结果不能覆盖它。
        guard (forceRefresh || snapshots[workID]?.completeness != .complete), !writingWorks.contains(workID) else { return }
        if exhausted {
            hasExhaustedFullIndex = true
            snapshots[workID] = ReviewSnapshot(
                progress: nil, rating: nil, reviewText: nil, completeness: .complete
            )
            errors[workID] = nil
        } else {
            if snapshots[workID] == nil {
                snapshots[workID] = ReviewSnapshot(
                    progress: nil, rating: nil, reviewText: nil, completeness: .partial
                )
            }
            errors[workID] = "作品较多，暂无法验证完整状态"
        }
    }

    func retryCompleteReview(for workID: Int) async {
        errors[workID] = nil
        await ensureCompleteReview(for: workID, forceRefresh: true)
    }

    // MARK: - 写入

    /// 在完整草稿上乐观更新进度，原样保留评分和评语；请求失败时回滚进度。
    @discardableResult
    func updateProgress(work: Work, to newProgress: ReviewProgress?,
                        expectedSessionKey: String? = nil) async -> Bool {
        await ensureSynced()
        guard auth.isCloudAuthenticated else { return false }
        if let expectedSessionKey, currentAccountKey != expectedSessionKey { return false }
        guard !writingWorks.contains(work.id) else { return false }
        let token = sessionGeneration
        let tokenAccountKey = accountKey

        guard let draft = snapshots[work.id], draft.completeness == .complete else {
            errors[work.id] = "正在加载作品状态，请稍后重试"
            return false
        }

        let previous = draft.progress
        let optimistic = ReviewSnapshot(
            progress: newProgress,
            rating: draft.rating,
            reviewText: draft.reviewText,
            completeness: .complete
        )
        snapshots[work.id] = optimistic
        progressWritingWorks.insert(work.id)
        errors[work.id] = nil

        defer {
            if isCurrentSession(token) {
                progressWritingWorks.remove(work.id)
            }
        }

        do {
            try await api.updateReviewProgress(
                workId: work.id,
                progress: newProgress?.rawValue
            )
            guard isCurrentSession(token), tokenAccountKey == accountKey else { return false }
            applyProgressChangeToMyList(workID: work.id, oldProgress: previous, newProgress: newProgress)
            return true
        } catch {
            guard isCurrentSession(token), tokenAccountKey == accountKey else { return false }
            snapshots[work.id] = ReviewSnapshot(
                progress: previous,
                rating: draft.rating,
                reviewText: draft.reviewText,
                completeness: .complete
            )
            errors[work.id] = friendlyError(error)
            return false
        }
    }

    /// 清除作品进度：以 progressOnly 写入 JSON null，服务端保留评分和评语。
    func clearProgress(for work: Work) async {
        await updateProgress(work: work, to: nil)
    }

    /// 每项仍走唯一的进度写入路径，成功与失败分开交回；账户变化时停止余下请求。
    func updateProgressBatch(works: [Work], to progress: ReviewProgress?,
                             expectedSessionKey: String) async -> ProgressBatchResult {
        await ensureSynced()
        let unique = Dictionary(works.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let items = unique.values.sorted { $0.id < $1.id }
        guard !isBatchUpdating else {
            return ProgressBatchResult(failures: Dictionary(uniqueKeysWithValues: items.map { ($0.id, "已有批量操作正在进行") }))
        }
        guard auth.isCloudAuthenticated, let sessionKey = currentAccountKey, sessionKey == expectedSessionKey else {
            return ProgressBatchResult(failures: Dictionary(uniqueKeysWithValues: items.map { ($0.id, "请先登录") }))
        }
        let generation = sessionGeneration
        isBatchUpdating = true
        defer { if generation == sessionGeneration { isBatchUpdating = false } }
        var result = ProgressBatchResult()
        for work in items {
            guard !Task.isCancelled, isCurrentSession(generation), currentAccountKey == sessionKey else {
                for remaining in items where !result.succeeded.contains(remaining.id) && result.failures[remaining.id] == nil {
                    result.failures[remaining.id] = Task.isCancelled ? "操作已取消" : "登录状态已变化，未继续操作"
                }
                break
            }
            let succeeded = await updateProgress(work: work, to: progress, expectedSessionKey: sessionKey)
            if succeeded {
                result.succeeded.insert(work.id)
            } else {
                result.failures[work.id] = errors[work.id] ?? "操作未完成，请重试"
            }
        }
        return result
    }

    // MARK: - Review 编辑

    /// 保存完整草稿，失败时恢复原快照；0 分和空白评语清空相应字段，非空文本保留换行。
    /// - Returns: 服务端写入成功且账户会话仍有效时为 true。
    @discardableResult
    func saveReview(workID: Int,
                    rating: Int,
                    reviewText: String,
                    progress: ReviewProgress?) async -> Bool {
        await ensureSynced()
        guard auth.isCloudAuthenticated else { return false }
        guard !writingWorks.contains(workID) else { return false }
        guard (0...5).contains(rating) else {
            errors[workID] = "评分超出范围"
            return false
        }
        let token = sessionGeneration
        let tokenAccountKey = accountKey
        guard let draft = snapshots[workID], draft.completeness == .complete else {
            errors[workID] = "正在加载作品状态，请稍后重试"
            return false
        }
        let sendRating: Int? = rating > 0 ? rating : nil
        let trimmedText = reviewText.trimmingCharacters(in: .whitespacesAndNewlines)
        let sendText: String? = trimmedText.isEmpty ? nil : reviewText

        let previous = draft
        let optimistic = ReviewSnapshot(
            progress: progress,
            rating: sendRating,
            reviewText: sendText,
            completeness: .complete
        )
        let updatesProgress = progress != previous.progress
        snapshots[workID] = optimistic
        reviewWritingWorks.insert(workID)
        if updatesProgress {
            progressWritingWorks.insert(workID)
        }
        errors[workID] = nil
        defer {
            if isCurrentSession(token) {
                reviewWritingWorks.remove(workID)
                if updatesProgress {
                    progressWritingWorks.remove(workID)
                }
            }
        }

        do {
            try await api.updateReviewFull(
                workId: workID,
                rating: sendRating,
                reviewText: sendText,
                progress: progress?.rawValue
            )
            guard isCurrentSession(token), tokenAccountKey == accountKey else { return false }
            applyProgressChangeToMyList(workID: workID,
                                       oldProgress: previous.progress,
                                       newProgress: progress)
            errors[workID] = nil
            return true
        } catch {
            guard isCurrentSession(token), tokenAccountKey == accountKey else { return false }
            snapshots[workID] = previous
            errors[workID] = friendlyError(error)
            return false
        }
    }

    /// 删除完整 Review，失败恢复原快照；成功后失效进度列表并移除不再匹配筛选的作品。
    /// - Returns: 服务端删除成功且账户会话仍有效时为 true。
    @discardableResult
    func deleteReview(workID: Int) async -> Bool {
        await ensureSynced()
        guard auth.isCloudAuthenticated else { return false }
        guard !writingWorks.contains(workID) else { return false }
        let token = sessionGeneration
        let tokenAccountKey = accountKey
        guard let draft = snapshots[workID], draft.completeness == .complete else {
            errors[workID] = "正在加载作品状态，请稍后重试"
            return false
        }
        let previous = draft
        snapshots[workID] = ReviewSnapshot(
            progress: nil, rating: nil, reviewText: nil, completeness: .complete
        )
        progressWritingWorks.insert(workID)
        reviewWritingWorks.insert(workID)
        errors[workID] = nil
        defer {
            if isCurrentSession(token) {
                progressWritingWorks.remove(workID)
                reviewWritingWorks.remove(workID)
            }
        }

        do {
            try await api.deleteReview(workId: workID)
            guard isCurrentSession(token), tokenAccountKey == accountKey else { return false }
            applyProgressChangeToMyList(workID: workID,
                                       oldProgress: previous.progress,
                                       newProgress: nil)
            errors[workID] = nil
            return true
        } catch {
            guard isCurrentSession(token), tokenAccountKey == accountKey else { return false }
            snapshots[workID] = previous
            errors[workID] = friendlyError(error)
            return false
        }
    }

    // 移除不再匹配筛选的作品；新匹配作品须刷新获取完整数据，不能本地伪造。
    private func applyProgressChangeToMyList(workID: Int,
                                            oldProgress: ReviewProgress?,
                                            newProgress: ReviewProgress?) {
        listGeneration += 1
        if myListState == .loading { myListState = .idle }
        myListStale = true
        myPageCache.removeAll()
        guard let f = myFilter else { return }
        let wasInFilter = oldProgress == f
        let isInFilter = newProgress == f
        if wasInFilter && !isInFilter {
            myWorks.removeAll { $0.id == workID }
            myTotalCount = max(0, myTotalCount - 1)
            myTotalPages = max(1, (myTotalCount + myPageSize - 1) / myPageSize)
        }
    }

    /// 全选只读取独立快照，不改变用户正在浏览的分页；整批读完后才返回选择。
    func loadProgressSelection(filter: ReviewProgress, order: ReviewOrder, sort: WorkSort,
                               expectedSessionKey: String) async throws -> [Work] {
        await ensureSynced()
        guard currentAccountKey == expectedSessionKey, auth.isCloudAuthenticated else {
            throw ProgressSelectionError.sessionChanged
        }
        let generation = sessionGeneration
        var works: [Int: Work] = [:]
        var page = 1
        while true {
            try Task.checkCancellation()
            guard isCurrentSession(generation), currentAccountKey == expectedSessionKey else {
                throw ProgressSelectionError.sessionChanged
            }
            let response = try await api.getUserReviews(filter: filter.filterValue, page: page, pageSize: 100,
                                                        order: order, sort: sort)
            try Task.checkCancellation()
            guard isCurrentSession(generation), currentAccountKey == expectedSessionKey else {
                throw ProgressSelectionError.sessionChanged
            }
            let previousCount = works.count
            for work in response.works { works[work.id] = work }
            if !response.pagination.hasNextPage {
                guard works.count == response.pagination.totalCount else { throw ProgressSelectionError.listChanged }
                break
            }
            guard works.count > previousCount else { throw ProgressSelectionError.listChanged }
            page += 1
        }
        for work in works.values where snapshots[work.id]?.completeness != .complete && !writingWorks.contains(work.id) {
            snapshots[work.id] = ReviewSnapshot(progress: work.progress.flatMap(ReviewProgress.init(rawValue:)),
                                                rating: work.userRating, reviewText: work.reviewText, completeness: .complete)
        }
        return works.values.sorted { $0.id < $1.id }
    }

    // MARK: - 我的进度分页

    /// 翻页确认时同步预备进度分页状态：命中内存缓存时静默切出内容（零骨架），未命中则同步进入骨架态。
    func beginMyProgressPageTransition(filter: ReviewProgress?, page: Int, pageSize: Int,
                                       order: ReviewOrder = .markedAt, sort: WorkSort = .desc) {
        guard auth.isCloudAuthenticated else { return }
        let cacheKey = myProgressCacheKey(filter: filter, page: page, pageSize: pageSize, order: order, sort: sort)
        if !myListStale, let cached = myPageCache[cacheKey] {
            myWorks = cached.works
            myPageSize = cached.pageSize
            myTotalPages = cached.totalPages
            myTotalCount = cached.totalCount
            isRefreshingFromCache = true
        } else {
            isRefreshingFromCache = false
        }
        myListState = .loading
    }

    /// 分页加载当前用户符合指定进度筛选的作品。
    func loadMyProgress(filter: ReviewProgress?, page: Int, pageSize: Int,
                        order: ReviewOrder = .markedAt, sort: WorkSort = .desc) async {
        guard auth.isCloudAuthenticated else {
            isRefreshingFromCache = false
            myListState = .idle
            return
        }
        let cacheKey = myProgressCacheKey(filter: filter, page: page, pageSize: pageSize, order: order, sort: sort)
        let cacheHit: Bool
        if !myListStale, let cached = myPageCache[cacheKey] {
            myWorks = cached.works
            myPageSize = cached.pageSize
            myTotalPages = cached.totalPages
            myTotalCount = cached.totalCount
            cacheHit = true
        } else {
            cacheHit = false
        }
        listGeneration += 1
        let gen = listGeneration
        let token = sessionGeneration
        isRefreshingFromCache = cacheHit
        myListState = .loading
        myPage = page
        myPageSize = pageSize
        myFilter = filter
        myOrder = order
        mySort = sort
        myListStale = false

        do {
            let resp = try await api.getUserReviews(
                filter: filter?.filterValue, page: page, pageSize: pageSize, order: order, sort: sort
            )
            guard gen == listGeneration, isCurrentSession(token) else { return }
            myWorks = resp.works
            if api.client.isSelfHostedActive, resp.pagination.pageSize > 0 {
                myPageSize = resp.pagination.pageSize
            }
            myTotalCount = resp.pagination.totalCount
            myTotalPages = max(1, (myTotalCount + myPageSize - 1) / myPageSize)
            myPageCache[cacheKey] = MyProgressCacheEntry(
                works: resp.works,
                pageSize: myPageSize,
                totalPages: myTotalPages,
                totalCount: myTotalCount
            )
            isRefreshingFromCache = false
            myListState = .loaded
            for w in resp.works where !writingWorks.contains(w.id) {
                let p = w.progress.flatMap { ReviewProgress(rawValue: $0) }
                snapshots[w.id] = ReviewSnapshot(
                    progress: p,
                    rating: w.userRating,
                    reviewText: w.reviewText,
                    completeness: .complete
                )
            }
        } catch {
            guard gen == listGeneration, isCurrentSession(token) else { return }
            isRefreshingFromCache = false
            myListState = .error(friendlyError(error))
        }
    }

    func refreshMyProgress(filter: ReviewProgress?) async {
        await loadMyProgress(filter: filter, page: 1, pageSize: myPageSize, order: myOrder, sort: mySort)
    }

    // MARK: - 辅助

    private func myProgressCacheKey(
        filter: ReviewProgress?,
        page: Int,
        pageSize: Int,
        order: ReviewOrder,
        sort: WorkSort
    ) -> String {
        "\(filter?.rawValue ?? "all")|\(page)|\(pageSize)|\(String(describing: order))|\(sort.rawValue)"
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
