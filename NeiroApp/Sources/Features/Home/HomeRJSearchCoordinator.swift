import Foundation
import Observation

/// 首页外源挂载模式下的精确 RJ 跨站聚合协调器与短代号映射。
/// 仅在主页挂载外源、未启用自建与网盘且输入为独立标准 RJ 番号时介入。
enum HomeRJSourceCode {
    static let official = "AO"

    static let eligibleContentProviderIDs: [String] = [
        ExternalSourceID.jasmr,
        ExternalSourceID.asmrHentai,
        ExternalSourceID.asmr18Fans,
        ExternalSourceID.hentaiAsmr,
        ExternalSourceID.japaneseAsmr
    ]

    static func sourceCode(forProviderID providerID: String) -> String? {
        switch providerID {
        case ExternalSourceID.jasmr: return "JM"
        case ExternalSourceID.asmrHentai: return "AH"
        case ExternalSourceID.asmr18Fans: return "AF"
        case ExternalSourceID.hentaiAsmr: return "HA"
        case ExternalSourceID.japaneseAsmr: return "JA"
        default: return nil
        }
    }

    static func isEligibleContentProvider(_ providerID: String) -> Bool {
        sourceCode(forProviderID: providerID) != nil
    }

    static func orderedEligibleProviders(orderedProviderIDs: [String]) -> [String] {
        orderedProviderIDs.filter { isEligibleContentProvider($0) }
    }

    static func sourceCode(for work: Work) -> String {
        if let mount = work.sourceMount {
            return sourceCode(forProviderID: mount.identityKey) ?? ""
        }
        return official
    }
}

@MainActor
@Observable
final class HomeRJSearchCoordinator {
    enum Scope: Equatable, Sendable {
        case officialMain
        case externalHome(String)
    }

    struct PendingVerification: Identifiable, Equatable, Sendable {
        let providerID: String
        let displayName: String
        let url: URL
        var id: String { providerID }
    }

    struct VerificationSheetRequest: Identifiable {
        let providerID: String
        let url: URL
        var id: String { providerID }
    }

    private enum SlotKey: Hashable, Sendable {
        case official
        case external(String)
    }

    private struct SlotOutcome: Sendable {
        var works: [Work] = []
        var coverURLs: [Int: URL] = [:]
        var pendingVerification: PendingVerification? = nil
        var errorMessage: String? = nil
        var didCompleteCleanly: Bool = false
    }

    private(set) var isActive = false
    private(set) var activeScope: Scope?
    private(set) var targetRJ: String?
    private(set) var isLoading = false
    private(set) var refreshingProviderIDs: Set<String> = []
    private(set) var errorMessage: String?
    private(set) var mergedWorks: [Work] = []
    private(set) var mergedCoverURLs: [Int: URL] = [:]
    private(set) var pendingVerifications: [PendingVerification] = []
    private(set) var sourceCodesByWorkID: [Int: String] = [:]

    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var orderedExternalIDs: [String] = HomeRJSourceCode.eligibleContentProviderIDs
    @ObservationIgnored private var slots: [SlotKey: SlotOutcome] = [:]
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var enrichmentTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var retryTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let officialSearcher: (@Sendable (String) async throws -> [Work])?

    init(officialSearcher: (@Sendable (String) async throws -> [Work])? = nil) {
        self.officialSearcher = officialSearcher
    }

    // MARK: - 资格与番号严格解析

    static func shouldAggregateOfficialHome(
        settings: ExternalSourcesSettings,
        isSelfHosted: Bool
    ) -> Bool {
        settings.isHomeEntryAvailable && !isSelfHosted && !settings.isHomeExternalActive
    }

    static func shouldAggregateExternalHome(
        settings: ExternalSourcesSettings,
        providerID: String
    ) -> Bool {
        settings.isHomeEntryAvailable
            && settings.isHomeExternalActive
            && HomeRJSourceCode.isEligibleContentProvider(providerID)
    }

    /// 仅接受独立完整的标准 `RJ` + 6~8 位数字；附带词、标签或排除表达式均不触发多站聚合。
    static func strictRJQuery(_ raw: String) -> String? {
        ExternalRJPattern.normalized(raw)
    }

    static func strictRJQuery(fromSearchExpression expression: String) -> String? {
        let tokens = SearchExpressionParser.parse(expression)
        guard tokens.count == 1, case .plainText(let text) = tokens[0] else {
            return nil
        }
        return ExternalRJPattern.normalized(text)
    }

    static func rjNumericDigits(_ raw: String) -> Int? {
        guard let normalized = ExternalRJPattern.normalized(raw) else { return nil }
        return Int(normalized.dropFirst(2))
    }

    /// 本地二次精准校验：屏蔽站内模糊或相近推荐作品，只保留真实对应当前 RJ 番号的条目。
    static func workMatchesExactRJ(_ work: Work, targetRJ: String) -> Bool {
        guard let targetDigits = rjNumericDigits(targetRJ) else { return false }
        if let mount = work.sourceMount {
            let candidates = [mount.catalogRJ, work.sourceId].compactMap { $0 }
            return candidates.contains { rjNumericDigits($0) == targetDigits }
        }
        if let sid = work.sourceId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            return rjNumericDigits(sid) == targetDigits
        }
        return !work.isLocalImported && work.id > 0 && work.id == targetDigits
    }

    /// 将主站检索历史里的文本与非否定结构化值拆解为外源可直接执行的关键词。
    static func externalSearchQuery(fromHistoryItem item: String) -> String {
        let tokens = SearchExpressionParser.parse(item)
        guard !tokens.isEmpty else {
            return item.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var parts: [String] = []
        for token in tokens {
            switch token {
            case .plainText(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { parts.append(trimmed) }
            case .excludeText:
                continue
            case .structured(_, let value, let negated):
                guard !negated else { continue }
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { parts.append(trimmed) }
            }
        }
        return parts.joined(separator: " ")
    }

    static func historyChipDisplayText(for item: String) -> String {
        let tokens = SearchExpressionParser.parse(item)
        if tokens.count == 1, case .plainText(let text) = tokens[0] {
            return text
        }
        return item
    }

    // MARK: - 跨站并行搜索与单站重验证

    func search(
        rj rawRJ: String,
        scope: Scope,
        api: AsmrAPI,
        registry: ExternalSourceRegistry,
        settings: ExternalSourcesSettings,
        playlistStatus: [String] = []
    ) async {
        guard let normalizedRJ = Self.strictRJQuery(rawRJ) else {
            reset()
            return
        }
        cancelAllTasks()
        generation &+= 1
        let expectedGeneration = generation

        isActive = true
        activeScope = scope
        targetRJ = normalizedRJ
        isLoading = true
        errorMessage = nil
        refreshingProviderIDs = []
        orderedExternalIDs = HomeRJSourceCode.orderedEligibleProviders(orderedProviderIDs: settings.orderedProviderIDs)
        slots = [:]
        mergedWorks = []
        mergedCoverURLs = [:]
        pendingVerifications = []
        sourceCodesByWorkID = [:]

        let externalIDs = orderedExternalIDs
        let task = Task { [weak self] in
            guard let self else { return }
            let outcomes = await self.executeAllQueries(
                rj: normalizedRJ,
                externalIDs: externalIDs,
                api: api,
                registry: registry,
                playlistStatus: playlistStatus
            )
            guard !Task.isCancelled, expectedGeneration == self.generation else { return }
            self.slots = outcomes
            self.isLoading = false
            self.rebuildMergedOutputs()
            self.scheduleEnrichmentForMatchedWorks(
                rj: normalizedRJ,
                externalIDs: externalIDs,
                registry: registry,
                expectedGeneration: expectedGeneration
            )
        }
        searchTask = task
        await task.value
    }

    func retryProvider(
        _ providerID: String,
        registry: ExternalSourceRegistry
    ) async {
        guard isActive,
              let rj = targetRJ,
              HomeRJSourceCode.isEligibleContentProvider(providerID),
              let provider = registry.provider(forProviderID: providerID) else {
            return
        }
        let expectedGeneration = generation
        retryTasks[providerID]?.cancel()
        refreshingProviderIDs.insert(providerID)

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if expectedGeneration == self.generation {
                    self.refreshingProviderIDs.remove(providerID)
                    self.retryTasks[providerID] = nil
                }
            }
            let outcome = await self.fetchExternalSlot(provider: provider, providerID: providerID, rj: rj, registry: registry)
            guard !Task.isCancelled, expectedGeneration == self.generation else { return }
            self.slots[.external(providerID)] = outcome
            self.rebuildMergedOutputs()
            if !outcome.works.isEmpty {
                self.scheduleEnrichmentForProvider(
                    providerID,
                    works: outcome.works,
                    provider: provider,
                    rj: rj,
                    expectedGeneration: expectedGeneration,
                    registry: registry
                )
            }
        }
        retryTasks[providerID] = task
        await task.value
    }

    func reset() {
        cancelAllTasks()
        generation &+= 1
        isActive = false
        activeScope = nil
        targetRJ = nil
        isLoading = false
        refreshingProviderIDs = []
        errorMessage = nil
        slots = [:]
        mergedWorks = []
        mergedCoverURLs = [:]
        pendingVerifications = []
        sourceCodesByWorkID = [:]
    }

    // MARK: - 内部执行与合并

    private func cancelAllTasks() {
        searchTask?.cancel()
        searchTask = nil
        enrichmentTasks.values.forEach { $0.cancel() }
        enrichmentTasks.removeAll()
        retryTasks.values.forEach { $0.cancel() }
        retryTasks.removeAll()
    }

    private func executeAllQueries(
        rj: String,
        externalIDs: [String],
        api: AsmrAPI,
        registry: ExternalSourceRegistry,
        playlistStatus: [String]
    ) async -> [SlotKey: SlotOutcome] {
        var resolvedProviders: [(String, any ExternalSourceProvider)] = []
        for pid in externalIDs {
            if let provider = registry.provider(forProviderID: pid) {
                resolvedProviders.append((pid, provider))
            }
        }
        return await withTaskGroup(of: (SlotKey, SlotOutcome).self, returning: [SlotKey: SlotOutcome].self) { group in
            group.addTask { [officialSearcher] in
                let outcome = await Self.fetchOfficialSlot(
                    rj: rj,
                    api: api,
                    playlistStatus: playlistStatus,
                    officialSearcher: officialSearcher
                )
                return (.official, outcome)
            }
            for (pid, provider) in resolvedProviders {
                group.addTask {
                    let outcome = await self.fetchExternalSlot(
                        provider: provider,
                        providerID: pid,
                        rj: rj,
                        registry: registry
                    )
                    return (.external(pid), outcome)
                }
            }
            var collected: [SlotKey: SlotOutcome] = [:]
            for await (key, outcome) in group {
                collected[key] = outcome
            }
            return collected
        }
    }

    private static func fetchOfficialSlot(
        rj: String,
        api: AsmrAPI,
        playlistStatus: [String],
        officialSearcher: (@Sendable (String) async throws -> [Work])?
    ) async -> SlotOutcome {
        do {
            let apiExpr = SearchViewModel.apiQueryExpression(for: rj)
            let rawWorks: [Work]
            if let officialSearcher {
                rawWorks = try await officialSearcher(apiExpr)
            } else {
                let response = try await api.search(
                    expression: apiExpr,
                    page: 1,
                    pageSize: 20,
                    order: .release,
                    sort: .desc,
                    subtitle: 0,
                    withPlaylistStatus: playlistStatus
                )
                rawWorks = response.works
            }
            let matched = rawWorks.filter { workMatchesExactRJ($0, targetRJ: rj) }
            var covers: [Int: URL] = [:]
            for work in matched {
                covers[work.id] = api.coverURL(workId: work.id, type: "main")
            }
            return SlotOutcome(works: matched, coverURLs: covers, didCompleteCleanly: true)
        } catch is CancellationError {
            return SlotOutcome()
        } catch {
            return SlotOutcome(errorMessage: NetworkErrorText.message(for: error))
        }
    }

    private func fetchExternalSlot(
        provider: any ExternalSourceProvider,
        providerID: String,
        rj: String,
        registry: ExternalSourceRegistry
    ) async -> SlotOutcome {
        do {
            let request = ExternalSourceListRequest(
                keyword: rj,
                sortOrder: .latest,
                page: 1,
                pageSize: 20
            )
            let page = try await provider.list(request)
            try Task.checkCancellation()
            let exactMatches = page.items.filter { Self.workMatchesExactRJ($0, targetRJ: rj) }
            var stampedWorks: [Work] = []
            var covers: [Int: URL] = [:]
            for rawWork in exactMatches {
                guard let mount = rawWork.sourceMount,
                      mount.belongs(to: provider.descriptor),
                      let stamped = registry.stampLocalID(rawWork, mount: mount) else {
                    continue
                }
                stampedWorks.append(stamped)
                if let url = mount.coverURL {
                    covers[stamped.id] = url
                }
            }
            return SlotOutcome(works: stampedWorks, coverURLs: covers, didCompleteCleanly: true)
        } catch is CancellationError {
            return SlotOutcome()
        } catch let error as ExternalSourceError {
            if case .browserVerificationRequired(let url) = error {
                let verification = PendingVerification(
                    providerID: providerID,
                    displayName: ExternalSourceID.displayName(for: providerID),
                    url: url
                )
                return SlotOutcome(pendingVerification: verification)
            }
            return SlotOutcome(errorMessage: NetworkErrorText.message(for: error))
        } catch {
            return SlotOutcome(errorMessage: NetworkErrorText.message(for: error))
        }
    }

    private func rebuildMergedOutputs() {
        var works: [Work] = []
        var covers: [Int: URL] = [:]
        var codes: [Int: String] = [:]
        var verifications: [PendingVerification] = []
        var seenWorkIDs = Set<Int>()
        var anySucceeded = false
        var firstError: String?

        let orderedKeys: [(SlotKey, String)] = [(.official, HomeRJSourceCode.official)] + orderedExternalIDs.compactMap { pid in
            guard let code = HomeRJSourceCode.sourceCode(forProviderID: pid) else { return nil }
            return (.external(pid), code)
        }

        for (slotKey, code) in orderedKeys {
            guard let outcome = slots[slotKey] else { continue }
            if outcome.didCompleteCleanly || outcome.pendingVerification != nil {
                anySucceeded = true
            }
            if firstError == nil, let err = outcome.errorMessage {
                firstError = err
            }
            if let verification = outcome.pendingVerification {
                verifications.append(verification)
            }
            for work in outcome.works {
                guard seenWorkIDs.insert(work.id).inserted else { continue }
                works.append(work)
                codes[work.id] = code
                if let cover = outcome.coverURLs[work.id] {
                    covers[work.id] = cover
                }
            }
        }

        mergedWorks = works
        mergedCoverURLs = covers
        sourceCodesByWorkID = codes
        pendingVerifications = verifications
        errorMessage = (works.isEmpty && verifications.isEmpty && !anySucceeded) ? firstError : nil
    }

    private func scheduleEnrichmentForMatchedWorks(
        rj: String,
        externalIDs: [String],
        registry: ExternalSourceRegistry,
        expectedGeneration: UInt64
    ) {
        for pid in externalIDs {
            guard let provider = registry.provider(forProviderID: pid),
                  let outcome = slots[.external(pid)],
                  !outcome.works.isEmpty else {
                continue
            }
            scheduleEnrichmentForProvider(
                pid,
                works: outcome.works,
                provider: provider,
                rj: rj,
                expectedGeneration: expectedGeneration,
                registry: registry
            )
        }
    }

    private func scheduleEnrichmentForProvider(
        _ providerID: String,
        works: [Work],
        provider: any ExternalSourceProvider,
        rj: String,
        expectedGeneration: UInt64,
        registry: ExternalSourceRegistry
    ) {
        guard provider.requiresListMetadataEnrichment else { return }
        let targets = works.filter { $0.externalMetadata?.hasCatalogEnrichment != true }
        guard !targets.isEmpty else { return }
        enrichmentTasks[providerID]?.cancel()
        enrichmentTasks[providerID] = Task { [weak self] in
            guard let self else { return }
            let metrics = await provider.enrichCatalogBatchMetrics(targets)
            guard !Task.isCancelled, expectedGeneration == self.generation else { return }
            self.applyEnrichedDetails(metrics, forProviderID: providerID, rj: rj, registry: registry)

            let remaining = (self.slots[.external(providerID)]?.works ?? []).filter {
                $0.externalMetadata?.hasCatalogEnrichment != true
            }
            guard !remaining.isEmpty else { return }
            let detailed = await provider.enrichWorks(remaining)
            guard !Task.isCancelled, expectedGeneration == self.generation else { return }
            self.applyEnrichedDetails(detailed, forProviderID: providerID, rj: rj, registry: registry)
        }
    }

    private func applyEnrichedDetails(
        _ details: [Work],
        forProviderID providerID: String,
        rj: String,
        registry: ExternalSourceRegistry
    ) {
        guard var outcome = slots[.external(providerID)], !details.isEmpty else { return }
        var changed = false
        for detail in details where Self.workMatchesExactRJ(detail, targetRJ: rj) {
            guard let mount = detail.sourceMount,
                  let stamped = registry.stampLocalID(detail, mount: mount),
                  let idx = outcome.works.firstIndex(where: { $0.id == stamped.id }) else {
                continue
            }
            outcome.works[idx] = stamped
            if let cover = mount.coverURL {
                outcome.coverURLs[stamped.id] = cover
            }
            changed = true
        }
        guard changed else { return }
        slots[.external(providerID)] = outcome
        rebuildMergedOutputs()
    }
}
