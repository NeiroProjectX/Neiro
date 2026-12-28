import Foundation
import Observation

/// 从公开随机推荐接口加载作品，独立于个性化推荐且无需登录。
@Observable
@MainActor
final class PublicRecommendationService {
    enum State: Equatable {
        case idle
        case loading
        case loaded
        case error(String)
    }

    // MARK: - 状态

    private(set) var works: [Work] = []
    private(set) var state: State = .idle
    private(set) var currentPage: Int = 1
    private(set) var totalCount: Int = 0
    private(set) var pageSize: Int = 20
    private(set) var coverURLs: [Int: URL] = [:]

    private var seed: Int = 21

    var totalPages: Int {
        Pagination.pageCount(totalCount: totalCount, pageSize: pageSize)
    }

    private var requestGeneration = 0
    private var loadedSubtitle: Int?

    /// 最近失败请求的参数；重试时复用，成功后清除。
    private struct FailedContext: Equatable {
        let seed: Int
        let page: Int
        let pageSize: Int
        let subtitle: Int
    }
    private var failedContext: FailedContext? = nil

    let api: AsmrAPI

    init(api: AsmrAPI, defaults: UserDefaults = .standard) {
        self.api = api
        self.pageSize = InteractionPreferences.defaultHomePageSize(defaults: defaults)
    }

    // MARK: - 加载

    /// 页面重新出现时保留当前分页和随机批次，只有未加载、失败或筛选改变才重新加载。
    func loadFirstIfNeeded(subtitle: Int) async {
        guard state != .loaded || loadedSubtitle != subtitle else { return }
        await loadFirst(subtitle: subtitle)
    }

    /// 加载或刷新第一页，成功后以新 seed 提交结果；失败时保留当前结果。
    func loadFirst(subtitle: Int) async {
        let candidateSeed = Int.random(in: 1...1_000_000_000)
        await fetchNewBatch(candidateSeed: candidateSeed, subtitle: subtitle)
    }

    /// 翻页确认时在置顶前同步置为加载态，消除滚回顶部时的旧页闪现。
    func beginPageTransition() {
        state = .loading
    }

    /// 替换为指定页的结果，沿用当前 seed；失败时恢复页码并保留已展示作品。
    func goToPage(_ page: Int, subtitle: Int) async {
        let target = min(max(1, page), totalPages)
        await fetch(page: target, subtitle: subtitle, rollbackOnFail: true, rollbackPageSize: nil)
    }

    /// 更改每页条数并加载第一页；失败时恢复原页大小与页码。
    func changePageSize(_ size: Int, subtitle: Int) async {
        guard size > 0 else {
            if state == .loading { state = works.isEmpty ? .idle : .loaded }
            return
        }
        let previousPageSize = pageSize
        pageSize = size
        await fetch(page: 1, subtitle: subtitle, rollbackOnFail: true, rollbackPageSize: previousPageSize)
    }

    /// 重试最近失败的请求；若无失败上下文，则重试当前页。
    func retry(subtitle: Int) async {
        if let ctx = failedContext {
            await retryContext(ctx)
        } else {
            await fetch(page: currentPage, subtitle: subtitle, rollbackOnFail: false, rollbackPageSize: nil)
        }
    }

    // MARK: - 内部

    private func fetchNewBatch(candidateSeed: Int, subtitle: Int) async {
        requestGeneration += 1
        let gen = requestGeneration
        state = .loading
        do {
            let resp = try await api.getPublicRecommendation(
                page: 1, pageSize: pageSize, subtitle: subtitle, seed: candidateSeed)
            guard gen == requestGeneration else { return }
            try Task.checkCancellation()
            seed = candidateSeed
            currentPage = 1
            applyResponse(resp, subtitle: subtitle)
            failedContext = nil
            state = .loaded
        } catch {
            guard gen == requestGeneration else { return }
            if error is CancellationError || Task.isCancelled {
                state = works.isEmpty ? .idle : .loaded
                return
            }
            failedContext = FailedContext(seed: candidateSeed, page: 1, pageSize: pageSize, subtitle: subtitle)
            state = .error(friendlyError(error))
        }
    }

    private func retryContext(_ ctx: FailedContext) async {
        requestGeneration += 1
        let gen = requestGeneration
        state = .loading
        do {
            let resp = try await api.getPublicRecommendation(
                page: ctx.page, pageSize: ctx.pageSize, subtitle: ctx.subtitle, seed: ctx.seed)
            guard gen == requestGeneration else { return }
            try Task.checkCancellation()
            seed = ctx.seed
            currentPage = ctx.page
            pageSize = ctx.pageSize
            applyResponse(resp, subtitle: ctx.subtitle)
            failedContext = nil
            state = .loaded
        } catch {
            guard gen == requestGeneration else { return }
            if error is CancellationError || Task.isCancelled {
                state = works.isEmpty ? .idle : .loaded
            } else {
                state = .error(friendlyError(error))
            }
        }
    }

    private func fetch(page: Int, subtitle: Int, rollbackOnFail: Bool, rollbackPageSize: Int?) async {
        requestGeneration += 1
        let gen = requestGeneration
        let previousPage = currentPage
        let attemptedPageSize = pageSize
        state = .loading
        currentPage = page
        do {
            let resp = try await api.getPublicRecommendation(
                page: page, pageSize: attemptedPageSize, subtitle: subtitle, seed: seed)
            guard gen == requestGeneration else { return }
            try Task.checkCancellation()
            applyResponse(resp, subtitle: subtitle)
            failedContext = nil
            state = .loaded
        } catch {
            guard gen == requestGeneration else { return }
            if rollbackOnFail { currentPage = previousPage }
            if let rps = rollbackPageSize { pageSize = rps }
            if error is CancellationError || Task.isCancelled {
                state = works.isEmpty ? .idle : .loaded
                return
            }
            failedContext = FailedContext(seed: seed, page: page, pageSize: attemptedPageSize, subtitle: subtitle)
            state = .error(friendlyError(error))
        }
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
        case .transport:
            return "网络连接失败，请检查网络后重试"
        default:
            return "推荐加载失败，请稍后重试"
        }
    }
}
