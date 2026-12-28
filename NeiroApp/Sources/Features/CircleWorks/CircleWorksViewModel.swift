import Foundation
import Observation

/// 按社团分页查询作品，并应用排序与字幕筛选。
@Observable
@MainActor
final class CircleWorksViewModel {
    let circle: Work.Circle
    var works: [Work] = []
    var isLoading: Bool = false
    var error: String?

    var currentPage: Int = 1
    var totalCount: Int = 0
    var pageSize: Int = 20

    var totalPages: Int {
        Pagination.pageCount(totalCount: totalCount, pageSize: pageSize)
    }

    var order: WorkOrder = .release
    var sort: WorkSort = .desc
    var subtitle: Bool = false

    private(set) var coverURLs: [Int: URL] = [:]

    private var loadGeneration: UInt64 = 0

    let api: AsmrAPI
    let originRoute: APIOriginRoute?

    init(circle: Work.Circle, api: AsmrAPI, originRoute: APIOriginRoute? = nil) {
        self.circle = circle
        self.api = api
        self.originRoute = originRoute
    }

    func loadFirst() async { await loadPage(1) }

    /// 翻页确认时同步置为加载态，避免回到顶部时先闪现旧页卡片。
    func beginPageTransition() {
        isLoading = true
        error = nil
    }

    /// NumericPaginationBar 先改 binding 再触发 onApply，相等时仍需重新请求。
    func goToPage(_ page: Int) async {
        await loadPage(min(max(1, page), totalPages))
    }

    private func loadPage(_ page: Int) async {
        loadGeneration &+= 1
        let generation = loadGeneration
        isLoading = true
        error = nil
        currentPage = page
        defer {
            if generation == loadGeneration { isLoading = false }
        }
        do {
            let response = try await api.getWorksByCircle(
                circleId: circle.id, page: page, pageSize: pageSize,
                order: order, sort: sort, subtitle: subtitle ? 1 : 0,
                originRoute: originRoute)
            guard generation == loadGeneration, !Task.isCancelled else { return }
            works = response.works
            totalCount = response.pagination.totalCount
            let isSelfHostedTarget = originRoute?.isSelfHosted ?? api.client.isSelfHostedActive
            if isSelfHostedTarget, response.pagination.pageSize > 0 {
                pageSize = response.pagination.pageSize
            }
            cacheCovers(for: response.works)
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            self.error = NetworkErrorText.message(for: error)
        }
    }

    func nextPage() async { await goToPage(currentPage + 1) }
    func previousPage() async { await goToPage(currentPage - 1) }

    func applyFilters() async { await loadFirst() }

    private func cacheCovers(for works: [Work]) {
        for work in works {
            if coverURLs[work.id] == nil {
                coverURLs[work.id] = api.coverURL(workId: work.id, type: "main", originRoute: originRoute)
            }
        }
    }
}
