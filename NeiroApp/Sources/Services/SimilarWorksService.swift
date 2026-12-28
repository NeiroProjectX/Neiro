import Foundation
import Observation

/// Loads similar works with state and request generations isolated by work ID.
/// Failures remain local to the affected work and preserve its existing results.
@Observable
@MainActor
final class SimilarWorksService {
    enum State: Equatable {
        case idle
        case loading
        case loaded
        case error(String)
    }

    /// Recommendations and pagination state for one work.
    struct WorkState: Equatable {
        var works: [Work] = []
        var state: State = .idle
        var currentPage: Int = 1
        var totalCount: Int = 0
        var pageSize: Int = 20
        var coverURLs: [Int: URL] = [:]
        var hasLoadedOnce: Bool = false

        var totalPages: Int {
            Pagination.pageCount(totalCount: totalCount, pageSize: pageSize)
        }
    }

    private(set) var states: [Int: WorkState] = [:]
    private var requestGenerations: [Int: Int] = [:]
    private var sessionGeneration: Int = 0


    private let fetchWorks: @Sendable (Int, Int, Int) async throws -> WorksResponse
    private let coverURL: (Int) -> URL?

    init(fetchWorks: @escaping @Sendable (Int, Int, Int) async throws -> WorksResponse,
         coverURL: @escaping (Int) -> URL?) {
        self.fetchWorks = fetchWorks
        self.coverURL = coverURL
    }

    convenience init(api: AsmrAPI, originRoute: APIOriginRoute? = nil) {
        self.init(
            fetchWorks: { try await api.getSimilarWorks(itemID: $0, page: $1, pageSize: $2, originRoute: originRoute) },
            coverURL: { api.coverURL(workId: $0, type: "main", originRoute: originRoute) }
        )
    }


    /// Returns state for a work, using an idle value before its first request.
    func state(for workID: Int) -> WorkState {
        states[workID] ?? WorkState()
    }

    func isLoading(_ workID: Int) -> Bool {
        states[workID]?.state == .loading
    }


    func loadFirst(workID: Int, excludeWorkID: Int) async {
        let size = state(for: workID).pageSize
        await loadPage(workID: workID, page: 1, pageSize: size, excludeWorkID: excludeWorkID)
    }

    func goToPage(workID: Int, page: Int, excludeWorkID: Int) async {
        let st = state(for: workID)
        let target = min(max(1, page), st.totalPages)
        await loadPage(workID: workID, page: target, pageSize: st.pageSize, excludeWorkID: excludeWorkID)
    }

    func changePageSize(workID: Int, size: Int, excludeWorkID: Int) async {
        guard size > 0 else { return }
        await loadPage(workID: workID, page: 1, pageSize: size, excludeWorkID: excludeWorkID)
    }

    /// 页码、页大小与结果一起提交；失败或取消时保留当前页。
    private func loadPage(workID: Int, page: Int, pageSize: Int, excludeWorkID: Int) async {
        guard states[workID]?.state != .loading else { return }
        requestGenerations[workID, default: 0] += 1
        let generation = requestGenerations[workID] ?? 0
        let session = sessionGeneration
        var st = state(for: workID)
        st.state = .loading
        states[workID] = st
        do {
            let response = try await fetchWorks(workID, page, pageSize)
            guard session == sessionGeneration, generation == requestGenerations[workID] else { return }
            try Task.checkCancellation()
            applyResponse(response, excludeWorkID: excludeWorkID, st: &st)
            st.state = .loaded
            st.hasLoadedOnce = true
            states[workID] = st
        } catch {
            guard session == sessionGeneration, generation == requestGenerations[workID] else { return }
            if Task.isCancelled || error is CancellationError {
                cancel(workID: workID)
                return
            }
            st.state = .error(friendlyError(error))
            states[workID] = st
        }
    }

    func cancel(workID: Int) {
        requestGenerations[workID, default: 0] += 1
        guard var st = states[workID], st.state == .loading else { return }
        st.state = st.hasLoadedOnce ? .loaded : .idle
        states[workID] = st
    }

    /// 切换数据源或账号时清空全部相似作品缓存并使在途请求失效。
    func clearAll() {
        sessionGeneration &+= 1
        requestGenerations.removeAll()
        states.removeAll()
    }


    // Keep server pagination totals even when duplicate or excluded IDs shorten the displayed page.
    private func applyResponse(_ resp: WorksResponse, excludeWorkID: Int, st: inout WorkState) {
        var seen = Set<Int>()
        var filtered: [Work] = []
        for w in resp.works where w.id != excludeWorkID && !seen.contains(w.id) {
            seen.insert(w.id)
            filtered.append(w)
        }
        st.works = filtered
        st.totalCount = resp.pagination.totalCount
        st.currentPage = max(1, resp.pagination.currentPage)
        st.pageSize = resp.pagination.pageSize
        st.coverURLs.removeAll()
        for w in filtered where st.coverURLs[w.id] == nil {
            st.coverURLs[w.id] = coverURL(w.id)
        }
    }

    private func friendlyError(_ error: Error) -> String {
        guard let apiError = error as? AsmrAPIError else {
            return "相似作品加载失败，请稍后重试"
        }
        switch apiError {
        case .transport:
            return "网络未连接"
        default:
            return "相似作品加载失败，请稍后重试"
        }
    }
}
