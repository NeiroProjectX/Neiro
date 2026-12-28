import Foundation
import Observation

/// 单一规则真相源；不保存作品响应，也不随账户退出或播放历史清理而重置。
@Observable
@MainActor
final class BlocklistStore {
    static let shared = BlocklistStore()
    static let defaultKey = "neiro.blocklist.v1"
    static let maximumRules = 500
    static let maximumInputLength = 200
    static let maximumAliasIdentities = 5_000
    static let maximumAliasAssociations = 10_000
    private static let maximumStorageBytes = 1_048_576

    private(set) var rules: [BlockRule] = []
    private(set) var diagnostic: String?
    /// 会话级「临时显示屏蔽作品」开关：不写入本地存储，翻页/跨页自动同步，重启恢复隐藏。
    var temporarilyRevealsBlocked: Bool = false

    private let defaults: UserDefaults
    private let key: String
    @ObservationIgnored private let activeScopeProvider: @MainActor () -> BlockRuleScope
    private var tagAliases: [Int: Set<String>] = [:]
    private var scopedTagAliases: [String: [Int: Set<String>]] = [:]

    private struct Envelope: Codable {
        let version: Int
        let rules: [BlockRule]
        /// 仅保存主站手输标签规则实际用到的名称，不复制整个搜索索引。
        let tagAliases: [Int: Set<String>]?
        /// 非主站（自建等）按来源作用域隔离的标签别名映射，无数据时省略以保持存储精简。
        let scopedTagAliases: [String: [Int: Set<String>]]?
    }

    init(
        defaults: UserDefaults = .standard,
        key: String = "neiro.blocklist.v1",
        activeScopeProvider: (@MainActor () -> BlockRuleScope)? = nil
    ) {
        self.defaults = defaults
        self.key = key
        self.activeScopeProvider = activeScopeProvider ?? {
            SelfHostedServerStore.shared.activeServer.map { .selfHosted(serverID: $0.id) } ?? .official
        }
        reloadFromDefaults()
    }

    /// 从存储中重新加载屏蔽规则与别名（供数据恢复或设置重置时热更新）。
    func reloadFromDefaults() {
        do {
            guard let raw = defaults.object(forKey: key) else {
                rules = []
                tagAliases = [:]
                scopedTagAliases = [:]
                return
            }
            guard let data = raw as? Data, data.count <= Self.maximumStorageBytes else {
                throw BlocklistError.invalidInput("存储格式或大小无效。")
            }
            let envelope = try JSONDecoder().decode(Envelope.self, from: data)
            guard envelope.version == 1 else {
                throw BlocklistError.unsupportedVersion(envelope.version)
            }
            try Self.validate(envelope.rules)
            try Self.validateAliases(envelope.tagAliases ?? [:], rules: envelope.rules)
            try Self.validateScopedAliases(envelope.scopedTagAliases ?? [:], rules: envelope.rules)
            rules = envelope.rules
            tagAliases = envelope.tagAliases ?? [:]
            scopedTagAliases = envelope.scopedTagAliases ?? [:]
            diagnostic = nil
        } catch {
            diagnostic = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
        }
    }

    var currentScope: BlockRuleScope { activeScopeProvider() }

    func targetScope(for work: Work) -> BlockRuleScope {
        if let mount = work.sourceMount {
            return .external(providerID: mount.providerID)
        }
        if work.isLocalImported {
            return .local
        }
        return activeScopeProvider()
    }

    func blockWork(_ work: Work) throws {
        let scope = targetScope(for: work)
        // 外源的整型 work.id 为会话内临时分配值，不能作为持久规则 ID；有 RJ 号按 RJ 屏蔽，否则按规范化标题兜底。
        let entityID = (work.sourceMount == nil && work.id > 0) ? String(work.id) : nil
        let sourceID = BlockRule.normalizedCatalogCode(work.sourceId ?? work.sourceMount?.catalogRJ)
        let titleName: String? = (entityID == nil && sourceID == nil)
            ? BlockRule.normalizedName(work.title)
            : nil
        let validName = titleName.flatMap { $0.isEmpty ? nil : $0 }
        guard entityID != nil || sourceID != nil || validName != nil else {
            throw BlocklistError.invalidInput("作品没有可用于屏蔽的 ID 或真实 RJ 番号。")
        }
        let ruleScopeKey: String? = (entityID != nil || validName != nil) ? scope.rawKey : nil
        try insert(makeRule(kind: .work, entityID: entityID, sourceID: sourceID,
                            name: validName, displayName: work.title, scopeKey: ruleScopeKey))
    }

    func blockTag(_ tag: Tag, scope: BlockRuleScope? = nil) throws {
        try blockEntity(kind: .tag, entityID: Self.positiveID(tag.id), name: tag.name, scope: scope)
    }

    func blockTag(_ entity: SearchEntity, scope: BlockRuleScope? = nil) throws {
        try blockEntity(kind: .tag, entityID: Self.positiveID(entity.id), name: entity.name, scope: scope)
    }

    func blockCircle(id: Int?, name: String, scope: BlockRuleScope? = nil) throws {
        try blockEntity(kind: .circle, entityID: id.flatMap(Self.positiveID), name: name, scope: scope)
    }

    func blockVoiceActor(id: String?, name: String, scope: BlockRuleScope? = nil) throws {
        let entityID = id?.trimmingCharacters(in: .whitespacesAndNewlines)
        try blockEntity(kind: .voiceActor,
                        entityID: entityID.flatMap { $0.isEmpty ? nil : $0 }, name: name, scope: scope)
    }

    /// 手输实体名称按规范化精确文本跨源匹配；手输纯数字作品 ID 仅绑定当前来源作用域，真实 RJ 全源生效。
    func addManual(kind: BlockKind, text: String) throws {
        let text = try Self.validatedInput(text)
        if kind == .work {
            if let sourceID = BlockRule.normalizedCatalogCode(text) {
                try insert(makeRule(kind: .work, sourceID: sourceID, displayName: text))
            } else if let entityID = Self.positiveID(text) {
                try insert(makeRule(kind: .work, entityID: entityID, displayName: "作品 ID \(entityID)",
                                    scopeKey: activeScopeProvider().rawKey))
            } else {
                throw BlocklistError.invalidInput("请输入正整数作品 ID，或 RJ 后接 6 位或 8 位数字的番号。")
            }
            return
        }
        try insert(makeRule(kind: kind, name: BlockRule.normalizedName(text), displayName: text))
    }

    func remove(_ ruleID: UUID) throws {
        try ensureWritable()
        guard rules.contains(where: { $0.id == ruleID }) else { return }
        try save(rules.filter { $0.id != ruleID })
    }

    func clear(_ kind: BlockKind) throws {
        try ensureWritable()
        guard rules.contains(where: { $0.kind == kind }) else { return }
        try save(rules.filter { $0.kind != kind })
    }

    /// 按来源作用域关联标签本地化名称，不同站点的同名或同 ID 标签互不覆盖。
    func registerTagAliases(_ entities: [SearchEntity], scope: BlockRuleScope? = nil) {
        guard diagnostic == nil, !entities.isEmpty else { return }
        let targetScope = scope ?? activeScopeProvider()
        var aliases: [Int: Set<String>] = [:]
        for entity in entities {
            guard let id = Int(entity.id), id > 0 else { continue }
            let names = entity.allNames
            let validNames = names.map(BlockRule.normalizedName).filter {
                !$0.isEmpty && $0.count <= Self.maximumInputLength
                    && $0.rangeOfCharacter(from: .controlCharacters) == nil
            }
            if !validNames.isEmpty { aliases[id, default: []].formUnion(validNames) }
        }
        guard !aliases.isEmpty else { return }
        if targetScope == .official {
            let previous = tagAliases
            tagAliases = aliases
            guard Self.relevantAliases(previous, for: targetScope.rawKey, rules: rules)
                    != Self.relevantAliases(aliases, for: targetScope.rawKey, rules: rules) else { return }
            do {
                try save(rules)
            } catch {
                tagAliases = previous
                diagnostic = "标签名称关联无法保存，原数据已保留：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))"
            }
        } else {
            let scopeKey = targetScope.rawKey
            let previous = scopedTagAliases[scopeKey] ?? [:]
            scopedTagAliases[scopeKey] = aliases
            guard Self.relevantAliases(previous, for: scopeKey, rules: rules)
                    != Self.relevantAliases(aliases, for: scopeKey, rules: rules) else { return }
            do {
                try save(rules)
            } catch {
                if previous.isEmpty {
                    scopedTagAliases.removeValue(forKey: scopeKey)
                } else {
                    scopedTagAliases[scopeKey] = previous
                }
                diagnostic = "标签名称关联无法保存，原数据已保留：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))"
            }
        }
    }

    func isBlocked(_ work: Work) -> Bool {
        let targetScope = targetScope(for: work)
        return rules.contains { matches($0, work: work, targetScope: targetScope) }
    }

    /// 仅凭本地播放快照判定是否命中屏蔽规则（离线或完整作品尚未加载时使用）。
    func isBlocked(workID: Int, sourceID: String?, circleName: String? = nil, scope: BlockRuleScope? = nil) -> Bool {
        let resolvedScope = scope ?? activeScopeProvider()
        let normalizedSource = BlockRule.normalizedCatalogCode(sourceID)
        let normalizedCircle = circleName.map(BlockRule.normalizedName)
        return rules.contains { rule in
            let sameIDScope = Self.effectiveIDScope(for: rule) == resolvedScope
            switch rule.kind {
            case .work:
                if sameIDScope, workID > 0, let id = rule.entityID, id == String(workID) { return true }
                if let ruleSource = rule.sourceID, let normalizedSource, ruleSource == normalizedSource { return true }
                return false
            case .circle:
                guard let normalizedCircle, !normalizedCircle.isEmpty else { return false }
                if rule.entityID != nil && sameIDScope { return false }
                guard let targetName = Self.crossScopeName(for: rule) else { return false }
                return targetName == normalizedCircle
            case .tag, .voiceActor:
                return false
            }
        }
    }

    func filter(_ works: [Work]) -> [Work] {
        works.filter { !isBlocked($0) }
    }

    func visibleWorks(in works: [Work]) -> [Work] {
        temporarilyRevealsBlocked ? works : filter(works)
    }

    private func aliases(for scope: BlockRuleScope) -> [Int: Set<String>] {
        scope == .official ? tagAliases : (scopedTagAliases[scope.rawKey] ?? [:])
    }

    private static func effectiveIDScope(for rule: BlockRule) -> BlockRuleScope {
        rule.scopeKey.flatMap(BlockRuleScope.init(rawKey:)) ?? .official
    }

    private static func crossScopeName(for rule: BlockRule) -> String? {
        if let name = rule.name {
            return name.isEmpty ? nil : name
        }
        // 缺少名称仅以 ID 占位生成的 displayName 不得在跨源时当作文字名称匹配。
        if let entityID = rule.entityID, rule.displayName == entityID {
            return nil
        }
        let normalized = BlockRule.normalizedName(rule.displayName)
        return normalized.isEmpty ? nil : normalized
    }

    private func matches(_ rule: BlockRule, work: Work, targetScope: BlockRuleScope) -> Bool {
        let sameIDScope = Self.effectiveIDScope(for: rule) == targetScope
        let scopeAliases = aliases(for: targetScope)
        switch rule.kind {
        case .work:
            if work.sourceMount == nil, sameIDScope, let id = rule.entityID, id == String(work.id) { return true }
            if let sourceID = rule.sourceID,
               sourceID == BlockRule.normalizedCatalogCode(work.sourceId ?? work.sourceMount?.catalogRJ) { return true }
            // 未分配 RJ 号的外源旧规则或本地作品按同源规范化标题匹配，避免新规则跨站点串匹配。
            if (work.sourceMount != nil || work.isLocalImported),
               (sameIDScope || (work.sourceMount != nil && rule.scopeKey == nil)),
               let name = rule.name,
               name == BlockRule.normalizedName(work.title) { return true }
            return false
        case .tag:
            let matchName: String? = {
                if rule.entityID != nil {
                    return sameIDScope ? nil : Self.crossScopeName(for: rule)
                }
                return rule.name
            }()
            if sameIDScope, let id = rule.entityID {
                return work.visibleTags.contains { id == String($0.id) }
            }
            guard let name = matchName else { return false }
            let matchesVisible = work.visibleTags.contains { tag in
                name == BlockRule.normalizedName(tag.name) || scopeAliases[tag.id]?.contains(name) == true
            }
            if matchesVisible { return true }
            if let externalGenres = work.externalMetadata?.genres {
                return externalGenres.contains { name == BlockRule.normalizedName($0) }
            }
            return false
        case .circle:
            if sameIDScope, let id = rule.entityID {
                let nestedID = work.circle.map { String($0.id) }
                let flatID = work.circleId.map { String($0) }
                return id == nestedID || id == flatID
            }
            let matchName: String? = rule.entityID != nil
                ? (sameIDScope ? nil : Self.crossScopeName(for: rule))
                : rule.name
            guard let name = matchName else { return false }
            let circleCreators = (work.externalMetadata?.creators ?? [])
                .filter { $0.taxonomy == .circle }
                .map(\.name)
            return ([work.circle?.title, work.circleName, work.externalMetadata?.circleName].compactMap { $0 } + circleCreators)
                .contains { name == BlockRule.normalizedName($0) }
        case .voiceActor:
            if sameIDScope, let id = rule.entityID {
                return (work.vas ?? []).contains { id == $0.blockingID }
            }
            let matchName: String? = rule.entityID != nil
                ? (sameIDScope ? nil : Self.crossScopeName(for: rule))
                : rule.name
            guard let name = matchName else { return false }
            if (work.vas ?? []).contains(where: { name == BlockRule.normalizedName($0.name) }) {
                return true
            }
            let externalVAs = (work.externalMetadata?.voiceActors ?? [])
                + (work.externalMetadata?.creators ?? []).filter { $0.taxonomy == .cv }.map(\.name)
            return externalVAs.contains { name == BlockRule.normalizedName($0) }
        }
    }

    private func blockEntity(kind: BlockKind, entityID: String?, name: String, scope: BlockRuleScope? = nil) throws {
        let resolvedScope = scope ?? activeScopeProvider()
        if let entityID {
            _ = try Self.validatedInput(entityID)
            try insert(makeRule(kind: kind, entityID: entityID, displayName: name, scopeKey: resolvedScope.rawKey))
        } else {
            let text = try Self.validatedInput(name)
            try insert(makeRule(kind: kind, name: BlockRule.normalizedName(text), displayName: text))
        }
    }

    private func makeRule(kind: BlockKind, entityID: String? = nil, sourceID: String? = nil,
                          name: String? = nil, displayName: String, scopeKey: String? = nil) -> BlockRule {
        let cleanLabel = displayName.components(separatedBy: .controlCharacters)
            .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let label = cleanLabel.isEmpty ? (sourceID ?? entityID ?? kind.displayName) : cleanLabel
        return BlockRule(id: UUID(), kind: kind, entityID: entityID, sourceID: sourceID,
                         name: name, displayName: String(label.prefix(Self.maximumInputLength)),
                         addedAt: Date(), scopeKey: scopeKey)
    }

    private func insert(_ rule: BlockRule) throws {
        try ensureWritable()
        if rule.kind == .work, try completeWorkIdentity(rule) { return }
        guard !rules.contains(where: { Self.sameTarget($0, rule) }) else { return }
        guard rules.count < Self.maximumRules else { throw BlocklistError.capacityReached(Self.maximumRules) }
        try save([rule] + rules)
    }

    /// 手输 RJ 后长按完整作品可补足同一来源下的 API ID；不把不同站点的同名数字主键混成同一规则。
    private func completeWorkIdentity(_ incoming: BlockRule) throws -> Bool {
        guard incoming.entityID != nil || incoming.sourceID != nil else { return false }
        let incomingScope = Self.effectiveIDScope(for: incoming)
        let workRules = rules.filter { $0.kind == .work }
        let idCovered = incoming.entityID.map { id in
            workRules.contains { $0.entityID == id && Self.effectiveIDScope(for: $0) == incomingScope }
        } ?? true
        let sourceCovered = incoming.sourceID.map { source in
            workRules.contains { $0.sourceID == source }
        } ?? true
        if idCovered && sourceCovered { return true }
        guard let index = rules.firstIndex(where: { Self.sameTarget($0, incoming) }) else { return false }
        let existing = rules[index]
        if existing.entityID == nil || existing.sourceID == nil {
            var updated = rules
            updated[index] = BlockRule(
                id: existing.id, kind: .work,
                entityID: existing.entityID ?? incoming.entityID,
                sourceID: existing.sourceID ?? incoming.sourceID,
                name: nil, displayName: incoming.displayName, addedAt: existing.addedAt,
                scopeKey: existing.scopeKey ?? incoming.scopeKey
            )
            try save(updated)
        } else {
            // 同一个真实番号可在接口或不同来源中出现不同 ID；保留旧规则，补存尚未覆盖的标识。
            guard rules.count < Self.maximumRules else { throw BlocklistError.capacityReached(Self.maximumRules) }
            let additional = makeRule(
                kind: .work, entityID: idCovered ? nil : incoming.entityID,
                sourceID: sourceCovered ? nil : incoming.sourceID,
                displayName: incoming.displayName,
                scopeKey: incoming.scopeKey
            )
            try save([additional] + rules)
        }
        return true
    }

    private func ensureWritable() throws {
        if let diagnostic { throw BlocklistError.unreadableStorage(diagnostic) }
    }

    private func save(_ updated: [BlockRule]) throws {
        try Self.validate(updated)
        let aliases = Self.relevantAliases(tagAliases, for: BlockRuleScope.official.rawKey, rules: updated)
        try Self.validateAliases(aliases, rules: updated)
        var nextScopedAliases: [String: [Int: Set<String>]] = [:]
        for (scopeKey, rawMap) in scopedTagAliases where scopeKey != BlockRuleScope.official.rawKey {
            let relevant = Self.relevantAliases(rawMap, for: scopeKey, rules: updated)
            if !relevant.isEmpty { nextScopedAliases[scopeKey] = relevant }
        }
        try Self.validateScopedAliases(nextScopedAliases, rules: updated)
        let persistedScopedAliases = nextScopedAliases.isEmpty ? nil : nextScopedAliases
        let data = try JSONEncoder().encode(
            Envelope(version: 1, rules: updated, tagAliases: aliases, scopedTagAliases: persistedScopedAliases)
        )
        guard data.count <= Self.maximumStorageBytes else {
            throw BlocklistError.invalidInput("屏蔽规则与标签名称关联超过本地存储上限，原数据已保留。")
        }
        defaults.set(data, forKey: key)
        rules = updated
    }

    /// 收集指定作用域可持久化的标签名称：包含跨源手输名称及来自其他作用域的 ID 标签译名，排除同作用域 ID 规则。
    private static func allowedTagAliasNames(for scopeKey: String, rules: [BlockRule]) -> Set<String> {
        var names = Set<String>()
        for rule in rules where rule.kind == .tag {
            if let explicitName = rule.name {
                names.insert(explicitName)
            } else if effectiveIDScope(for: rule).rawKey != scopeKey,
                      let crossName = crossScopeName(for: rule) {
                names.insert(crossName)
            }
        }
        return names
    }

    private static func relevantAliases(_ aliases: [Int: Set<String>], for scopeKey: String, rules: [BlockRule]) -> [Int: Set<String>] {
        let names = allowedTagAliasNames(for: scopeKey, rules: rules)
        guard !names.isEmpty else { return [:] }
        return aliases.reduce(into: [:]) { result, entry in
            let matched = entry.value.intersection(names)
            if !matched.isEmpty { result[entry.key] = matched }
        }
    }

    private static func validateAliases(_ aliases: [Int: Set<String>], rules: [BlockRule]) throws {
        let names = allowedTagAliasNames(for: BlockRuleScope.official.rawKey, rules: rules)
        try validateAliasMap(aliases, allowedNames: names)
    }

    private static func validateScopedAliases(_ scoped: [String: [Int: Set<String>]], rules: [BlockRule]) throws {
        for (scopeKey, aliases) in scoped {
            guard BlockRuleScope(rawKey: scopeKey) != nil, scopeKey != BlockRuleScope.official.rawKey else {
                throw BlocklistError.invalidInput("标签名称关联包含无效的来源作用域。")
            }
            let names = allowedTagAliasNames(for: scopeKey, rules: rules)
            try validateAliasMap(aliases, allowedNames: names)
        }
    }

    private static func validateAliasMap(_ aliases: [Int: Set<String>], allowedNames: Set<String>) throws {
        guard aliases.count <= maximumAliasIdentities,
              aliases.values.reduce(0, { $0 + $1.count }) <= maximumAliasAssociations else {
            throw BlocklistError.invalidInput("标签名称关联数量超过上限，原数据已保留。")
        }
        for (id, values) in aliases {
            guard id > 0, !values.isEmpty, values.isSubset(of: allowedNames) else {
                throw BlocklistError.invalidInput("标签名称关联包含无效 ID 或不属于屏蔽规则的名称。")
            }
            for value in values {
                _ = try validatedInput(value)
                guard value == BlockRule.normalizedName(value) else {
                    throw BlocklistError.invalidInput("标签名称关联未规范化。")
                }
            }
        }
    }

    private static func validatedInput(_ raw: String) throws -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= maximumInputLength, text.utf8.count <= maximumInputLength * 4,
              text.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw BlocklistError.invalidInput("请输入 1 至 \(maximumInputLength) 个字符，且不要包含换行或控制字符。")
        }
        return text
    }

    private static func positiveID(_ value: Int) -> String? {
        value > 0 ? String(value) : nil
    }

    private static func positiveID(_ value: String) -> String? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = Int(value), number > 0 else { return nil }
        return String(number)
    }

    private static func sameTarget(_ lhs: BlockRule, _ rhs: BlockRule) -> Bool {
        guard lhs.kind == rhs.kind else { return false }
        let sameIDScope = effectiveIDScope(for: lhs) == effectiveIDScope(for: rhs)
        if sameIDScope, let id = lhs.entityID, id == rhs.entityID { return true }
        if lhs.kind == .work, let sourceID = lhs.sourceID, sourceID == rhs.sourceID { return true }
        if lhs.kind == .work, let name = lhs.name, name == rhs.name, sameIDScope { return true }
        if lhs.kind != .work, lhs.entityID == nil, rhs.entityID == nil,
           let name = lhs.name, name == rhs.name { return true }
        return false
    }

    private static func validate(_ rules: [BlockRule]) throws {
        guard rules.count <= maximumRules else { throw BlocklistError.capacityReached(maximumRules) }
        var seen: [BlockRule] = []
        var ids: Set<UUID> = []
        for rule in rules {
            _ = try validatedInput(rule.displayName)
            if let scopeKey = rule.scopeKey, BlockRuleScope(rawKey: scopeKey) == nil {
                throw BlocklistError.invalidInput("屏蔽规则包含无效的来源作用域。")
            }
            guard rule.addedAt.timeIntervalSinceReferenceDate.isFinite, ids.insert(rule.id).inserted,
                  !seen.contains(where: { sameTarget($0, rule) }) else {
                throw BlocklistError.invalidInput("屏蔽规则包含无效时间或重复项目。")
            }
            if let id = rule.entityID {
                guard try validatedInput(id) == id else { throw BlocklistError.invalidInput("屏蔽 ID 未规范化。") }
                if rule.kind != .voiceActor, positiveID(id) != id {
                    throw BlocklistError.invalidInput("屏蔽 ID 必须是正整数。")
                }
            }
            if rule.kind == .work {
                if rule.entityID != nil || rule.sourceID != nil {
                    guard rule.name == nil else {
                        throw BlocklistError.invalidInput("作品规则缺少 ID 或真实 RJ 番号。")
                    }
                    if let sourceID = rule.sourceID, BlockRule.normalizedCatalogCode(sourceID) != sourceID {
                        throw BlocklistError.invalidInput("作品规则的 RJ 番号无效。")
                    }
                } else if let name = rule.name {
                    _ = try validatedInput(name)
                    guard name == BlockRule.normalizedName(name) else {
                        throw BlocklistError.invalidInput("屏蔽名称未规范化。")
                    }
                } else {
                    throw BlocklistError.invalidInput("作品规则缺少 ID 或真实 RJ 番号。")
                }
            } else {
                guard rule.sourceID == nil, (rule.entityID != nil) != (rule.name != nil) else {
                    throw BlocklistError.invalidInput("实体规则必须仅使用 ID 或精确名称。")
                }
                if let name = rule.name {
                    _ = try validatedInput(name)
                    guard name == BlockRule.normalizedName(name) else {
                        throw BlocklistError.invalidInput("屏蔽名称未规范化。")
                    }
                }
            }
            seen.append(rule)
        }
    }
}
