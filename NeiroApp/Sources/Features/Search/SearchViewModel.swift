import Foundation
import Observation

/// 协调搜索编辑、结构化条件、分页结果与候选建议。
/// 草稿与已提交表达式分离；分页和重试沿用已提交查询，新请求使旧响应失效。
@Observable
@MainActor
final class SearchViewModel {
    var draftText: String = ""
    private(set) var tokens: [SearchToken] = []
    private(set) var activeExpression: String = ""
    private(set) var hasSubmitted: Bool = false

    var results: [Work] = []
    var isLoading: Bool = false
    var currentPage: Int = 1
    var totalCount: Int = 0
    var pageSize: Int = 20
    var error: String?

    var order: WorkOrder = .createdAt
    var sort: WorkSort = .desc
    var subtitle: Bool = false

    private(set) var coverURLs: [Int: URL] = [:]
    private(set) var coverReloadToken: Int = 0
    private var itemCoverReloadTokens: [Int: Int] = [:]

    private var requestGeneration = 0

    /// 提供当前账户的播放列表状态标识；未提供时搜索不附加状态数据。
    private var playlistStatusProvider: () -> [String] = { [] }

    let candidateIndex: SearchCandidateIndex
    var historyRevision: Int = 0

    var history: [String] {
        _ = historyRevision
        return SearchHistoryStore.shared.entries
    }

    let api: AsmrAPI
    private let defaults: UserDefaults

    init(api: AsmrAPI, defaults: UserDefaults = .standard) {
        self.api = api
        self.defaults = defaults
        self.pageSize = InteractionPreferences.defaultHomePageSize(defaults: defaults)
        self.candidateIndex = SearchCandidateIndex(api: api)
    }

    /// 配置查询时使用的播放列表状态提供器。
    func configurePlaylistStatus(_ provider: @escaping () -> [String]) {
        self.playlistStatusProvider = provider
    }

    /// 是否存在可分页或可重试的已提交查询。
    var hasActiveQuery: Bool { hasSubmitted && !activeExpression.isEmpty }

    var totalPages: Int {
        Pagination.pageCount(totalCount: totalCount, pageSize: pageSize)
    }

    // MARK: - 提交与分页

    /// 将已选条件与非空草稿组合为序列化查询表达式。
    func buildExpression() -> String {
        var ts = tokens
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            ts.append(.plainText(trimmed))
        }
        return SearchExpression.serialize(ts)
    }

    /// 提交当前查询并加载第一页；空表达式会清除搜索状态。
    /// 新查询立即清空旧结果，避免请求失败时将旧结果显示为新查询结果。
    func submit() async {
        let expr = buildExpression()
        guard !expr.isEmpty else {
            reset()
            return
        }
        activeExpression = expr
        hasSubmitted = true
        requestGeneration += 1
        let gen = requestGeneration
        isLoading = true
        error = nil
        results = []
        coverURLs = [:]
        totalCount = 0
        currentPage = 1
        SearchHistoryStore.shared.push(expr)
        historyRevision += 1
        await runSearch(page: 1, gen: gen)
        guard gen == requestGeneration else { return }
        isLoading = false
    }

    /// 记录由首页跨站 RJ 协调器接管的提交表达式与历史，同时同步解析条件胶囊并清空输入框草稿。
    func commitExternalHandledQuery(_ expr: String) {
        draftText = ""
        tokens = SearchExpression.parse(expr)
        activeExpression = expr
        hasSubmitted = true
        requestGeneration += 1
        isLoading = false
        error = nil
        results = []
        coverURLs = [:]
        totalCount = 0
        currentPage = 1
        SearchHistoryStore.shared.push(expr)
        historyRevision += 1
    }

    /// 在外源主页共享搜索时记录关键词，避免与主站带引号格式产生重复项。
    func recordSharedHistoryQuery(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        for existing in SearchHistoryStore.shared.entries where existing != trimmed {
            if SearchExpressionParser.parse(existing) == [.plainText(trimmed)] {
                SearchHistoryStore.shared.remove(existing)
            }
        }
        SearchHistoryStore.shared.push(trimmed)
        historyRevision += 1
    }

    /// 翻页确认时同步进入加载态，避免滚动回顶部先闪现旧页结果；已有请求在途或无活跃查询时返回 false。
    func beginPageTransition() -> Bool {
        guard hasActiveQuery, !isLoading else { return false }
        isLoading = true
        error = nil
        return true
    }

    /// 用最后提交的表达式替换当前结果页；加载期间拒绝重复分页，失败时恢复原页码并保留结果。
    func goToPage(_ page: Int, fromPreparedTransition: Bool = false) async {
        guard hasActiveQuery else {
            if fromPreparedTransition { isLoading = false }
            return
        }
        guard fromPreparedTransition || !isLoading else { return }
        let target = min(max(1, page), totalPages)
        let previousPage = currentPage
        requestGeneration += 1
        let gen = requestGeneration
        isLoading = true
        error = nil
        currentPage = target
        await runSearch(page: target, gen: gen)
        guard gen == requestGeneration else { return }
        isLoading = false
        if error != nil { currentPage = previousPage }
    }

    /// 更改分页大小并从第一页重新加载；加载期间拒绝重复请求，失败时恢复原分页设置并保留结果。
    func changePageSize(_ size: Int, fromPreparedTransition: Bool = false) async {
        guard hasActiveQuery, size > 0 else {
            if fromPreparedTransition { isLoading = false }
            return
        }
        guard fromPreparedTransition || !isLoading else { return }
        let previousPageSize = pageSize
        let previousPage = currentPage
        requestGeneration += 1
        let gen = requestGeneration
        pageSize = size
        isLoading = true
        error = nil
        currentPage = 1
        await runSearch(page: 1, gen: gen)
        guard gen == requestGeneration else { return }
        isLoading = false
        if error != nil {
            pageSize = previousPageSize
            currentPage = previousPage
        }
    }

    /// 重新加载最后提交查询的当前页，不读取草稿或重复写入历史；失败时保留现有结果与页码。
    func reloadActive(bypassCache: Bool = false) async {
        guard hasActiveQuery else { return }
        requestGeneration += 1
        let gen = requestGeneration
        isLoading = true
        error = nil
        if bypassCache {
            await api.invalidateWorkCoverCaches(for: results, existingCoverURLs: coverURLs)
            guard gen == requestGeneration, !Task.isCancelled else { return }
            coverReloadToken &+= 1
        }
        let page = currentPage
        await runSearch(page: page, gen: gen, ignoresLocalCache: bypassCache)
        guard gen == requestGeneration else { return }
        isLoading = false
    }

    func coverReloadToken(for work: Work) -> Int {
        coverReloadToken &+ itemCoverReloadTokens[work.id, default: 0]
    }

    func applyRefreshedWork(_ updated: Work) {
        itemCoverReloadTokens[updated.id, default: 0] &+= 1
        if let index = results.firstIndex(where: { $0.id == updated.id }) {
            results[index] = updated
            coverURLs[updated.id] = api.coverURL(workId: updated.id, type: "main")
        }
    }

    func retry() async {
        await reloadActive()
    }

    /// 切换排序字段并从第一页重新请求；随机排序再次点按会更换随机种子刷新。
    func selectOrder(_ newOrder: WorkOrder) async {
        guard order != newOrder || newOrder == .random else { return }
        if newOrder == .random {
            randomSeed = Int.random(in: 1...99_999)
        }
        await changeSort(order: newOrder, sort: newOrder.sortOnSelection(from: sort))
    }

    /// 切换升降序或换一批随机结果，回到第一页刷新搜索。
    func toggleSortDirection() async {
        if order == .random {
            randomSeed = Int.random(in: 1...99_999)
        } else if order.supportsDirection {
            sort = (sort == .desc ? .asc : .desc)
        }
        guard hasActiveQuery else { return }
        await reloadFromFirstPage()
    }

    func toggleSubtitle() async {
        subtitle.toggle()
        guard hasActiveQuery else { return }
        await reloadFromFirstPage()
    }

    func changeSort(order newOrder: WorkOrder, sort newSort: WorkSort) async {
        order = newOrder
        sort = newOrder.normalizedSort(newSort)
        guard hasActiveQuery else { return }
        await reloadFromFirstPage()
    }

    @ObservationIgnored private var randomSeed: Int = Int.random(in: 1...99_999)

    /// 账户登出或切换后，撤销需登录才可用的个人排序条件。
    func resetForAccountChange(isAuthenticated: Bool) async {
        guard order.requiresAccount, !isAuthenticated else { return }
        order = .createdAt
        sort = .desc
        guard hasActiveQuery else { return }
        await reloadFromFirstPage()
    }

    /// 切换主站与自建服务器时清空旧源标签/声优/社团候选并重置搜索结果。
    func resetForSourceChange(isAuthenticated: Bool) async {
        candidateIndex.clearCache()
        reset()
        await resetForAccountChange(isAuthenticated: isAuthenticated)
    }

    private func reloadFromFirstPage() async {
        guard hasActiveQuery else { return }
        requestGeneration += 1
        let gen = requestGeneration
        isLoading = true
        error = nil
        currentPage = 1
        await runSearch(page: 1, gen: gen)
        guard gen == requestGeneration else { return }
        isLoading = false
    }

    /// 清除当前查询和结果；推进请求版本以阻止在途响应重新写回状态，并恢复默认每页条数。
    func reset() {
        requestGeneration += 1
        isLoading = false
        draftText = ""
        tokens = []
        activeExpression = ""
        hasSubmitted = false
        results = []
        coverURLs = [:]
        itemCoverReloadTokens.removeAll()
        currentPage = 1
        totalCount = 0
        pageSize = InteractionPreferences.defaultHomePageSize(defaults: defaults)
        error = nil
        order = .createdAt
        sort = .desc
        subtitle = false
    }

    /// 使用选中的完整历史表达式重新加载第一页。
    func searchHistoryItem(_ item: String) async {
        draftText = ""
        tokens = SearchExpression.parse(item)
        activeExpression = item
        hasSubmitted = true
        requestGeneration += 1
        let gen = requestGeneration
        isLoading = true
        error = nil
        currentPage = 1
        await runSearch(page: 1, gen: gen)
        guard gen == requestGeneration else { return }
        isLoading = false
    }

    func removeHistory(_ item: String) {
        SearchHistoryStore.shared.remove(item)
        historyRevision += 1
    }

    func clearHistory() {
        SearchHistoryStore.shared.clear()
        historyRevision += 1
    }

    /// 切换账号或自建服务器后刷新历史版本号。
    func reloadHistoryFromScope() {
        historyRevision += 1
    }

    // MARK: - Chip 操作

    /// 将新条件合并到当前已提交查询并重新搜索。
    /// 从已提交表达式合并，以免丢失之前的文本与排除条件。
    func addTokensToActiveSearch(_ newTokens: [SearchToken]) async {
        var base: [SearchToken]
        if hasActiveQuery {
            base = SearchExpression.parse(activeExpression)
        } else {
            base = tokens
        }
        for t in newTokens where !base.contains(t) {
            base.append(t)
        }
        tokens = base
        draftText = ""
        await submit()
    }

    /// 使用当前编辑器确认的条件集合替换原条件并重新执行搜索。
    func replaceTokensAndSearch(_ newTokens: [SearchToken]) async {
        var deduplicated: [SearchToken] = []
        for t in newTokens where !deduplicated.contains(t) {
            deduplicated.append(t)
        }
        tokens = deduplicated
        draftText = ""
        await submit()
    }

    func addToken(_ token: SearchToken) {
        if !tokens.contains(token) {
            tokens.append(token)
        }
    }

    func removeToken(_ token: SearchToken) {
        tokens.removeAll { $0 == token }
    }

    /// 切换条件的包含与排除语义，并返回更新后的条件。
    @discardableResult
    func toggleToken(_ token: SearchToken) -> SearchToken? {
        guard let idx = tokens.firstIndex(of: token) else { return nil }
        let toggled: SearchToken
        switch token {
        case .plainText(let t):
            toggled = .excludeText(t)
        case .excludeText(let t):
            toggled = .plainText(t)
        case .structured(let ns, let v, let negated):
            toggled = .structured(namespace: ns, value: v, negated: !negated)
        }
        tokens[idx] = toggled
        return toggled
    }

    // MARK: - 候选生成

    /// 根据尚未提交的草稿生成文本、命名空间和实体候选。
    func suggestions(limit: Int = 30) -> [SearchSuggestion] {
        let raw = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return [] }

        if raw.hasPrefix("$") {
            return structuredSuggestions(raw: raw, limit: limit)
        }

        var out: [SearchSuggestion] = []
        out.append(SearchSuggestion(
            displayText: raw,
            description: "包含「\(raw)」",
            token: .plainText(raw)))
        out.append(SearchSuggestion(
            displayText: "-\(raw)",
            description: "排除「\(raw)」",
            token: .excludeText(raw)))

        for kind in SearchCandidateIndex.Kind.allCases {
            let entities = candidateIndex.filter(kind, query: raw, limit: limit)
            for e in entities {
                out.append(SearchSuggestion(
                    displayText: "\(kind.displayName)：\(e.name)",
                    description: "\(e.count) 部作品",
                    token: .structured(namespace: kind.namespace, value: e.name, negated: false),
                    entity: e))
            }
            if out.count >= limit { break }
        }
        return Array(out.prefix(limit))
    }

    private func structuredSuggestions(raw: String, limit: Int) -> [SearchSuggestion] {
        let afterDollar = String(raw.dropFirst())
        var negated = false
        var body = afterDollar
        if body.hasPrefix("-") {
            negated = true
            body = String(body.dropFirst())
        }

        if let colonIdx = body.firstIndex(of: ":") {
            let nsStr = String(body[..<colonIdx])
            let value = String(body[body.index(after: colonIdx)...])
            guard let ns = SearchNamespace(rawValue: nsStr.lowercased()) else {
                return []
            }
            return namespaceValueSuggestions(ns: ns, value: value, negated: negated, limit: limit)
        } else {
            let nsPrefix = body.lowercased()
            var out: [SearchSuggestion] = []
            for ns in SearchNamespace.allCases where ns.rawValue.hasPrefix(nsPrefix) && ns.hasSelectableValues {
                out.append(SearchSuggestion(
                    displayText: "$\(negated ? "-" : "")\(ns.rawValue):",
                    description: ns.displayName,
                    token: nil, // 选择命名空间后继续输入值，不直接添加条件
                    isNamespacePrompt: true,
                    namespace: ns,
                    namespaceNegated: negated))
                if out.count >= limit { break }
            }
            return out
        }
    }

    private func namespaceValueSuggestions(ns: SearchNamespace, value: String,
                                           negated: Bool, limit: Int) -> [SearchSuggestion] {
        var out: [SearchSuggestion] = []
        let fixed = ns.fixedCandidates.filter {
            value.isEmpty || $0.lowercased().hasPrefix(value.lowercased())
        }
        for v in fixed {
            out.append(SearchSuggestion(
                displayText: "\(v)",
                description: ns.displayName,
                token: .structured(namespace: ns, value: v, negated: negated)))
        }
        // `tagw` 使用标签索引匹配名称，但保留原命名空间语义。
        let kind: SearchCandidateIndex.Kind?
        switch ns {
        case .tag, .tagw: kind = .tag
        case .va:     kind = .va
        case .circle: kind = .circle
        default:      kind = nil
        }
        if let kind {
            let entities = candidateIndex.filter(kind, query: value, limit: limit)
            for e in entities {
                out.append(SearchSuggestion(
                    displayText: e.name,
                    description: "\(e.count) 部",
                    token: .structured(namespace: ns, value: e.name, negated: negated),
                    entity: e))
            }
        }
        return Array(out.prefix(limit))
    }

    // MARK: - 内部

    private func runSearch(page: Int, gen: Int, ignoresLocalCache: Bool = false) async {
        let expr = Self.apiQueryExpression(for: activeExpression)
        let sub = subtitle ? 1 : 0
        let playlistStatus = playlistStatusProvider()
        let seedValue: Int? = order == .random ? randomSeed : nil
        do {
            let resp: WorksResponse
            if api.client.isSelfHostedActive {
                let parsedTokens = SearchExpression.parse(expr)
                let activeServer = SelfHostedServerStore.shared.activeServer
                let supportsExtendedDSL = activeServer?.supportsExtendedSearchDSL ?? false
                let neededKinds = Set(parsedTokens.compactMap { token -> SearchCandidateIndex.Kind? in
                    guard case .structured(let ns, _, false) = token else { return nil }
                    switch ns {
                    case .tag, .tagw: return .tag
                    case .va: return .va
                    case .circle: return .circle
                    default: return nil
                    }
                })
                for kind in neededKinds {
                    await candidateIndex.ensureLoaded(kind)
                }
                guard gen == requestGeneration else { return }
                if let advanceJSON = Self.selfHostedAdvanceSearchJSON(
                    tokens: parsedTokens,
                    tags: candidateIndex.tags,
                    vas: candidateIndex.vas,
                    circles: candidateIndex.circles
                ) {
                    do {
                        resp = try await api.search(
                            expression: advanceJSON, page: page, pageSize: pageSize,
                            order: order, sort: sort,
                            subtitle: sub, withPlaylistStatus: playlistStatus,
                            seed: seedValue, isAdvance: true,
                            ignoresLocalCache: ignoresLocalCache)
                    } catch AsmrAPIError.httpStatus(let code, _) where code == 400 || code == 404 || code == 405 || code == 500 {
                        let fallbackExpr = supportsExtendedDSL ? expr : Self.standardKikoeruFallbackQuery(tokens: parsedTokens, rawExpression: expr)
                        resp = try await api.search(
                            expression: fallbackExpr, page: page, pageSize: pageSize,
                            order: order, sort: sort,
                            subtitle: sub, withPlaylistStatus: playlistStatus,
                            seed: seedValue,
                            ignoresLocalCache: ignoresLocalCache)
                    }
                } else {
                    let queryExpr = supportsExtendedDSL ? expr : Self.standardKikoeruFallbackQuery(tokens: parsedTokens, rawExpression: expr)
                    resp = try await api.search(
                        expression: queryExpr, page: page, pageSize: pageSize,
                        order: order, sort: sort,
                        subtitle: sub, withPlaylistStatus: playlistStatus,
                        seed: seedValue,
                        ignoresLocalCache: ignoresLocalCache)
                }
            } else if SearchExpression.needsPost(expression: expr) {
                resp = try await api.searchPost(
                    expression: expr, page: page, pageSize: pageSize,
                    order: order, sort: sort,
                    subtitle: sub, withPlaylistStatus: playlistStatus,
                    seed: seedValue)
            } else {
                resp = try await api.search(
                    expression: expr, page: page, pageSize: pageSize,
                    order: order, sort: sort,
                    subtitle: sub, withPlaylistStatus: playlistStatus,
                    seed: seedValue,
                    ignoresLocalCache: ignoresLocalCache)
            }
            guard gen == requestGeneration else { return }
            var nextResults = resp.works
            if ignoresLocalCache && api.client.isSelfHostedActive && !nextResults.isEmpty {
                nextResults = await api.refreshSelfHostedWorkDetails(in: nextResults)
                guard gen == requestGeneration, !Task.isCancelled else { return }
            }
            if ignoresLocalCache && !nextResults.isEmpty {
                await api.invalidateWorkCoverCaches(for: nextResults, existingCoverURLs: coverURLs)
                guard gen == requestGeneration, !Task.isCancelled else { return }
            }
            results = nextResults
            totalCount = resp.pagination.totalCount
            currentPage = resp.pagination.currentPage
            if api.client.isSelfHostedActive, resp.pagination.pageSize > 0 {
                pageSize = resp.pagination.pageSize
            }
            coverURLs = [:]
            cacheCovers(for: resp.works)
            error = nil
        } catch {
            guard gen == requestGeneration else { return }
            self.error = NetworkErrorText.message(for: error)
        }
    }

    nonisolated private static let paddedRJQueryRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"(?i)(?<![0-9a-zA-Z])RJ00(\d{6})(?![0-9a-zA-Z])"#)
    }()

    /// 将目录只按 6 位检索的 8 位补零旧番号（如 `RJ00123456` → `RJ123456`）规整为目录可搜形式，
    /// 保留用户草稿与搜索历史原样不变。
    nonisolated static func apiQueryExpression(for expression: String) -> String {
        let tokens = SearchExpression.parse(expression)
        guard !tokens.isEmpty else { return expression }
        let normalizedTokens = tokens.map { token -> SearchToken in
            switch token {
            case .plainText(let text):
                return .plainText(normalizePaddedRJTerms(in: text))
            case .excludeText(let text):
                return .excludeText(normalizePaddedRJTerms(in: text))
            case .structured:
                return token
            }
        }
        return SearchExpression.serialize(normalizedTokens)
    }

    nonisolated private static func normalizePaddedRJTerms(in text: String) -> String {
        guard let regex = paddedRJQueryRegex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "RJ$1")
    }

    /// 标准 Kikoeru 不支持完整高级 DSL 语法时提取安全关键词，避免将 `$ns:...$` 当作字面标题匹配。
    nonisolated static func standardKikoeruFallbackQuery(tokens: [SearchToken], rawExpression: String) -> String {
        let terms: [String] = tokens.compactMap { token in
            switch token {
            case .plainText(let text):
                return normalizePaddedRJTerms(in: text).trimmingCharacters(in: .whitespacesAndNewlines)
            case .excludeText:
                return nil
            case .structured(let ns, let value, let negated):
                guard !negated, ns == .tag || ns == .tagw || ns == .va || ns == .circle else {
                    return nil
                }
                return value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }.filter { !$0.isEmpty }
        if !terms.isEmpty {
            return terms.joined(separator: " ")
        }
        return rawExpression
    }

    private struct KikoeruAdvanceCondition: Encodable {
        enum DataValue: Encodable {
            case int(Int)
            case string(String)

            func encode(to encoder: Encoder) throws {
                var c = encoder.singleValueContainer()
                switch self {
                case .int(let value): try c.encode(value)
                case .string(let text): try c.encode(text)
                }
            }
        }

        let t: Int
        let d: DataValue
    }

    /// 将标签/声优/社团表达式映射为自建 Kikoeru 支持的 `isAdvance=1` 条件 JSON。
    nonisolated static func selfHostedAdvanceSearchJSON(
        tokens: [SearchToken],
        tags: [SearchEntity],
        vas: [SearchEntity],
        circles: [SearchEntity]
    ) -> String? {
        var hasStructured = false
        var conditions: [KikoeruAdvanceCondition] = []
        func matchedID(in entities: [SearchEntity], rawValue: String) -> String? {
            let needle = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !needle.isEmpty else { return nil }
            return entities.first { entity in
                entity.allNames.contains { $0.lowercased() == needle }
            }?.id
        }

        for token in tokens {
            switch token {
            case .plainText(let text):
                let trimmed = normalizePaddedRJTerms(in: text).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                conditions.append(KikoeruAdvanceCondition(t: 1, d: .string(trimmed)))
            case .excludeText:
                return nil
            case .structured(let ns, let value, let negated):
                guard !negated else { return nil }
                switch ns {
                case .tag, .tagw:
                    guard let idStr = matchedID(in: tags, rawValue: value), let intID = Int(idStr) else { return nil }
                    hasStructured = true
                    conditions.append(KikoeruAdvanceCondition(t: 3, d: .int(intID)))
                case .va:
                    guard let idStr = matchedID(in: vas, rawValue: value), !idStr.isEmpty else { return nil }
                    hasStructured = true
                    conditions.append(KikoeruAdvanceCondition(t: 2, d: .string(idStr)))
                case .circle:
                    guard let idStr = matchedID(in: circles, rawValue: value), let intID = Int(idStr) else { return nil }
                    hasStructured = true
                    conditions.append(KikoeruAdvanceCondition(t: 4, d: .int(intID)))
                default:
                    return nil
                }
            }
        }
        guard hasStructured, !conditions.isEmpty,
              let data = try? JSONEncoder().encode(conditions),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return json
    }

    private func cacheCovers(for works: [Work]) {
        for work in works {
            if coverURLs[work.id] == nil {
                coverURLs[work.id] = api.coverURL(workId: work.id, type: "main")
            }
        }
    }
}

// MARK: - 候选建议模型

/// 描述可选搜索条件及其命名空间输入行为。
struct SearchSuggestion: Identifiable, Equatable {
    let id = UUID()
    let displayText: String
    let description: String
    /// 点击后加入的搜索条件；为 nil 时仅更新草稿输入。
    let token: SearchToken?
    /// 是否只用于填入命名空间前缀，后续仍需输入条件值。
    var isNamespacePrompt: Bool = false
    var namespace: SearchNamespace? = nil
    /// 命名空间提示是否表示排除条件；选中后草稿保留负号。
    var namespaceNegated: Bool = false
    var entity: SearchEntity? = nil

    static func == (lhs: SearchSuggestion, rhs: SearchSuggestion) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - 搜索历史持久化

/// 持久化有容量上限的搜索历史（主站共享通用历史，自建服务器按 server scope 隔离）。
final class SearchHistoryStore {
    static let shared = SearchHistoryStore()
    static let capacity = 20
    private static let key = "neiro.search.history.v1"

    private(set) var entries: [String]
    private(set) var currentScopeKey: String?

    private init() {
        self.currentScopeKey = nil
        self.entries = Self.load(forKey: Self.key, defaults: .standard)
    }

    static func storageKey(forScope scopeKey: String?) -> String {
        let trimmed = scopeKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.hasPrefix("selfhosted_") {
            return "\(key).\(trimmed)"
        }
        return key
    }

    private var activeStorageKey: String {
        Self.storageKey(forScope: currentScopeKey)
    }

    /// 切换当前账户/服务器作用域，并从对应存储键重新载入搜索历史。
    func switchScope(_ scopeKey: String?, defaults: UserDefaults = .standard) {
        let trimmed = scopeKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        currentScopeKey = (trimmed?.isEmpty == false) ? trimmed : nil
        entries = Self.load(forKey: activeStorageKey, defaults: defaults)
    }

    /// 读取指定作用域的搜索历史快照（供数据备份导出）。
    func entries(forScope scopeKey: String?, defaults: UserDefaults = .standard) -> [String] {
        Self.load(forKey: Self.storageKey(forScope: scopeKey), defaults: defaults)
    }

    /// 替换指定作用域的搜索历史并落盘（供数据备份恢复）。
    func replaceEntries(_ list: [String], forScope scopeKey: String?, defaults: UserDefaults = .standard) {
        var normalized: [String] = []
        var seen = Set<String>()
        for raw in list {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !seen.contains(trimmed) else { continue }
            seen.insert(trimmed)
            normalized.append(trimmed)
            if normalized.count >= Self.capacity { break }
        }
        let targetKey = Self.storageKey(forScope: scopeKey)
        Self.write(normalized, forKey: targetKey, defaults: defaults)
        if targetKey == activeStorageKey {
            entries = normalized
        }
    }

    /// 将非空查询置顶，并删除重复项，保持历史记录不超过容量上限。
    func push(_ query: String, defaults: UserDefaults = .standard) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              InteractionPreferences.recordsSearchHistory(defaults: defaults) else { return }
        var next = entries.filter { $0 != trimmed }
        next.insert(trimmed, at: 0)
        if next.count > Self.capacity { next = Array(next.prefix(Self.capacity)) }
        entries = next
        save(defaults: .standard)
    }

    func remove(_ query: String, defaults: UserDefaults = .standard) {
        let next = entries.filter { $0 != query }
        guard next.count != entries.count else { return }
        entries = next
        save(defaults: defaults)
    }

    func clear(defaults: UserDefaults = .standard) {
        guard !entries.isEmpty else { return }
        entries = []
        save(defaults: defaults)
    }

    private static func load(forKey storageKey: String, defaults: UserDefaults) -> [String] {
        guard let raw = defaults.string(forKey: storageKey),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return Array(decoded.prefix(capacity))
    }

    private func save(defaults: UserDefaults) {
        Self.write(entries, forKey: activeStorageKey, defaults: defaults)
    }

    private static func write(_ list: [String], forKey storageKey: String, defaults: UserDefaults) {
        let data = (try? JSONEncoder().encode(list)) ?? Data()
        defaults.set(String(data: data, encoding: .utf8) ?? "[]", forKey: storageKey)
    }
}

// MARK: - Tag/Va/Circle 加入搜索通知

extension Notification.Name {
    /// 分类页面选择“加入搜索”时发送，携带 `[SearchToken]` 条件。
    static let searchAddTokens = Notification.Name("neiro.search.addTokens")
    /// 从详情页等入口发起指定 RJ 番号检索时发送，携带规范化 RJ 字符串。
    static let searchRJCode = Notification.Name("neiro.search.rjCode")
    /// 详情页显式刷新成功后通知外层列表同步最新作品元数据，携带 `Work`。
    static let workDetailRefreshed = Notification.Name("neiro.work.detailRefreshed")
    /// 外源处于「主页显示」时，从个人库或播放器点击「查看作品目录」通知主页切换来源并展开目标目录。
    static let jumpToHomeExternalDirectory = Notification.Name("neiro.home.jumpToExternalDirectory")
    /// 外源处于「设置显示」时，从播放器点击「查看作品目录」通知设置栈打开目标目录。
    static let jumpToSettingsExternalDirectory = Notification.Name("neiro.settings.jumpToExternalDirectory")
    /// 自建服务器从个人库或播放器点击「查看作品目录」通知主页切到目录页签并展开目标目录。
    static let jumpToHomeSelfHostedDirectory = Notification.Name("neiro.home.jumpToSelfHostedDirectory")
}
