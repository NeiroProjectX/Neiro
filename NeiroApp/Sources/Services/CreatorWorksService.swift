import Foundation
import Observation

/// 分别加载社团与声优作品，按原声优顺序交错合并结果。
/// 请求按作品隔离；单个来源失败保留旧结果，不阻断其余来源。
@MainActor
@Observable
final class CreatorWorksService {
    /// 服务端排序与字幕筛选条件。
    struct Filter: Equatable, Sendable {
        var order: WorkOrder = .release
        var sort: WorkSort = .desc
        var subtitle: Bool = false
    }

    /// 单个源（社团或某 VA）的加载状态与分页。
    struct SourceState: Equatable {
        var works: [Work] = []
        /// 独立保留服务端默认第一页；完整列表翻页与筛选不污染详情预览。
        var firstPageWorks: [Work] = []
        var totalCount: Int = 0
        var currentPage: Int = 1
        var pageSize: Int = 20
        var filter: Filter = Filter()
        var hasLoadedOnce: Bool = false
        var error: String?

        var totalPages: Int {
            Pagination.pageCount(totalCount: totalCount, pageSize: pageSize)
        }

        var hasNextPage: Bool {
            currentPage * pageSize < totalCount
        }
    }

    /// 单个 workID 的关联作品聚合状态。
    struct WorkState: Equatable {
        var circle: SourceState = SourceState()
        var voiceActors: [String: SourceState] = [:]
        /// 原始 VA 顺序（来自作品 `vas`，去空保序去重）。
        var vaOrder: [String] = []
        /// 由各来源最近一次成功的第一页派生，避免合并结果与来源状态分别写入。
        var vaMerged: [Work] {
            CreatorWorksService.roundRobinMerge(
                vaResults: voiceActors.mapValues { $0.firstPageWorks },
                vaOrder: vaOrder
            )
        }
        var state: LoadState = .idle
        var hasLoadedOnce: Bool = false
    }

    enum LoadState: Equatable {
        case idle
        case loading
        case loaded
        case error(String)
    }

    private(set) var states: [Int: WorkState] = [:]
    /// 全量社团分页快照独立于相关作品列表页状态，避免 UI 分页影响系列查找。
    private(set) var completeCircleCatalogs: [Int: CircleCatalogState] = [:]
    private var circleCatalogLoadsInProgress: Set<Int> = []
    private var circleCatalogLoadRuns: Set<Int> = []
    private var circleCatalogGenerations: [Int: Int] = [:]
    /// 请求代次（per workID）：`cancel` 或任一新操作递增，丢弃旧响应。
    private var requestGenerations: [Int: Int] = [:]
    private var sessionGeneration: Int = 0

    private let defaultPageSize: Int = 20
    private let catalogPageSize: Int = 40
    private let maximumCatalogPages = 200

    struct CircleCatalogState: Equatable {
        var works: [Work] = []
        var totalCount = 0
        var pageSize = 40
        var nextPage = 1
        var isComplete = false
        var isLoading = false
        var error: String?
    }
    private let concurrencyLimit: Int = 3

    private let fetchCircleFiltered: @Sendable (Int, Int, Int, Filter) async throws -> WorksResponse
    private let fetchVoiceActorFiltered: @Sendable (String, Int, Int, Filter) async throws -> WorksResponse

    /// 注入带筛选条件的分页请求；闭包参数依次为来源 ID、页码、每页条数与筛选条件。
    init(fetchCircle: @escaping @Sendable (Int, Int, Int, Filter) async throws -> WorksResponse,
         fetchVoiceActor: @escaping @Sendable (String, Int, Int, Filter) async throws -> WorksResponse) {
        self.fetchCircleFiltered = fetchCircle
        self.fetchVoiceActorFiltered = fetchVoiceActor
    }

    /// 注入分页请求；闭包参数依次为来源 ID、页码和每页条数。
    convenience init(fetchCircle: @escaping @Sendable (Int, Int, Int) async throws -> WorksResponse,
                     fetchVoiceActor: @escaping @Sendable (String, Int, Int) async throws -> WorksResponse) {
        self.init(
            fetchCircle: { circleId, page, pageSize, _ in
                try await fetchCircle(circleId, page, pageSize)
            },
            fetchVoiceActor: { vaId, page, pageSize, _ in
                try await fetchVoiceActor(vaId, page, pageSize)
            }
        )
    }

    /// 使用 API 查询关联作品并透传排序、字幕筛选与指定来源路由。
    convenience init(api: AsmrAPI, originRoute: APIOriginRoute? = nil) {
        self.init(
            fetchCircle: { try await api.getWorksByCircle(circleId: $0, page: $1, pageSize: $2,
                                                          order: $3.order, sort: $3.sort,
                                                          subtitle: $3.subtitle ? 1 : 0,
                                                          originRoute: originRoute) },
            fetchVoiceActor: { try await api.getWorksByVa(vaId: $0, page: $1, pageSize: $2,
                                                          order: $3.order, sort: $3.sort,
                                                          subtitle: $3.subtitle ? 1 : 0,
                                                          originRoute: originRoute) }
        )
    }


    /// workID 的状态（只读视图，不存在时返回默认 idle）。
    func state(for workID: Int) -> WorkState {
        states[workID] ?? WorkState()
    }

    func isLoading(_ workID: Int) -> Bool {
        states[workID]?.state == .loading
    }

    /// 来源总页数独立保留，不把跨声优重复作品累加成虚假的全局总数。
    func hasMoreVoiceActorWorks(_ workID: Int) -> Bool {
        guard let st = states[workID] else { return false }
        return st.vaOrder.contains { (st.voiceActors[$0]?.totalPages ?? 1) > 1 }
    }

    func voiceActorState(for workID: Int, vaId: String) -> SourceState? {
        states[workID]?.voiceActors[vaId]
    }

    func circleCatalog(for circleID: Int) -> CircleCatalogState {
        completeCircleCatalogs[circleID] ?? CircleCatalogState()
    }

    /// 按页加载社团目录，失败或中断时自上次提交页之后断点续拉。
    @discardableResult
    func loadNextCircleCatalogPage(circleID: Int) async -> CircleCatalogState {
        guard circleID > 0 else { return CircleCatalogState(error: "invalid circle id") }
        var current = completeCircleCatalogs[circleID] ?? CircleCatalogState(pageSize: catalogPageSize)
        guard !current.isComplete, !circleCatalogLoadsInProgress.contains(circleID) else { return current }

        circleCatalogLoadsInProgress.insert(circleID)
        let generation = circleCatalogGenerations[circleID, default: 0]
        let session = sessionGeneration
        defer {
            if session == sessionGeneration {
                circleCatalogLoadsInProgress.remove(circleID)
            }
        }
        let requestedPage = current.nextPage
        let pageSize = current.pageSize > 0 ? current.pageSize : catalogPageSize
        current.isLoading = true
        current.error = nil
        completeCircleCatalogs[circleID] = current

        do {
            let response = try await fetchCircleFiltered(circleID, requestedPage, pageSize, Filter())
            guard session == sessionGeneration else { return current }
            guard circleCatalogGenerations[circleID, default: 0] == generation else {
                var latest = completeCircleCatalogs[circleID] ?? current
                latest.isLoading = false
                completeCircleCatalogs[circleID] = latest
                return latest
            }
            guard !Task.isCancelled else {
                current.isLoading = false
                completeCircleCatalogs[circleID] = current
                return current
            }
            guard response.pagination.currentPage == requestedPage,
                  response.pagination.pageSize > 0 else {
                current.isLoading = false
                current.error = "circle pagination response did not match the requested page"
                completeCircleCatalogs[circleID] = current
                return current
            }
            var byID = Dictionary(uniqueKeysWithValues: current.works.map { ($0.id, $0) })
            for work in response.works where work.id > 0 { byID[work.id] = work }
            current.works = byID.values.sorted { lhs, rhs in
                if lhs.release != rhs.release { return (lhs.release ?? "") < (rhs.release ?? "") }
                return lhs.id < rhs.id
            }
            current.totalCount = response.pagination.totalCount
            current.pageSize = response.pagination.pageSize
            let totalPages = Pagination.pageCount(totalCount: current.totalCount, pageSize: current.pageSize)
            current.isComplete = requestedPage >= totalPages
            current.nextPage = current.isComplete ? requestedPage : requestedPage + 1
            current.isLoading = false
        } catch {
            guard session == sessionGeneration,
                  circleCatalogGenerations[circleID, default: 0] == generation else {
                return current
            }
            current.isLoading = false
            if !Task.isCancelled { current.error = String(describing: error) }
        }
        guard session == sessionGeneration,
              circleCatalogGenerations[circleID, default: 0] == generation else {
            return current
        }
        completeCircleCatalogs[circleID] = current
        return current
    }

    func cancelCircleCatalogLoading(circleID: Int) {
        circleCatalogGenerations[circleID, default: 0] += 1
        var state = completeCircleCatalogs[circleID] ?? CircleCatalogState(pageSize: catalogPageSize)
        state.isLoading = false
        completeCircleCatalogs[circleID] = state
    }

    /// 循环加载社团目录直至完整或达到安全预算上限。
    @discardableResult
    func loadCompleteCircleCatalog(circleID: Int, maximumPages: Int = 200) async -> CircleCatalogState {
        guard circleID > 0 else { return CircleCatalogState(error: "invalid circle id") }
        if circleCatalogLoadRuns.contains(circleID) {
            let waitDeadline = Date().addingTimeInterval(120)
            while circleCatalogLoadRuns.contains(circleID) && !Task.isCancelled && Date() < waitDeadline {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            if Task.isCancelled { return circleCatalog(for: circleID) }
            if circleCatalogLoadRuns.contains(circleID) {
                var latest = circleCatalog(for: circleID)
                latest.error = "circle catalog request timed out"
                return latest
            }
            if circleCatalog(for: circleID).isComplete { return circleCatalog(for: circleID) }
        }
        circleCatalogLoadRuns.insert(circleID)
        let session = sessionGeneration
        defer {
            if session == sessionGeneration {
                circleCatalogLoadRuns.remove(circleID)
            }
        }
        let budget = max(1, min(maximumPages, maximumCatalogPages))
        let runGeneration = circleCatalogGenerations[circleID, default: 0]
        var result = circleCatalog(for: circleID)
        for _ in 0..<budget where !result.isComplete {
            if Task.isCancelled || session != sessionGeneration || circleCatalogGenerations[circleID, default: 0] != runGeneration { break }
            result = await loadNextCircleCatalogPage(circleID: circleID)
            if result.error != nil { break }
        }
        guard session == sessionGeneration else { return circleCatalog(for: circleID) }
        if !Task.isCancelled, !result.isComplete, result.error == nil, !result.isLoading {
            result.error = "circle catalog page budget reached"
            completeCircleCatalogs[circleID] = result
        }
        return circleCatalog(for: circleID)
    }

    /// 加载关联作品并排除当前作品；已有加载进行时忽略调用。
    /// 无效社团 ID 跳过该来源，声优按传入顺序去空、去重后合并。
    func load(workID: Int, circleId: Int?, vas: [Va], excludeWorkID: Int) async {
        var st = states[workID] ?? WorkState()
        if st.state == .loading { return }
        requestGenerations[workID, default: 0] += 1
        let gen = requestGenerations[workID] ?? 0

        var vaOrder: [String] = []
        var seenVa = Set<String>()
        for va in vas {
            let id = va.id
            guard !id.isEmpty, !seenVa.contains(id) else { continue }
            seenVa.insert(id)
            vaOrder.append(id)
        }

        var sources: [Source] = []
        if let circleId, circleId > 0 {
            sources.append(.circle(circleId: circleId, page: 1, pageSize: defaultPageSize))
        }
        for vaId in vaOrder {
            sources.append(.voiceActor(vaId: vaId, page: 1, pageSize: defaultPageSize))
        }

        if sources.isEmpty {
            st.state = .loaded
            st.vaOrder = []
            st.circle = SourceState()
            st.voiceActors.removeAll()
            st.hasLoadedOnce = true
            states[workID] = st
            return
        }

        st.state = .loading
        st.vaOrder = vaOrder
        states[workID] = st
        let session = sessionGeneration

        let outcomes = await fetchAllSources(sources)

        guard session == sessionGeneration, gen == (requestGenerations[workID] ?? 0) else { return }
        if Task.isCancelled {
            cancel(workID: workID)
            return
        }

        applyInitialOutcomes(outcomes, workID: workID, vaOrder: vaOrder, excludeWorkID: excludeWorkID)
    }


    /// 替换社团当前页；保持当前筛选条件，失败时恢复原页码及作品。
    func goToCirclePage(workID: Int, circleId: Int, page: Int, excludeWorkID: Int) async {
        var st = states[workID] ?? WorkState()
        if st.state == .loading { return }
        requestGenerations[workID, default: 0] += 1
        let gen = requestGenerations[workID] ?? 0
        let previousPage = st.circle.currentPage
        let previousPageSize = st.circle.pageSize
        let previousWorks = st.circle.works
        let activeFilter = st.circle.filter
        let pageSize = st.circle.pageSize
        let target = min(max(1, page), max(1, st.circle.totalPages))
        st.state = .loading
        states[workID] = st
        let session = sessionGeneration

        let outcomes = await fetchAllSources([
            .circle(circleId: circleId, page: target, pageSize: pageSize, filter: activeFilter)
        ])

        guard session == sessionGeneration, gen == (requestGenerations[workID] ?? 0) else { return }
        if Task.isCancelled {
            cancel(workID: workID)
            return
        }

        applyCirclePageOutcomes(outcomes, workID: workID, excludeWorkID: excludeWorkID,
                                appliedFilter: activeFilter,
                                previousPage: previousPage, previousPageSize: previousPageSize,
                                previousWorks: previousWorks, previousFilter: activeFilter)
    }

    /// 以新条数重载社团第一页；保持当前筛选条件，成功前不提交新 pageSize。
    func changeCirclePageSize(workID: Int, circleId: Int, pageSize newSize: Int, excludeWorkID: Int) async {
        guard newSize > 0 else { return }
        var st = states[workID] ?? WorkState()
        if st.state == .loading { return }
        requestGenerations[workID, default: 0] += 1
        let gen = requestGenerations[workID] ?? 0
        let previousPage = st.circle.currentPage
        let previousPageSize = st.circle.pageSize
        let previousWorks = st.circle.works
        let activeFilter = st.circle.filter
        st.state = .loading
        states[workID] = st
        let session = sessionGeneration

        let outcomes = await fetchAllSources([
            .circle(circleId: circleId, page: 1, pageSize: newSize, filter: activeFilter)
        ])

        guard session == sessionGeneration, gen == (requestGenerations[workID] ?? 0) else { return }
        if Task.isCancelled {
            cancel(workID: workID)
            return
        }

        applyCirclePageOutcomes(outcomes, workID: workID, excludeWorkID: excludeWorkID,
                                appliedFilter: activeFilter,
                                previousPage: previousPage, previousPageSize: previousPageSize,
                                previousWorks: previousWorks, previousFilter: activeFilter)
    }

    /// 以新筛选条件重载社团第一页；失败时保留原有筛选与列表，非默认筛选不覆盖详情预览。
    func applyCircleFilter(workID: Int, circleId: Int, filter: Filter, excludeWorkID: Int) async {
        var st = states[workID] ?? WorkState()
        if st.state == .loading { return }
        requestGenerations[workID, default: 0] += 1
        let gen = requestGenerations[workID] ?? 0
        let previousPage = st.circle.currentPage
        let previousPageSize = st.circle.pageSize
        let previousWorks = st.circle.works
        let previousFilter = st.circle.filter
        let pageSize = st.circle.pageSize
        st.state = .loading
        states[workID] = st
        let session = sessionGeneration

        let outcomes = await fetchAllSources([
            .circle(circleId: circleId, page: 1, pageSize: pageSize, filter: filter)
        ])

        guard session == sessionGeneration, gen == (requestGenerations[workID] ?? 0) else { return }
        if Task.isCancelled {
            cancel(workID: workID)
            return
        }

        applyCirclePageOutcomes(outcomes, workID: workID, excludeWorkID: excludeWorkID,
                                appliedFilter: filter,
                                previousPage: previousPage, previousPageSize: previousPageSize,
                                previousWorks: previousWorks, previousFilter: previousFilter)
    }


    /// 按选中的声优请求真实服务端页；只保存当前页，不累积其他页面或改写详情预览。
    func goToVoiceActorPage(workID: Int, vaId: String, page: Int, excludeWorkID: Int) async {
        guard let source = states[workID]?.voiceActors[vaId] else { return }
        let target = min(max(1, page), source.totalPages)
        await loadVoiceActorPage(workID: workID, vaId: vaId, page: target,
                                 pageSize: source.pageSize, filter: source.filter,
                                 excludeWorkID: excludeWorkID)
    }

    func changeVoiceActorPageSize(workID: Int, vaId: String, pageSize: Int, excludeWorkID: Int) async {
        guard pageSize > 0, let source = states[workID]?.voiceActors[vaId] else { return }
        await loadVoiceActorPage(workID: workID, vaId: vaId, page: 1,
                                 pageSize: pageSize, filter: source.filter,
                                 excludeWorkID: excludeWorkID)
    }

    /// 以新筛选条件重载声优第一页；失败时保留原有筛选与列表，非默认筛选不覆盖详情预览。
    func applyVoiceActorFilter(workID: Int, vaId: String, filter: Filter, excludeWorkID: Int) async {
        guard let source = states[workID]?.voiceActors[vaId] else { return }
        await loadVoiceActorPage(workID: workID, vaId: vaId, page: 1,
                                 pageSize: source.pageSize, filter: filter,
                                 excludeWorkID: excludeWorkID)
    }

    private func loadVoiceActorPage(workID: Int, vaId: String, page: Int, pageSize: Int,
                                    filter: Filter, excludeWorkID: Int) async {
        guard var st = states[workID], st.state != .loading,
              st.voiceActors[vaId] != nil else { return }
        requestGenerations[workID, default: 0] += 1
        let generation = requestGenerations[workID] ?? 0
        let session = sessionGeneration
        st.state = .loading
        states[workID] = st

        let outcomes = await fetchAllSources([
            .voiceActor(vaId: vaId, page: page, pageSize: pageSize, filter: filter)
        ])
        guard session == sessionGeneration, generation == requestGenerations[workID] else { return }
        if Task.isCancelled {
            cancel(workID: workID)
            return
        }
        for outcome in outcomes {
            switch outcome {
            case .voiceActorOK(let id, _, let response):
                st.voiceActors[id] = Self.sourceState(
                    response,
                    previous: st.voiceActors[id],
                    filter: filter,
                    excludeWorkID: excludeWorkID
                )
                st.state = .loaded
                st.hasLoadedOnce = true
            case .voiceActorFailed(let id, _, let message):
                st.voiceActors[id]?.error = message
                st.state = .error(message)
            default:
                break
            }
        }
        states[workID] = st
    }


    /// 使指定作品的在途结果失效并结束加载态，保留已有作品；不取消底层网络请求。
    func cancel(workID: Int) {
        requestGenerations[workID, default: 0] += 1
        var st = states[workID] ?? WorkState()
        if st.state == .loading {
            st.state = st.hasLoadedOnce ? .loaded : .idle
            states[workID] = st
        }
    }

    /// 切换数据源或账号时清空全部社团/声优关联缓存并使在途请求失效。
    func clearAll() {
        sessionGeneration &+= 1
        states.removeAll()
        completeCircleCatalogs.removeAll()
        circleCatalogLoadsInProgress.removeAll()
        circleCatalogLoadRuns.removeAll()
        circleCatalogGenerations.removeAll()
        requestGenerations.removeAll()
    }


    // 按并发上限逐批补充请求；每个来源自行捕获错误，避免一个失败取消其余任务。
    private func fetchAllSources(_ sources: [Source]) async -> [SourceOutcome] {
        guard !sources.isEmpty else { return [] }
        var outcomes: [SourceOutcome] = []
        outcomes.reserveCapacity(sources.count)

        let fetchCircle = self.fetchCircleFiltered
        let fetchVoiceActor = self.fetchVoiceActorFiltered

        await withTaskGroup(of: SourceOutcome.self) { group in
            let primed = min(concurrencyLimit, sources.count)
            for i in 0..<primed {
                let source = sources[i]
                group.addTask {
                    await Self.fetchSource(source, fetchCircle: fetchCircle, fetchVoiceActor: fetchVoiceActor)
                }
            }
            var next = primed
            for await outcome in group {
                outcomes.append(outcome)
                if next < sources.count {
                    let source = sources[next]
                    group.addTask {
                        await Self.fetchSource(source, fetchCircle: fetchCircle, fetchVoiceActor: fetchVoiceActor)
                    }
                    next += 1
                }
            }
        }
        return outcomes
    }

    private static func fetchSource(
        _ source: Source,
        fetchCircle: @escaping @Sendable (Int, Int, Int, Filter) async throws -> WorksResponse,
        fetchVoiceActor: @escaping @Sendable (String, Int, Int, Filter) async throws -> WorksResponse
    ) async -> SourceOutcome {
        switch source {
        case .circle(let circleId, let page, let pageSize, let filter):
            do {
                let resp = try await fetchCircle(circleId, page, pageSize, filter)
                return .circleOK(page: page, resp)
            } catch {
                return .circleFailed(page: page, message: friendlyError(error))
            }
        case .voiceActor(let vaId, let page, let pageSize, let filter):
            do {
                let resp = try await fetchVoiceActor(vaId, page, pageSize, filter)
                return .voiceActorOK(vaId: vaId, page: page, resp)
            } catch {
                return .voiceActorFailed(vaId: vaId, page: page, message: friendlyError(error))
            }
        }
    }


    private func applyInitialOutcomes(_ outcomes: [SourceOutcome], workID: Int, vaOrder: [String], excludeWorkID: Int) {
        var st = states[workID] ?? WorkState()
        st.vaOrder = vaOrder
        var anySuccess = false
        for outcome in outcomes {
            switch outcome {
            case .circleOK(_, let resp):
                st.circle = Self.sourceState(
                    resp,
                    previous: st.circle,
                    filter: Filter(),
                    excludeWorkID: excludeWorkID
                )
                anySuccess = true
            case .circleFailed(_, let message):
                st.circle.error = message
            case .voiceActorOK(let vaId, _, let resp):
                st.voiceActors[vaId] = Self.sourceState(
                    resp,
                    previous: st.voiceActors[vaId],
                    filter: Filter(),
                    excludeWorkID: excludeWorkID
                )
                anySuccess = true
            case .voiceActorFailed(let vaId, _, let message):
                var vs = st.voiceActors[vaId] ?? SourceState()
                vs.error = message
                st.voiceActors[vaId] = vs
            }
        }

        if anySuccess {
            st.state = .loaded
            st.hasLoadedOnce = true
        } else {
            st.state = .error("关联作品加载失败，请稍后重试")
        }
        states[workID] = st
    }

    private func applyCirclePageOutcomes(_ outcomes: [SourceOutcome], workID: Int, excludeWorkID: Int,
                                         appliedFilter: Filter,
                                         previousPage: Int, previousPageSize: Int,
                                         previousWorks: [Work], previousFilter: Filter) {
        var st = states[workID] ?? WorkState()
        var anySuccess = false
        for outcome in outcomes {
            switch outcome {
            case .circleOK(_, let resp):
                st.circle = Self.sourceState(
                    resp,
                    previous: st.circle,
                    filter: appliedFilter,
                    excludeWorkID: excludeWorkID
                )
                anySuccess = true
            case .circleFailed(_, let message):
                st.circle.currentPage = previousPage
                st.circle.pageSize = previousPageSize
                st.circle.works = previousWorks
                st.circle.filter = previousFilter
                st.circle.error = message
            default:
                break
            }
        }
        if anySuccess {
            st.state = .loaded
            st.hasLoadedOnce = true
        } else {
            st.state = .error("社团作品加载失败，请稍后重试")
        }
        states[workID] = st
    }


    private static func sourceState(_ response: WorksResponse, previous: SourceState?,
                                    filter: Filter, excludeWorkID: Int) -> SourceState {
        let works = dedupExclude(response.works, exclude: excludeWorkID)
        let page = max(1, response.pagination.currentPage)
        let firstPageWorks = (page == 1 && filter == Filter()) ? works : (previous?.firstPageWorks ?? [])
        return SourceState(
            works: works,
            firstPageWorks: firstPageWorks,
            totalCount: response.pagination.totalCount,
            currentPage: page,
            pageSize: response.pagination.pageSize,
            filter: filter,
            hasLoadedOnce: true
        )
    }

    private static func dedupExclude(_ works: [Work], exclude: Int) -> [Work] {
        var seen = Set<Int>()
        var filtered: [Work] = []
        for w in works where w.id != exclude && !seen.contains(w.id) {
            seen.insert(w.id)
            filtered.append(w)
        }
        return filtered
    }

    // 按原声优顺序轮流取作品，避免请求完成速度影响排列；重复作品保留首次出现。
    nonisolated private static func roundRobinMerge(vaResults: [String: [Work]], vaOrder: [String]) -> [Work] {
        var merged: [Work] = []
        guard !vaOrder.isEmpty else { return merged }
        var seen = Set<Int>()
        var indices: [String: Int] = [:]
        for vaId in vaOrder { indices[vaId] = 0 }
        var progressed = true
        while progressed {
            progressed = false
            for vaId in vaOrder {
                guard let list = vaResults[vaId], let idx = indices[vaId], idx < list.count else { continue }
                indices[vaId] = idx + 1
                progressed = true
                let w = list[idx]
                if seen.contains(w.id) { continue }
                seen.insert(w.id)
                merged.append(w)
            }
        }
        return merged
    }

    private static func friendlyError(_ error: Error) -> String {
        guard let apiError = error as? AsmrAPIError else {
            return "关联作品加载失败，请稍后重试"
        }
        switch apiError {
        case .transport:
            return "网络未连接"
        default:
            return "关联作品加载失败，请稍后重试"
        }
    }
}


extension CreatorWorksService {
    private enum Source: Sendable {
        case circle(circleId: Int, page: Int, pageSize: Int, filter: Filter = Filter())
        case voiceActor(vaId: String, page: Int, pageSize: Int, filter: Filter = Filter())
    }

    /// 单个来源的成功结果或错误，避免源级失败终止整组请求。
    /// SAFETY: 响应仅包含不可变值快照，跨任务传递后在 MainActor 消费，没有共享可变引用。
    private enum SourceOutcome: Equatable, @unchecked Sendable {
        case circleOK(page: Int, WorksResponse)
        case circleFailed(page: Int, message: String)
        case voiceActorOK(vaId: String, page: Int, WorksResponse)
        case voiceActorFailed(vaId: String, page: Int, message: String)
    }
}
