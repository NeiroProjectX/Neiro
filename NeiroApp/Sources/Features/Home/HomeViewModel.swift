import Foundation
import Observation
import SwiftUI

/// 加载首页作品分页和封面缓存；请求代次隔离频道或筛选切换后的旧响应。
@Observable
@MainActor
final class HomeViewModel {
    var works: [Work] = []
    var isLoading: Bool = false
    var error: String?

    /// 区分尚未请求与请求结束后的空列表，失败也算已加载。
    private(set) var hasLoadedOnce = false

    var currentPage: Int = 1
    var totalCount: Int = 0
    var pageSize: Int = 20

    var totalPages: Int {
        Pagination.pageCount(totalCount: totalCount, pageSize: pageSize)
    }

    var order: WorkOrder = .createdAt
    var sort: WorkSort = .desc
    var subtitle: Bool = false

    var localOrder: LocalWorksOrder = .importedAt
    var localSort: WorkSort = .desc

    var feed: HomeFeed = .latest

    var density: CardDensity = .detail

    /// workId → 封面 URL，供 WorkGrid 直接取用，避免每帧重复构造。
    private(set) var coverURLs: [Int: URL] = [:]

    private struct FeedMemorySnapshot {
        let works: [Work]
        let coverURLs: [Int: URL]
        let currentPage: Int
        let totalCount: Int
        let pageSize: Int
        let order: WorkOrder
        let sort: WorkSort
        let subtitle: Bool
        let randomSeed: Int
        let lastRequestedRandomSeed: Int
    }

    let api: AsmrAPI
    var snapshotAccountKey: String?
    private let snapshotStore: CatalogSnapshotStore?

    private var cachedOnlineFeeds: [HomeFeed: FeedMemorySnapshot] = [:]
    private var requestGeneration = 0
    private var randomSeed = 21
    private var lastRequestedRandomSeed = 21

    init(api: AsmrAPI,
         defaults: UserDefaults = .standard,
         snapshotStore: CatalogSnapshotStore? = .shared) {
        self.api = api
        self.snapshotStore = snapshotStore
        let savedOrder = InteractionPreferences.defaultHomeOrder(defaults: defaults)
        self.feed = InteractionPreferences.defaultHomeFeed(defaults: defaults)
        self.order = savedOrder
        self.sort = InteractionPreferences.defaultHomeSort(for: savedOrder, defaults: defaults)
        self.pageSize = InteractionPreferences.defaultHomePageSize(defaults: defaults)
        self.subtitle = InteractionPreferences.defaultSubtitleOnly(defaults: defaults)
        self.density = InteractionPreferences.cardTagDensity(defaults: defaults)
    }

    func bootstrap() async {
        await loadFirst()
    }

    var computedTotalPages: Int { totalPages }

    // MARK: - 分页

    /// 显式刷新随机排序时换批；翻页与调整每页数量沿用已成功加载的批次。
    func loadFirst(bypassSnapshot: Bool = false) async {
        if feed == .local {
            reloadLocalWorks(page: 1)
            return
        }
        if bypassSnapshot {
            cachedOnlineFeeds.removeValue(forKey: feed)
        }
        var seed = randomSeed
        if feed == .latest && order == .random {
            seed = WorkRandomSeed.next(after: lastRequestedRandomSeed)
            lastRequestedRandomSeed = seed
        }
        await loadPage(1, seed: seed, bypassSnapshot: bypassSnapshot)
    }

    /// 替换为指定页。分页控件先更新绑定，因此页码相同仍须请求。
    func goToPage(_ page: Int) async {
        let target = min(max(1, page), totalPages)
        if feed == .local {
            reloadLocalWorks(page: target)
            return
        }
        await loadPage(target, seed: randomSeed)
    }

    /// 从本地作品库同步刷新列表与本地封面，不发起网络请求。
    func reloadLocalWorks(page: Int? = nil) {
        requestGeneration += 1
        let items = LocalAudioLibraryStore.shared.sortedWorkItems(
            order: localOrder,
            sort: localSort,
            query: "",
            subtitleOnly: subtitle
        )
        let total = items.count
        let targetPage = max(1, min(page ?? currentPage, max(1, Pagination.pageCount(totalCount: total, pageSize: pageSize))))
        let startIndex = (targetPage - 1) * pageSize
        let endIndex = min(total, startIndex + pageSize)
        let slice = startIndex < endIndex ? Array(items[startIndex..<endIndex]) : []
        works = slice.map(\.work)
        totalCount = total
        currentPage = targetPage
        var nextCovers: [Int: URL] = [:]
        for item in slice {
            if let url = item.coverURL {
                nextCovers[item.work.id] = url
            }
        }
        coverURLs = nextCovers
        error = nil
        isLoading = false
        hasLoadedOnce = true
    }

    func selectLocalOrder(_ order: LocalWorksOrder) {
        if localOrder == order {
            localSort = (localSort == .desc ? .asc : .desc)
        } else {
            localOrder = order
            localSort = (order == .title ? .asc : .desc)
        }
        reloadLocalWorks(page: 1)
    }

    private func loadPage(_ page: Int, seed: Int, bypassSnapshot: Bool = false) async {
        requestGeneration += 1
        let gen = requestGeneration
        isLoading = true
        error = nil
        currentPage = page
        let requestedFeed = feed
        let requestedOrder = order
        let requestedSort = sort
        let requestedSubtitle = subtitle
        let requestedPageSize = pageSize
        let snapshotKey = snapshotKey(
            feed: requestedFeed,
            order: requestedOrder,
            sort: requestedSort,
            subtitle: requestedSubtitle,
            page: page,
            pageSize: requestedPageSize
        )
        if !bypassSnapshot,
           let snapshotKey,
           let cachedResponse = snapshotStore?.homeSnapshot(for: snapshotKey) {
            applyResponse(cachedResponse, syncSelfHostedPageSize: false)
            hasLoadedOnce = true
        }
        defer {
            if gen == requestGeneration { isLoading = false }
        }
        do {
            let resp = try await fetchFeed(page: page, seed: seed)
            guard gen == requestGeneration else { return }
            try Task.checkCancellation()
            randomSeed = seed
            applyResponse(resp)
            hasLoadedOnce = true
            if let snapshotKey {
                snapshotStore?.saveHomeSnapshot(resp, for: snapshotKey)
                if resp.pagination.pageSize > 0, resp.pagination.pageSize != requestedPageSize {
                    let serverPageSizeKey = CatalogSnapshotStore.HomeFeedKey(
                        scopeKey: snapshotKey.scopeKey,
                        feedRawValue: snapshotKey.feedRawValue,
                        orderRawValue: snapshotKey.orderRawValue,
                        sortRawValue: snapshotKey.sortRawValue,
                        subtitleOnly: snapshotKey.subtitleOnly,
                        page: snapshotKey.page,
                        pageSize: resp.pagination.pageSize
                    )
                    snapshotStore?.saveHomeSnapshot(resp, for: serverPageSizeKey)
                }
            }
        } catch {
            guard gen == requestGeneration, !Task.isCancelled, !(error is CancellationError) else { return }
            self.error = NetworkErrorText.message(for: error)
            hasLoadedOnce = true
        }
    }

    func nextPage() async { await goToPage(currentPage + 1) }

    func previousPage() async { await goToPage(currentPage - 1) }

    func changePageSize(_ size: Int) async {
        guard size > 0 else { return }
        pageSize = size
        if feed == .local {
            reloadLocalWorks(page: 1)
            return
        }
        await loadPage(1, seed: randomSeed)
    }

    /// 同步切换频道：优先从会话内存或磁盘快照瞬时恢复已加载频道，避免切回已浏览页签时闪现骨架占位；返回是否已由内存命中无需立即重载。
    @discardableResult
    func beginFeedSwitch(_ newFeed: HomeFeed) -> Bool {
        guard feed != newFeed else { return true }
        if (feed == .latest || feed == .popular), !isLoading, hasLoadedOnce, error == nil, !works.isEmpty {
            cachedOnlineFeeds[feed] = FeedMemorySnapshot(
                works: works,
                coverURLs: coverURLs,
                currentPage: currentPage,
                totalCount: totalCount,
                pageSize: pageSize,
                order: order,
                sort: sort,
                subtitle: subtitle,
                randomSeed: randomSeed,
                lastRequestedRandomSeed: lastRequestedRandomSeed
            )
        }
        requestGeneration += 1
        feed = newFeed
        if newFeed == .local {
            reloadLocalWorks(page: 1)
            return true
        }
        if newFeed == .personalized {
            works = []
            coverURLs = [:]
            currentPage = 1
            totalCount = 0
            error = nil
            isLoading = false
            return true
        }
        if let cached = cachedOnlineFeeds[newFeed], cached.subtitle == subtitle {
            works = cached.works
            coverURLs = cached.coverURLs
            currentPage = cached.currentPage
            totalCount = cached.totalCount
            pageSize = cached.pageSize
            if newFeed == .latest {
                order = cached.order
                sort = cached.sort
                randomSeed = cached.randomSeed
                lastRequestedRandomSeed = cached.lastRequestedRandomSeed
            }
            error = nil
            isLoading = false
            hasLoadedOnce = true
            return true
        }
        if let key = snapshotKey(feed: newFeed, order: order, sort: sort, subtitle: subtitle, page: 1, pageSize: pageSize),
           let diskCached = snapshotStore?.homeSnapshot(for: key) {
            works = []
            coverURLs = [:]
            currentPage = 1
            totalCount = 0
            applyResponse(diskCached, syncSelfHostedPageSize: false)
            error = nil
            isLoading = true
            hasLoadedOnce = true
            return false
        }
        works = []
        coverURLs = [:]
        currentPage = 1
        totalCount = 0
        error = nil
        isLoading = true
        hasLoadedOnce = false
        return false
    }

    func changeFeed(_ newFeed: HomeFeed) async {
        let didRestore = beginFeedSwitch(newFeed)
        if newFeed != .local && newFeed != .personalized && !didRestore {
            await loadFirst()
        }
    }

    private func fetchFeed(page: Int, seed: Int) async throws -> WorksResponse {
        let sub = subtitle ? 1 : 0
        switch feed {
        case .latest:
            return try await api.getWorks(page: page, pageSize: pageSize,
                                          order: order, sort: sort, subtitle: sub, seed: seed)
        case .popular:
            return try await api.getPopularWorks(page: page, pageSize: pageSize, subtitle: sub)
        case .personalized, .local:
            // 个性化与本地频道各自使用独立通道，此处不发起替代查询。
            return WorksResponse(works: [],
                                 pagination: Pagination(currentPage: 1,
                                                        pageSize: pageSize,
                                                        totalCount: 0))
        }
    }

    func applyFilters() async {
        await loadFirst()
    }

    /// 同一随机项再次点击也是换批；普通排序重复点击不发请求。
    func selectOrder(_ order: WorkOrder) async {
        guard self.order != order || order == .random else { return }
        await changeSort(order: order, sort: order.sortOnSelection(from: sort))
    }

    /// 会话身份变化时使在途请求失效，并清除旧结果。
    func resetForAccountChange(isAuthenticated: Bool) {
        requestGeneration += 1
        cachedOnlineFeeds.removeAll()
        works = []
        coverURLs = [:]
        currentPage = 1
        totalCount = 0
        error = nil
        isLoading = false
        hasLoadedOnce = false
        if order.requiresAccount && !isAuthenticated {
            order = .createdAt
            sort = .desc
        }
    }

    /// 应用排序并刷新第一页，同时切回支持排序的最新频道。
    func changeSort(order: WorkOrder, sort: WorkSort) async {
        self.order = order
        self.sort = order.normalizedSort(sort)
        if feed != .latest { feed = .latest }
        await loadFirst()
    }

    // MARK: - 内部

    private func applyResponse(_ resp: WorksResponse, syncSelfHostedPageSize: Bool = true) {
        works = resp.works
        totalCount = resp.pagination.totalCount
        if syncSelfHostedPageSize, api.client.isSelfHostedActive, resp.pagination.pageSize > 0 {
            pageSize = resp.pagination.pageSize
        }
        cacheCovers(for: resp.works)
        if (feed == .latest || feed == .popular), !resp.works.isEmpty {
            cachedOnlineFeeds[feed] = FeedMemorySnapshot(
                works: works,
                coverURLs: coverURLs,
                currentPage: currentPage,
                totalCount: totalCount,
                pageSize: pageSize,
                order: order,
                sort: sort,
                subtitle: subtitle,
                randomSeed: randomSeed,
                lastRequestedRandomSeed: lastRequestedRandomSeed
            )
        }
    }

    private func snapshotKey(
        feed: HomeFeed,
        order: WorkOrder,
        sort: WorkSort,
        subtitle: Bool,
        page: Int,
        pageSize: Int
    ) -> CatalogSnapshotStore.HomeFeedKey? {
        guard feed != .local, feed != .personalized, order != .random else { return nil }
        let scope = CatalogSnapshotStore.scopeKey(for: api.client, accountKey: snapshotAccountKey)
        return CatalogSnapshotStore.HomeFeedKey(
            scopeKey: scope,
            feedRawValue: feed.rawValue,
            orderRawValue: order.rawValue,
            sortRawValue: sort.rawValue,
            subtitleOnly: subtitle,
            page: page,
            pageSize: pageSize
        )
    }

    // MARK: - 封面缓存

    private func cacheCovers(for works: [Work]) {
        for work in works {
            if coverURLs[work.id] == nil {
                coverURLs[work.id] = api.coverURL(workId: work.id, type: "main")
            }
        }
    }
}

/// 首页频道。
enum HomeFeed: String, CaseIterable, Identifiable {
    case latest, popular, personalized, local

    static var onlineCases: [HomeFeed] { [.latest, .popular, .personalized] }

    var id: String { rawValue }

    /// 界面文案：`Text` 只有拿到 `LocalizedStringKey` 才会查 `Localizable.strings`。
    var label: LocalizedStringKey {
        switch self {
        case .latest:       return "最新"
        case .popular:      return "热门"
        case .personalized: return "推荐"
        case .local:        return "本地"
        }
    }
}

/// 卡片信息密度。
enum CardDensity: String, CaseIterable, Identifiable {
    case compact, detail
    var id: String { rawValue }

    /// 界面文案；当前仓库内暂无消费点，保留为可翻译类型以免日后 `Text` 漏翻。
    var label: LocalizedStringKey {
        switch self {
        case .compact: return "紧凑"
        case .detail:  return "详细"
        }
    }

    var maxTags: Int {
        switch self {
        case .compact: return 4
        case .detail:  return Int.max
        }
    }
}
