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

    var subtitle: Bool = false

    private(set) var coverURLs: [Int: URL] = [:]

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

    init(api: AsmrAPI) {
        self.api = api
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

    /// 用最后提交的表达式替换当前结果页；加载期间拒绝重复分页，失败时恢复原页码并保留结果。
    func goToPage(_ page: Int) async {
        guard hasActiveQuery else { return }
        guard !isLoading else { return }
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
    func changePageSize(_ size: Int) async {
        guard hasActiveQuery else { return }
        guard !isLoading else { return }
        guard size > 0 else { return }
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
    func reloadActive() async {
        guard hasActiveQuery else { return }
        requestGeneration += 1
        let gen = requestGeneration
        isLoading = true
        error = nil
        let page = currentPage
        await runSearch(page: page, gen: gen)
        guard gen == requestGeneration else { return }
        isLoading = false
    }

    func retry() async {
        await reloadActive()
    }

    /// 清除当前查询和结果；推进请求版本以阻止在途响应重新写回状态。
    func reset() {
        requestGeneration += 1
        isLoading = false
        draftText = ""
        tokens = []
        activeExpression = ""
        hasSubmitted = false
        results = []
        coverURLs = [:]
        currentPage = 1
        totalCount = 0
        error = nil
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

    private func runSearch(page: Int, gen: Int) async {
        let expr = Self.apiQueryExpression(for: activeExpression)
        let sub = subtitle ? 1 : 0
        let playlistStatus = playlistStatusProvider()
        do {
            let resp: WorksResponse
            if SearchExpression.needsPost(expression: expr) {
                // 较长表达式通过 POST 发送，避免超出 GET URL 的长度限制。
                resp = try await api.searchPost(
                    expression: expr, page: page, pageSize: pageSize,
                    subtitle: sub, withPlaylistStatus: playlistStatus)
            } else {
                resp = try await api.search(
                    expression: expr, page: page, pageSize: pageSize,
                    subtitle: sub, withPlaylistStatus: playlistStatus)
            }
            guard gen == requestGeneration else { return }
            results = resp.works
            totalCount = resp.pagination.totalCount
            currentPage = resp.pagination.currentPage
            pageSize = resp.pagination.pageSize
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

/// 持久化有容量上限的搜索历史。
final class SearchHistoryStore {
    static let shared = SearchHistoryStore()
    static let capacity = 20
    private static let key = "neiro.search.history.v1"

    private(set) var entries: [String]

    private init() {
        self.entries = Self.load()
    }

    /// 将非空查询置顶，并删除重复项，保持历史记录不超过容量上限。
    func push(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var next = entries.filter { $0 != trimmed }
        next.insert(trimmed, at: 0)
        if next.count > Self.capacity { next = Array(next.prefix(Self.capacity)) }
        entries = next
        save()
    }

    func remove(_ query: String) {
        let next = entries.filter { $0 != query }
        guard next.count != entries.count else { return }
        entries = next
        save()
    }

    func clear() {
        guard !entries.isEmpty else { return }
        entries = []
        save()
    }

    private static func load() -> [String] {
        guard let raw = UserDefaults.standard.string(forKey: key),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return decoded
    }

    private func save() {
        let data = (try? JSONEncoder().encode(entries)) ?? Data()
        UserDefaults.standard.set(String(data: data, encoding: .utf8) ?? "[]", forKey: Self.key)
    }
}

// MARK: - Tag/Va/Circle 加入搜索通知

extension Notification.Name {
    /// 分类页面选择“加入搜索”时发送，携带 `[SearchToken]` 条件。
    static let searchAddTokens = Notification.Name("neiro.search.addTokens")
}
