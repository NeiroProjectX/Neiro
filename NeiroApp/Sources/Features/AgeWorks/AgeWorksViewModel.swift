import Foundation
import Observation

/// 按年龄分级查询作品，并在请求失败时恢复与旧列表一致的分页和筛选状态。
@Observable
@MainActor
final class AgeWorksViewModel {

    /// 搜索接口支持的年龄分级；原始值用于 `$age:<value>$` 表达式。
    enum Group: String, CaseIterable, Hashable, Identifiable {
        case general  // 全年龄
        case r15      // R15
        case adult    // R18

        var id: String { rawValue }

        var displayLabel: String {
            switch self {
            case .general: return "全年龄"
            case .r15:     return "R15"
            case .adult:   return "R18"
            }
        }

        /// 从 `Work.age` 字符串推断分组；未知返回 nil，不猜测显示。
        init?(from age: String?) {
            guard let age, !age.isEmpty else { return nil }
            let lower = age.lowercased()
            if lower.contains("adult") || lower.contains("r18") {
                self = .adult
            } else if lower.contains("r15") {
                self = .r15
            } else if lower.contains("general") || lower.contains("all") {
                self = .general
            } else {
                return nil
            }
        }
    }

    let group: Group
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

    let api: AsmrAPI
    let originRoute: APIOriginRoute?

    /// generation 防迟到：每次加载递增，响应提交前校验代次，过期响应丢弃。
    private var generation: Int = 0

    private var successBaseline = PaginationSuccessBaseline(page: 1, pageSize: 20)

    init(group: Group, api: AsmrAPI, originRoute: APIOriginRoute? = nil) {
        self.group = group
        self.api = api
        self.originRoute = originRoute
    }

    var expression: String {
        SearchExpressionSerializer.serialize([
            .structured(namespace: .age, value: group.rawValue, negated: false)
        ])
    }

    private func fetchWorksPage(
        page: Int,
        pageSize: Int,
        order: WorkOrder,
        sort: WorkSort,
        subtitle: Int
    ) async throws -> WorksResponse {
        let isSelfHostedTarget = originRoute?.isSelfHosted ?? api.client.isSelfHostedActive
        if isSelfHostedTarget {
            switch group {
            case .general:
                return try await api.getWorks(
                    page: page, pageSize: pageSize, order: order, sort: sort,
                    subtitle: subtitle, nsfw: 1, originRoute: originRoute
                )
            case .adult:
                return try await api.getWorks(
                    page: page, pageSize: pageSize, order: order, sort: sort,
                    subtitle: subtitle, nsfw: 2, originRoute: originRoute
                )
            case .r15:
                return WorksResponse(
                    works: [],
                    pagination: Pagination(currentPage: page, pageSize: pageSize, totalCount: 0)
                )
            }
        }
        return try await api.search(
            expression: expression,
            page: page, pageSize: pageSize,
            order: order, sort: sort,
            subtitle: subtitle,
            originRoute: originRoute
        )
    }

    /// 刷新第一页；失败保留旧列表并恢复最后成功的分页和筛选条件。
    func loadFirst() async {
        isLoading = true
        error = nil
        currentPage = 1
        generation += 1
        let gen = generation
        let requestedPage = 1
        let requestedPageSize = pageSize
        let requestedOrder = order
        let requestedSort = sort
        let requestedSubtitle = subtitle
        var succeeded = false
        var resp: WorksResponse?
        var failureMessage: String?
        do {
            resp = try await fetchWorksPage(
                page: requestedPage,
                pageSize: requestedPageSize,
                order: requestedOrder,
                sort: requestedSort,
                subtitle: requestedSubtitle ? 1 : 0
            )
            succeeded = true
        } catch {
            failureMessage = NetworkErrorText.message(for: error)
        }
        guard let d = successBaseline.resolve(
            requestedPage: requestedPage,
            requestedPageSize: requestedPageSize,
            succeeded: succeeded,
            generationMatches: gen == generation,
            requestedOrder: requestedOrder,
            requestedSort: requestedSort,
            requestedSubtitle: requestedSubtitle
        ) else { return }  // 迟到：不改任何状态（包括 isLoading）
        var effectivePageSize = requestedPageSize
        if succeeded, let resp {
            works = resp.works
            totalCount = resp.pagination.totalCount
            let isSelfHostedTarget = originRoute?.isSelfHosted ?? api.client.isSelfHostedActive
            if isSelfHostedTarget, resp.pagination.pageSize > 0 {
                effectivePageSize = resp.pagination.pageSize
            }
            cacheCovers(for: resp.works)
        } else if let msg = failureMessage {
            self.error = msg
        }
        let resolvedBaseline: PaginationSuccessBaseline
        if succeeded, effectivePageSize != d.displayPageSize {
            resolvedBaseline = PaginationSuccessBaseline(
                page: d.displayPage,
                pageSize: effectivePageSize,
                order: d.displayOrder,
                sort: d.displaySort,
                subtitle: d.displaySubtitle
            )
        } else {
            resolvedBaseline = d.newBaseline
        }
        currentPage = d.displayPage
        pageSize = effectivePageSize
        order = d.displayOrder
        sort = d.displaySort
        subtitle = d.displaySubtitle
        successBaseline = resolvedBaseline
        isLoading = false
    }

    /// 翻页确认时同步置为加载态，避免回到顶部时先闪现旧页卡片。
    func beginPageTransition() {
        isLoading = true
        error = nil
    }

    /// 替换为指定页；失败恢复成功基线。分页控件先更新绑定，因此页码相同仍须请求。
    func goToPage(_ page: Int) async {
        let target = min(max(1, page), totalPages)
        isLoading = true
        error = nil
        currentPage = target
        generation += 1
        let gen = generation
        let requestedPage = target
        let requestedPageSize = pageSize
        let requestedOrder = order
        let requestedSort = sort
        let requestedSubtitle = subtitle
        var succeeded = false
        var resp: WorksResponse?
        var failureMessage: String?
        do {
            resp = try await fetchWorksPage(
                page: requestedPage,
                pageSize: requestedPageSize,
                order: requestedOrder,
                sort: requestedSort,
                subtitle: requestedSubtitle ? 1 : 0
            )
            succeeded = true
        } catch {
            failureMessage = NetworkErrorText.message(for: error)
        }
        guard let d = successBaseline.resolve(
            requestedPage: requestedPage,
            requestedPageSize: requestedPageSize,
            succeeded: succeeded,
            generationMatches: gen == generation,
            requestedOrder: requestedOrder,
            requestedSort: requestedSort,
            requestedSubtitle: requestedSubtitle
        ) else { return }  // 迟到：不改任何状态（包括 isLoading）
        var effectivePageSize = requestedPageSize
        if succeeded, let resp {
            works = resp.works
            totalCount = resp.pagination.totalCount
            let isSelfHostedTarget = originRoute?.isSelfHosted ?? api.client.isSelfHostedActive
            if isSelfHostedTarget, resp.pagination.pageSize > 0 {
                effectivePageSize = resp.pagination.pageSize
            }
            cacheCovers(for: resp.works)
        } else if let msg = failureMessage {
            self.error = msg
        }
        let resolvedBaseline: PaginationSuccessBaseline
        if succeeded, effectivePageSize != d.displayPageSize {
            resolvedBaseline = PaginationSuccessBaseline(
                page: d.displayPage,
                pageSize: effectivePageSize,
                order: d.displayOrder,
                sort: d.displaySort,
                subtitle: d.displaySubtitle
            )
        } else {
            resolvedBaseline = d.newBaseline
        }
        currentPage = d.displayPage
        pageSize = effectivePageSize
        order = d.displayOrder
        sort = d.displaySort
        subtitle = d.displaySubtitle
        successBaseline = resolvedBaseline
        isLoading = false
    }

    func applyFilters() async { await loadFirst() }

    private func cacheCovers(for works: [Work]) {
        for work in works where coverURLs[work.id] == nil {
            coverURLs[work.id] = api.coverURL(workId: work.id, type: "main", originRoute: originRoute)
        }
    }
}

// MARK: - 查询状态失败回滚纯决策

/// 保存最后成功的分页和筛选条件，避免请求失败后旧列表与新控件状态错配。
/// 控件在发起请求前已更新绑定，不能用请求入口的当前值作为回滚基线。
internal struct PaginationSuccessBaseline: Equatable {
    internal let page: Int
    internal let pageSize: Int
    internal let order: WorkOrder
    internal let sort: WorkSort
    internal let subtitle: Bool

    internal init(page: Int, pageSize: Int,
                  order: WorkOrder = .release,
                  sort: WorkSort = .desc,
                  subtitle: Bool = false) {
        self.page = page
        self.pageSize = pageSize
        self.order = order
        self.sort = sort
        self.subtitle = subtitle
    }

    /// 成功时采用请求条件，失败时恢复旧基线；过期响应返回 nil，调用方不得更新状态。
    internal func resolve(
        requestedPage: Int,
        requestedPageSize: Int,
        succeeded: Bool,
        generationMatches: Bool,
        requestedOrder: WorkOrder = .release,
        requestedSort: WorkSort = .desc,
        requestedSubtitle: Bool = false
    ) -> PaginationLoadOutcome? {
        guard generationMatches else { return nil }
        if succeeded {
            let next = PaginationSuccessBaseline(
                page: requestedPage, pageSize: requestedPageSize,
                order: requestedOrder, sort: requestedSort, subtitle: requestedSubtitle
            )
            return PaginationLoadOutcome(
                displayPage: requestedPage,
                displayPageSize: requestedPageSize,
                displayOrder: requestedOrder,
                displaySort: requestedSort,
                displaySubtitle: requestedSubtitle,
                newBaseline: next
            )
        } else {
            return PaginationLoadOutcome(
                displayPage: page,
                displayPageSize: pageSize,
                displayOrder: order,
                displaySort: sort,
                displaySubtitle: subtitle,
                newBaseline: self
            )
        }
    }
}

/// 一次加载后应写回 VM 的完整查询状态（纯决策结果）。
internal struct PaginationLoadOutcome: Equatable {
    internal let displayPage: Int
    internal let displayPageSize: Int
    internal let displayOrder: WorkOrder
    internal let displaySort: WorkSort
    internal let displaySubtitle: Bool
    internal let newBaseline: PaginationSuccessBaseline
}
