import Foundation
import Observation

// MARK: - 搜索实体索引模型

/// 搜索实体候选，携带作品数量与本地化名称，支持匹配和排序。
/// 与作品详情模型分离，避免索引专用字段扩散到展示模型。
struct SearchEntity: Decodable, Identifiable, Equatable, Hashable {
    /// 统一用 String（tag/circle 的 Int 也转 String，便于跨类型统一缓存）。
    let id: String
    let name: String
    let count: Int
    /// 本地化名称，键为语言代码（如 "zh-cn"、"en-us"、"ja-jp"）。
    let i18n: [String: String]?
    /// 服务端 `i18n.<lang>.history` 记录的曾用名，供多语言反查与搜索补全使用。
    let historicalNames: [String]

    enum CodingKeys: String, CodingKey {
        case id, name, count, i18n
    }

    private struct LocalizedI18nEntry: Decodable {
        struct HistoryItem: Decodable {
            let name: String?
        }
        let name: String?
        let history: [HistoryItem]?
    }

    init(id: String, name: String, count: Int = 0, i18n: [String: String]? = nil, historicalNames: [String] = []) {
        self.id = id
        self.name = name
        self.count = count
        self.i18n = i18n
        self.historicalNames = historicalNames
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let intId = try? c.decode(Int.self, forKey: .id) {
            id = "\(intId)"
        } else if let strId = try? c.decode(String.self, forKey: .id) {
            id = strId
        } else {
            id = ""
        }
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        count = (try? c.decode(Int.self, forKey: .count)) ?? 0
        if let flat = try? c.decode([String: String].self, forKey: .i18n) {
            i18n = flat
            historicalNames = []
        } else if let nested = try? c.decode([String: LocalizedI18nEntry].self, forKey: .i18n) {
            var map: [String: String] = [:]
            var historySet = Set<String>()
            var historyList: [String] = []
            for (lang, entry) in nested {
                if let localized = entry.name?.trimmingCharacters(in: .whitespacesAndNewlines), !localized.isEmpty {
                    map[lang] = localized
                }
                for item in entry.history ?? [] {
                    if let oldName = item.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !oldName.isEmpty,
                       historySet.insert(oldName).inserted {
                        historyList.append(oldName)
                    }
                }
            }
            i18n = map.isEmpty ? nil : map
            historicalNames = historyList
        } else {
            i18n = nil
            historicalNames = []
        }
    }

    var expressionValue: String { name }

    /// 合并主名、全部本地化译名与历史别名（保留顺序去重）。
    var allNames: [String] {
        var seen = Set<String>()
        var result: [String] = []
        func appendIfNew(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
            result.append(trimmed)
        }
        appendIfNew(name)
        if let i18n {
            for lang in i18n.keys.sorted() {
                if let value = i18n[lang] { appendIfNew(value) }
            }
        }
        for old in historicalNames {
            appendIfNew(old)
        }
        return result
    }

    func matchesNormalized(_ query: String) -> Bool {
        let q = query.lowercased()
        return allNames.contains { $0.lowercased().contains(q) }
    }

    func hasPrefix(_ query: String) -> Bool {
        let q = query.lowercased()
        return allNames.contains { $0.lowercased().hasPrefix(q) }
    }
}

// MARK: - 候选索引服务

/// 按需加载并缓存标签、声优与社团候选索引。
@Observable
@MainActor
final class SearchCandidateIndex {
    enum Kind: String, CaseIterable {
        case tag, va, circle

        var displayName: String {
            switch self {
            case .tag:    return "标签"
            case .va:     return "声优"
            case .circle: return "社团"
            }
        }

        var namespace: SearchNamespace {
            switch self {
            case .tag:    return .tag
            case .va:     return .va
            case .circle: return .circle
            }
        }
    }

    enum LoadState: Equatable {
        case idle
        case loading
        case loaded
        case error(String)
    }

    private(set) var tags: [SearchEntity] = []
    private(set) var vas: [SearchEntity] = []
    private(set) var circles: [SearchEntity] = []
    /// 记录当前已加载标签索引所属的数据源作用域，避免切服后误将旧标签注册进新服别名表。
    private(set) var tagsScope: BlockRuleScope = .official

    private(set) var tagsState: LoadState = .idle
    private(set) var vasState: LoadState = .idle
    private(set) var circlesState: LoadState = .idle

    private var loadedKinds: Set<Kind> = []
    private var generations: [Kind: Int] = [:]

    let api: AsmrAPI

    init(api: AsmrAPI) {
        self.api = api
        self.tagsScope = api.client.activeBlockRuleScope
    }

    // MARK: - 加载

    /// 已完成或正在加载的索引不重复请求；重新加载后拒绝旧请求写回。
    func ensureLoaded(_ kind: Kind) async {
        guard !loadedKinds.contains(kind) else { return }
        guard stateFor(kind) != .loading else { return }
        setState(.loading, for: kind)
        generations[kind, default: 0] += 1
        let gen = generations[kind, default: 0]
        let fetchScope = api.client.activeBlockRuleScope
        do {
            let entities = try await fetchEntities(kind)
            guard generations[kind, default: 0] == gen,
                  fetchScope == api.client.activeBlockRuleScope else { return }
            applyEntities(entities, for: kind, scope: fetchScope)
            setState(.loaded, for: kind)
            loadedKinds.insert(kind)
        } catch {
            guard generations[kind, default: 0] == gen else { return }
            setState(.error(NetworkErrorText.message(for: error)), for: kind)
        }
    }

    /// 重试失败的加载。
    func retry(_ kind: Kind) async {
        guard !loadedKinds.contains(kind) else { return }
        await ensureLoaded(kind)
    }

    /// 清空所有缓存（账户切换/退出时调用）。
    /// 递增所有 generation 使进行中的迟到响应丢弃。
    func clearCache() {
        tags = []; vas = []; circles = []
        tagsScope = api.client.activeBlockRuleScope
        tagsState = .idle; vasState = .idle; circlesState = .idle
        loadedKinds.removeAll()
        for kind in Kind.allCases { generations[kind, default: 0] += 1 }
    }

    // MARK: - 过滤

    /// 名称和本地化别名均参与匹配，前缀优先，同组按作品数排序。
    /// 空查询直接取热门项，非空查询按名称去重；调用方须传入正数 limit。
    func filter(_ kind: Kind, query: String, limit: Int = 30) -> [SearchEntity] {
        let pool: [SearchEntity]
        switch kind {
        case .tag:    pool = tags
        case .va:     pool = vas
        case .circle: pool = circles
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return pool.sorted { $0.count > $1.count }.prefix(limit).map { $0 }
        }
        let prefixed = pool.filter { $0.hasPrefix(trimmed) }.sorted { $0.count > $1.count }
        let contained = pool.filter {
            $0.matchesNormalized(trimmed) && !$0.hasPrefix(trimmed)
        }.sorted { $0.count > $1.count }
        let combined = prefixed + contained
        var seen: Set<String> = []
        var result: [SearchEntity] = []
        for e in combined where seen.insert(e.name.lowercased()).inserted {
            result.append(e)
            if result.count >= limit { break }
        }
        return result
    }

    // MARK: - 内部

    private func fetchEntities(_ kind: Kind) async throws -> [SearchEntity] {
        switch kind {
        case .tag:    return try await api.getTagEntities()
        case .va:     return try await api.getVaEntities()
        case .circle: return try await api.getCircleEntities()
        }
    }

    private func applyEntities(_ entities: [SearchEntity], for kind: Kind, scope: BlockRuleScope) {
        let sorted = entities.sorted { $0.count > $1.count }
        switch kind {
        case .tag:
            tagsScope = scope
            tags = sorted
        case .va:     vas = sorted
        case .circle: circles = sorted
        }
    }

    private func setState(_ state: LoadState, for kind: Kind) {
        switch kind {
        case .tag:    tagsState = state
        case .va:     vasState = state
        case .circle: circlesState = state
        }
    }

    private func stateFor(_ kind: Kind) -> LoadState {
        switch kind {
        case .tag:    return tagsState
        case .va:     return vasState
        case .circle: return circlesState
        }
    }

    func state(for kind: Kind) -> LoadState { stateFor(kind) }

    /// 按表达式原值精确匹配已缓存实体，供重开高级搜索时恢复真实计数与身份。
    func findEntity(_ kind: Kind, matchingExpressionValue value: String) -> SearchEntity? {
        let pool: [SearchEntity]
        switch kind {
        case .tag:    pool = tags
        case .va:     pool = vas
        case .circle: pool = circles
        }
        return pool.first { $0.expressionValue.caseInsensitiveCompare(value) == .orderedSame }
    }
}
