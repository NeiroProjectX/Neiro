import Foundation
import SwiftUI
import Observation
import OSLog

/// 从外源作品详情点击标签、社团或声优跳入列表时，保留筛选语义而非填回输入框。
struct ExternalKeywordFilter: Equatable, Hashable, Sendable {
    enum Kind: String, Equatable, Hashable, Sendable {
        case tag
        case circle
        case voiceActor

        var labelKey: String {
            switch self {
            case .tag: return "标签"
            case .circle: return "社团"
            case .voiceActor: return "声优"
            }
        }
    }

    let term: String
    let kind: Kind

    static func normalizeTerm(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func entityMatches(_ entity: SourceEntityRef?, filter: ExternalKeywordFilter) -> Bool {
        guard let entity else { return false }
        let matchesTaxonomy = (entity.taxonomy == .circle && filter.kind == .circle)
            || (entity.taxonomy == .cv && filter.kind == .voiceActor)
        guard matchesTaxonomy else { return false }
        return normalizeTerm(entity.name) == normalizeTerm(filter.term)
    }

    static func normalizedFilters(
        _ filters: [ExternalKeywordFilter],
        excluding entity: SourceEntityRef?
    ) -> [ExternalKeywordFilter] {
        var result: [ExternalKeywordFilter] = []
        var seenKeys: Set<String> = []
        for item in filters {
            let trimmed = item.term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let clean = ExternalKeywordFilter(term: trimmed, kind: item.kind)
            guard !entityMatches(entity, filter: clean) else { continue }
            let key = "\(clean.kind.rawValue)::\(normalizeTerm(trimmed))"
            guard seenKeys.insert(key).inserted else { continue }
            result.append(clean)
        }
        return result
    }
}

/// 外源页面只在目录响应确认后提交导航，含文件的目录直接打开详情并保留原页面位置。
@MainActor
@Observable
final class ExternalSourcesViewModel {
    enum Audience: String, CaseIterable {
        case boys, girls, allages

        var title: String {
            switch self {
            case .boys: "男性向"
            case .girls: "女性向"
            case .allages: "全年龄"
            }
        }
    }

    private(set) var works: [Work] = []
    /// 当前目录的直属文件入口，不计入子目录分页。
    private(set) var currentDirectoryWork: Work?
    private(set) var coverURLs: [Int: URL] = [:]
    var page: Int = 1
    var pageSize: Int = ExternalSourcesViewModel.defaultPageSize
    private var pagination = ExternalSourcePagination.itemCount(0)
    var totalCount: Int? { pagination.totalCount }
    private(set) var isLoading = false
    private(set) var selectedProviderID: String
    private(set) var keyword = ""
    private(set) var selectedKeywordFilters: [ExternalKeywordFilter] = []
    private(set) var selectedCategory: SourceEntityRef?
    private(set) var selectedEntity: SourceEntityRef?
    private(set) var selectedSortOrder: ExternalSourceSortOrder = .latest
    private(set) var selectedSortDirection: ExternalSourceSortDirection = .desc
    private(set) var selectedSortTimeRange: ExternalSourceSortTimeRange = .all
    private(set) var selectedArchiveMonth: ExternalSourceArchiveMonth?
    private(set) var selectedJasmrFilters: ExternalJasmrFilterOptions = .defaultFilter
    /// 每项都是实际路径前缀；从搜索进入深层目录时也包含全部祖先。
    private(set) var directoryPath: [String] = []
    private(set) var hasLoaded = false
    private(set) var isEnrichingMetadata = false
    private(set) var directoryNodes: [TrackNode] = []
    private(set) var isLoadingDirectoryNodes = false
    private(set) var hasLoadedDirectoryNodes = false
    private(set) var directoryNodesError: String?
    /// 按当前外源站点隔离保存最后查看的作品，切换站点时不串显其他站点条目。
    var lastViewedWork: Work? {
        lastViewedWorkByProvider[selectedProviderID]
    }
    private var lastViewedWorkByProvider: [String: Work] = [:]

    static let defaultPageSize = 20

    var totalPages: Int { pagination.totalPages(pageSize: pageSize) }
    var allowsPageSizeSelection: Bool { pagination.allowsPageSizeSelection }
    var isBrowsing: Bool { keyword.isEmpty && selectedKeywordFilters.isEmpty }
    /// 仅在检索型来源或网盘搜索结果态展示「X 部」，目录树浏览态混合文件夹与文件故隐藏顶部总数。
    var showsResultCountLabel: Bool { !(isDirectorySource && isBrowsing) }
    var showsAudienceFilter: Bool { selectedProviderID == ExternalSourceID.asmr18Fans }
    var showsJapaneseAsmrFilters: Bool { selectedProviderID == ExternalSourceID.japaneseAsmr }
    var showsJasmrFilters: Bool { selectedProviderID == ExternalSourceID.jasmr }
    var availableSortTimeRanges: [ExternalSourceSortTimeRange] {
        guard showsJapaneseAsmrFilters, selectedArchiveMonth == nil else { return [] }
        return JapaneseAsmrSourceProvider.supportedTimeRanges(for: selectedSortOrder)
    }
    var audienceCategories: [SourceEntityRef] { categoryOptions[selectedProviderID] ?? [] }
    var canGoUp: Bool { isBrowsing && !directoryPath.isEmpty }
    var currentDirectoryName: String? { directoryPath.last.map { AListPaths.lastComponent($0) } }
    var isDirectorySource: Bool {
        registry.provider(forProviderID: selectedProviderID)?.descriptor.providerID == ExternalSourceID.alistProvider
    }
    var showsDirectoryBreadcrumb: Bool { isBrowsing && isDirectorySource }
    var directoryRootLabel: String {
        ExternalSourceID.displayName(for: selectedProviderID).uppercased()
    }
    var inlineDirectoryFiles: [TrackNode] {
        guard visibleDirectoryWork != nil else { return [] }
        return directoryNodes.filter { !$0.isFolder }
    }

    /// 目录浏览态把子文件夹与当前目录文件合并为统一分页切片，避免作者/合集目录一次铺开数百条文件。
    func directoryFilesForCurrentPage(hidingSubtitles: Bool) -> [TrackNode] {
        guard visibleDirectoryWork != nil else { return [] }
        let allFiles = hidingSubtitles ? inlineDirectoryFiles.filter { !$0.isSubtitleFile } : inlineDirectoryFiles
        guard isDirectorySource && isBrowsing else { return allFiles }
        let folderTotal = pagination.totalCount ?? works.count
        let size = max(1, pageSize)
        let clampedPage = min(max(1, page), effectiveTotalPages(hidingSubtitles: hidingSubtitles))
        let windowStart = (clampedPage - 1) * size
        let windowEnd = windowStart + size
        let fileStart = max(0, windowStart - folderTotal)
        let fileEnd = min(allFiles.count, windowEnd - folderTotal)
        guard fileStart < fileEnd else { return [] }
        return Array(allFiles[fileStart..<fileEnd])
    }

    func effectiveTotalPages(hidingSubtitles: Bool) -> Int {
        guard isDirectorySource && isBrowsing, visibleDirectoryWork != nil else {
            return totalPages
        }
        let folderTotal = pagination.totalCount ?? works.count
        let fileCount = (hidingSubtitles ? inlineDirectoryFiles.filter { !$0.isSubtitleFile } : inlineDirectoryFiles).count
        return Pagination.pageCount(totalCount: folderTotal + fileCount, pageSize: max(1, pageSize))
    }

    func effectivePaginationTotalCount(hidingSubtitles: Bool) -> Int? {
        guard isDirectorySource && isBrowsing, visibleDirectoryWork != nil else {
            return totalCount
        }
        let folderTotal = pagination.totalCount ?? works.count
        let fileCount = (hidingSubtitles ? inlineDirectoryFiles.filter { !$0.isSubtitleFile } : inlineDirectoryFiles).count
        return folderTotal + fileCount
    }

    func effectiveAllowsPageSizeSelection() -> Bool {
        if isDirectorySource && isBrowsing && visibleDirectoryWork != nil {
            return true
        }
        return allowsPageSizeSelection
    }

    var isDirectoryRoot: Bool {
        isBrowsing && directoryPath.isEmpty
            && registry.provider(forProviderID: selectedProviderID)?.descriptor.providerID == ExternalSourceID.alistProvider
    }

    /// 目录站根层只展示文件夹；实际文件仍保留在响应与详情文件树中。
    var visibleDirectoryWork: Work? { isDirectoryRoot ? nil : currentDirectoryWork }

    var error: String? {
        failure.map { message(for: $0.cause, providerID: $0.operation.location.providerID) }
    }

    var errorTitle: LocalizedStringKey {
        if browserVerificationURL != nil { return "需要网站验证" }
        if let restriction = failure?.accessRestriction {
            return restriction.requirement == .membership ? "需要会员权限" : "访问受限"
        }
        let hasSearchQuery = failure?.operation.location.keyword.isEmpty == false
            || failure?.operation.location.keywordFilters.isEmpty == false
        return hasSearchQuery ? "搜索失败" : "加载失败"
    }

    var errorSourcePageURL: URL? { failure?.accessRestriction?.sourcePageURL }
    var browserVerificationURL: URL? { failure?.browserVerificationURL }

    private let registry: ExternalSourceRegistry
    private let settings: ExternalSourcesSettings
    private var loadGeneration: UInt64 = 0
    private var cache: [CacheKey: CachedPage] = [:]
    private var directoryNodeCache: [String: [TrackNode]] = [:]
    private var directoryLoadGeneration: UInt64 = 0
    private var sourceLocations: [String: PageLocation] = [:]
    private var categoryOptions: [String: [SourceEntityRef]] = [:]
    private var failure: FailedRequest?
    @ObservationIgnored private(set) var metadataTask: Task<Void, Never>?
    @ObservationIgnored private var visibleEnrichDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var directoryNodesTask: Task<Void, Never>?
    @ObservationIgnored private var directoryDurationTask: Task<[TrackNode], Never>?
    private var attemptedDurationKeys: Set<String> = []
    private var appearedWorkKeys: Set<String> = []
    private var attemptedRichWorkKeys: Set<String> = []
    private var refreshingWorkKeys: Set<String> = []
    /// 整页刷新或单卡刷新代数，用于清掉封面缓存后强制 `RemoteImage` 重下最新封面。
    private(set) var coverReloadToken: Int = 0
    private var itemCoverReloadTokens: [String: Int] = [:]

    func coverReloadToken(for work: Work) -> Int {
        coverReloadToken &+ (work.sourceMount.flatMap { itemCoverReloadTokens[$0.identityKey] } ?? 0)
    }
    private var metricsPrefetchedLocationKeys: Set<CacheKey> = []
    private static let metadataLogger = Logger(subsystem: "Neiro", category: "ExternalListMetadata")
    private static let metadataConcurrency = 3
    private static let visibleEnrichChunkSize = 6

    private struct MetadataFetch: Sendable {
        let reference: SourceWorkRef
        let result: Result<Work, Error>
    }

    private struct CacheKey: Hashable {
        let providerID: String
        let keyword: String
        let keywordFilters: [ExternalKeywordFilter]
        let directory: String
        let categoryID: String?
        let entityID: String?
        let sortOrder: ExternalSourceSortOrder
        let sortDirection: ExternalSourceSortDirection
        let sortTimeRange: ExternalSourceSortTimeRange
        let archiveMonth: ExternalSourceArchiveMonth?
        let jasmrFilters: ExternalJasmrFilterOptions
    }

    private struct PageLocation: Equatable {
        let providerID: String
        let keyword: String
        let keywordFilters: [ExternalKeywordFilter]
        let directoryPath: [String]
        let category: SourceEntityRef?
        let entity: SourceEntityRef?
        let sortOrder: ExternalSourceSortOrder
        let sortDirection: ExternalSourceSortDirection
        let sortTimeRange: ExternalSourceSortTimeRange
        let archiveMonth: ExternalSourceArchiveMonth?
        let jasmrFilters: ExternalJasmrFilterOptions
        let page: Int
        let pageSize: Int

        init(providerID: String, keyword: String, keywordFilters: [ExternalKeywordFilter] = [],
             directoryPath: [String],
             category: SourceEntityRef?, entity: SourceEntityRef?,
             sortOrder: ExternalSourceSortOrder, sortDirection: ExternalSourceSortDirection,
             sortTimeRange: ExternalSourceSortTimeRange = .all,
             archiveMonth: ExternalSourceArchiveMonth? = nil,
             jasmrFilters: ExternalJasmrFilterOptions = .defaultFilter,
             page: Int, pageSize: Int) {
            self.providerID = providerID
            self.keyword = keyword
            self.keywordFilters = ExternalKeywordFilter.normalizedFilters(keywordFilters, excluding: entity)
            self.directoryPath = directoryPath
            self.category = category
            self.entity = entity
            self.sortOrder = sortOrder
            self.sortDirection = sortDirection
            self.sortTimeRange = sortTimeRange
            self.archiveMonth = archiveMonth
            self.jasmrFilters = jasmrFilters
            self.page = page
            self.pageSize = pageSize
        }

        var cacheKey: CacheKey {
            let normalizedFilters = keywordFilters.map {
                ExternalKeywordFilter(term: ExternalSourceIdentity.keyComponent($0.term), kind: $0.kind)
            }
            return CacheKey(providerID: providerID,
                            keyword: ExternalSourceIdentity.keyComponent(keyword),
                            keywordFilters: normalizedFilters,
                            directory: ExternalSourceIdentity.keyComponent(directoryPath.last ?? ""),
                            categoryID: category?.id, entityID: entity?.id,
                            sortOrder: sortOrder, sortDirection: sortDirection,
                            sortTimeRange: sortTimeRange, archiveMonth: archiveMonth,
                            jasmrFilters: jasmrFilters)
        }

        var request: ExternalSourceListRequest {
            let combinedKeyword = (keywordFilters.map(\.term) + (keyword.isEmpty ? [] : [keyword]))
                .joined(separator: " ")
            let singleTagQuery: String? = (keyword.isEmpty && entity == nil && keywordFilters.count == 1
                && keywordFilters[0].kind == .tag) ? keywordFilters[0].term : nil
            return ExternalSourceListRequest(keyword: combinedKeyword, tagQuery: singleTagQuery,
                                             directory: directoryPath.last,
                                             category: category, entity: entity, sortOrder: sortOrder,
                                             sortDirection: sortDirection, sortTimeRange: sortTimeRange,
                                             archiveMonth: archiveMonth,
                                             jasmrFilters: providerID == ExternalSourceID.jasmr ? jasmrFilters : nil,
                                             page: page, pageSize: pageSize)
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.cacheKey == rhs.cacheKey && lhs.page == rhs.page && lhs.pageSize == rhs.pageSize
        }
    }

    private struct PageOperation {
        let location: PageLocation
        let opensContentDirectly: Bool
    }

    private struct FailedRequest {
        let operation: PageOperation
        let cause: Error

        var accessRestriction: (requirement: ExternalSourceAccessRequirement, sourcePageURL: URL)? {
            guard let external = cause as? ExternalSourceError,
                  case .accessRestricted(let requirement, let sourcePageURL) = external else { return nil }
            return (requirement, sourcePageURL)
        }

        var browserVerificationURL: URL? {
            guard let external = cause as? ExternalSourceError,
                  case .browserVerificationRequired(let url) = external else { return nil }
            return url
        }
    }

    private struct CachedPage {
        let location: PageLocation
        let works: [Work]
        let currentDirectoryWork: Work?
        let coverURLs: [Int: URL]
        let pagination: ExternalSourcePagination
    }

    init(registry: ExternalSourceRegistry, settings: ExternalSourcesSettings,
         initialProviderID: String? = nil, initialEntity: SourceEntityRef? = nil) {
        self.registry = registry
        self.settings = settings
        let initial = initialEntity?.descriptor.identityKey ?? initialProviderID ?? settings.selectedProviderID
        selectedProviderID = initial
        selectedEntity = initialEntity
        selectedSortOrder = Self.defaultSortOrder(for: initial)
    }

    deinit {
        metadataTask?.cancel()
        visibleEnrichDebounceTask?.cancel()
        directoryNodesTask?.cancel()
        directoryDurationTask?.cancel()
    }

    static func defaultSortOrder(for providerID: String) -> ExternalSourceSortOrder {
        providerID == ExternalSourceID.asmrHentai ? .latestRelease : .latest
    }

    // MARK: - 来源与目录导航

    private func resolvedLocation(forProvider providerID: String, keyword raw: String?) -> PageLocation {
        let query = (raw ?? keyword).trimmingCharacters(in: .whitespacesAndNewlines)
        // 搜索词属于当前输入；只在无搜索词时恢复各站自己的浏览位置。
        let saved = sourceLocations[providerID]
        if query.isEmpty,
           let saved, saved.keyword.isEmpty, saved.keywordFilters.isEmpty, saved.category == nil, saved.entity == nil {
            return saved
        }
        return PageLocation(providerID: providerID, keyword: query, directoryPath: [],
                            category: nil, entity: nil,
                            sortOrder: Self.defaultSortOrder(for: providerID),
                            sortDirection: .desc,
                            page: 1, pageSize: pageSize)
    }

    /// 同步切换来源并进入骨架屏或命中缓存，避免异步任务起跑前闪出一帧空状态提示。
    func beginProviderSwitch(_ providerID: String, keyword raw: String? = nil) {
        guard ExternalSourceID.allProviderIDs.contains(providerID),
              providerID != selectedProviderID else { return }
        let location = resolvedLocation(forProvider: providerID, keyword: raw)
        metadataTask?.cancel()
        metadataTask = nil
        visibleEnrichDebounceTask?.cancel()
        visibleEnrichDebounceTask = nil
        isEnrichingMetadata = false
        directoryLoadGeneration &+= 1
        directoryNodesTask?.cancel()
        directoryNodesTask = nil
        directoryDurationTask?.cancel()
        directoryDurationTask = nil
        isLoadingDirectoryNodes = false
        loadGeneration &+= 1
        failure = nil
        appearedWorkKeys.removeAll()
        attemptedRichWorkKeys.removeAll()
        refreshingWorkKeys.removeAll()
        if location.keyword.isEmpty,
           let cached = cache[location.cacheKey], cached.location == location {
            apply(cached)
            isLoading = false
        } else {
            clearResults()
            applyLocation(location)
            isLoading = true
        }
    }

    func selectProvider(_ providerID: String, keyword raw: String? = nil, forceReload: Bool = false) async {
        guard ExternalSourceID.allProviderIDs.contains(providerID),
              forceReload || providerID != selectedProviderID else { return }
        let location = resolvedLocation(forProvider: providerID, keyword: raw)
        settings.setSelectedProviderID(providerID)
        _ = await perform(PageOperation(location: location, opensContentDirectly: false),
                          useCache: location.keyword.isEmpty)
    }

    func selectCategory(_ category: SourceEntityRef?, keyword raw: String) async {
        await selectBrowseSection(category: category, sortOrder: .latest, sortDirection: .desc, keyword: raw)
    }

    func selectAudience(_ audience: Audience?, keyword raw: String) async {
        guard let audience else {
            await selectCategory(nil, keyword: raw)
            return
        }
        if let cached = categoryOptions[selectedProviderID]?.first(where: { $0.slug == audience.rawValue }) {
            await selectCategory(cached, keyword: raw)
            return
        }
        guard let provider = registry.provider(forProviderID: selectedProviderID) else {
            let location = PageLocation(providerID: selectedProviderID,
                                        keyword: raw.trimmingCharacters(in: .whitespacesAndNewlines),
                                        keywordFilters: selectedKeywordFilters,
                                        directoryPath: [], category: nil, entity: selectedEntity,
                                        sortOrder: .latest, sortDirection: .desc, page: 1, pageSize: pageSize)
            failure = FailedRequest(operation: PageOperation(location: location, opensContentDirectly: false),
                                    cause: ExternalSourceError.providerUnavailable)
            return
        }
        do {
            let categories = try await provider.fetchCategories()
            let ordered = try orderedAudienceCategories(categories, descriptor: provider.descriptor)
            categoryOptions[selectedProviderID] = ordered
            let matched = ordered.first { $0.slug == audience.rawValue }
            await selectCategory(matched, keyword: raw)
        } catch {
            let location = PageLocation(providerID: selectedProviderID,
                                        keyword: raw.trimmingCharacters(in: .whitespacesAndNewlines),
                                        keywordFilters: selectedKeywordFilters,
                                        directoryPath: [], category: nil, entity: selectedEntity,
                                        sortOrder: .latest, sortDirection: .desc, page: 1, pageSize: pageSize)
            failure = FailedRequest(operation: PageOperation(location: location, opensContentDirectly: false),
                                    cause: error)
        }
    }

    func selectJapaneseAsmrCategory(_ definition: JapaneseAsmrSourceProvider.CategoryDefinition?,
                                    keyword raw: String) async {
        guard selectedProviderID == ExternalSourceID.japaneseAsmr else { return }
        let descriptor = registry.provider(forProviderID: selectedProviderID)?.descriptor
            ?? JapaneseAsmrSourceProvider.sharedDescriptor
        let category = definition.map {
            SourceEntityRef(descriptor: descriptor, taxonomy: .category,
                            termID: $0.termID, name: $0.name, slug: $0.slug)
        }
        await selectBrowseSection(category: category,
                                  sortOrder: selectedSortOrder,
                                  sortDirection: selectedSortDirection,
                                  sortTimeRange: selectedSortTimeRange,
                                  archiveMonth: nil,
                                  keyword: raw)
    }

    func selectJapaneseAsmrArchiveMonth(_ archiveMonth: ExternalSourceArchiveMonth?,
                                        keyword raw: String) async {
        guard selectedProviderID == ExternalSourceID.japaneseAsmr else { return }
        await selectBrowseSection(category: archiveMonth == nil ? selectedCategory : nil,
                                  sortOrder: selectedSortOrder,
                                  sortDirection: selectedSortDirection,
                                  sortTimeRange: archiveMonth == nil ? selectedSortTimeRange : .all,
                                  archiveMonth: archiveMonth,
                                  keyword: raw)
    }

    func selectJasmrFilters(_ filters: ExternalJasmrFilterOptions, keyword raw: String) async {
        guard selectedProviderID == ExternalSourceID.jasmr else { return }
        await selectBrowseSection(category: nil,
                                  sortOrder: selectedSortOrder,
                                  sortDirection: .desc,
                                  sortTimeRange: .all,
                                  archiveMonth: nil,
                                  jasmrFilters: filters,
                                  keyword: raw)
    }

    func selectSortOrder(_ sortOrder: ExternalSourceSortOrder, keyword raw: String) async {
        if selectedProviderID == ExternalSourceID.japaneseAsmr {
            let range: ExternalSourceSortTimeRange
            if selectedArchiveMonth == nil {
                let allowed = JapaneseAsmrSourceProvider.supportedTimeRanges(for: sortOrder)
                range = allowed.contains(selectedSortTimeRange) ? selectedSortTimeRange : .all
            } else {
                range = .all
            }
            await selectBrowseSection(category: selectedCategory,
                                      sortOrder: sortOrder,
                                      sortDirection: .desc,
                                      sortTimeRange: range,
                                      archiveMonth: selectedArchiveMonth,
                                      keyword: raw)
        } else if selectedProviderID == ExternalSourceID.jasmr {
            await selectBrowseSection(category: nil,
                                      sortOrder: sortOrder,
                                      sortDirection: .desc,
                                      sortTimeRange: .all,
                                      archiveMonth: nil,
                                      jasmrFilters: selectedJasmrFilters,
                                      keyword: raw)
        } else {
            await selectBrowseSection(category: nil, sortOrder: sortOrder, sortDirection: .desc,
                                      sortTimeRange: .all, archiveMonth: nil, keyword: raw)
        }
    }

    func selectSortTimeRange(_ range: ExternalSourceSortTimeRange, keyword raw: String) async {
        guard showsJapaneseAsmrFilters, availableSortTimeRanges.contains(range) else { return }
        await selectBrowseSection(category: selectedCategory,
                                  sortOrder: selectedSortOrder,
                                  sortDirection: selectedSortDirection,
                                  sortTimeRange: range,
                                  archiveMonth: nil,
                                  keyword: raw)
    }

    func selectSortDirection(_ direction: ExternalSourceSortDirection, keyword raw: String) async {
        guard selectedSortOrder.supportsSortDirection else { return }
        await selectBrowseSection(category: selectedCategory, sortOrder: selectedSortOrder,
                                  sortDirection: direction, sortTimeRange: selectedSortTimeRange,
                                  archiveMonth: selectedArchiveMonth,
                                  keyword: raw)
    }

    /// ASMR18Fans 受众分类与原站榜单互斥；JapaneseASMR 允许分类、排序与时间范围组合，年月归档与分类互斥。
    private func selectBrowseSection(category: SourceEntityRef?, sortOrder: ExternalSourceSortOrder,
                                     sortDirection: ExternalSourceSortDirection,
                                     sortTimeRange: ExternalSourceSortTimeRange = .all,
                                     archiveMonth: ExternalSourceArchiveMonth? = nil,
                                     jasmrFilters: ExternalJasmrFilterOptions? = nil,
                                     keyword raw: String) async {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeJasmrFilters = selectedProviderID == ExternalSourceID.jasmr
            ? (jasmrFilters ?? selectedJasmrFilters)
            : .defaultFilter
        let location = PageLocation(providerID: selectedProviderID, keyword: query,
                                    keywordFilters: selectedKeywordFilters, directoryPath: [],
                                    category: category, entity: selectedEntity,
                                    sortOrder: sortOrder, sortDirection: sortDirection,
                                    sortTimeRange: sortTimeRange,
                                    archiveMonth: archiveMonth,
                                    jasmrFilters: activeJasmrFilters,
                                    page: 1, pageSize: pageSize)
        _ = await perform(PageOperation(location: location, opensContentDirectly: false),
                          useCache: sortOrder != .random)
    }

    /// 详情反查与清除筛选共用列表入口；换来源时受众条件不跨站传递。
    func selectEntity(_ entity: SourceEntityRef?, keyword raw: String,
                      preserveKeywordFilters: Bool = true) async {
        let providerID = entity?.descriptor.identityKey ?? selectedProviderID
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let sameProvider = providerID == selectedProviderID
        let location = PageLocation(providerID: providerID, keyword: query,
                                    keywordFilters: (sameProvider && preserveKeywordFilters) ? selectedKeywordFilters : [],
                                    directoryPath: [],
                                    category: sameProvider ? selectedCategory : nil, entity: entity,
                                    sortOrder: sameProvider ? selectedSortOrder : Self.defaultSortOrder(for: providerID),
                                    sortDirection: sameProvider ? selectedSortDirection : .desc,
                                    sortTimeRange: sameProvider ? selectedSortTimeRange : .all,
                                    jasmrFilters: sameProvider ? selectedJasmrFilters : .defaultFilter,
                                    page: 1, pageSize: pageSize)
        settings.setSelectedProviderID(providerID)
        _ = await perform(PageOperation(location: location, opensContentDirectly: false), useCache: true)
    }

    /// 详情点击标签或纯文本创作者时追加挂载到现有条件后方，并自动对相同标签/社团/声优去重。
    func appendKeywordFilter(_ filter: ExternalKeywordFilter, keyword raw: String,
                             preserveEntity: Bool = true) async {
        let activeEntity = preserveEntity ? selectedEntity : nil
        let nextFilters = ExternalKeywordFilter.normalizedFilters(selectedKeywordFilters + [filter], excluding: activeEntity)
        await applyKeywordFilters(nextFilters, keyword: raw, entity: activeEntity)
    }

    /// 移除指定筛选芯片，保留其余组合条件。
    func removeKeywordFilter(_ filter: ExternalKeywordFilter, keyword raw: String) async {
        let targetTerm = ExternalKeywordFilter.normalizeTerm(filter.term)
        let nextFilters = selectedKeywordFilters.filter {
            !($0.kind == filter.kind && ExternalKeywordFilter.normalizeTerm($0.term) == targetTerm)
        }
        await applyKeywordFilters(nextFilters, keyword: raw, entity: selectedEntity)
    }

    private func applyKeywordFilters(_ filters: [ExternalKeywordFilter], keyword raw: String,
                                     entity: SourceEntityRef?) async {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let clearsArchiveScopes = selectedProviderID == ExternalSourceID.japaneseAsmr
            && (!filters.isEmpty || !query.isEmpty)
        let preservedCategory = clearsArchiveScopes ? nil : selectedCategory
        let preservedArchiveMonth = clearsArchiveScopes ? nil : selectedArchiveMonth
        let location = PageLocation(
            providerID: selectedProviderID,
            keyword: query,
            keywordFilters: filters,
            directoryPath: [],
            category: preservedCategory,
            entity: entity,
            sortOrder: selectedSortOrder,
            sortDirection: selectedSortDirection,
            sortTimeRange: selectedSortTimeRange,
            archiveMonth: preservedArchiveMonth,
            jasmrFilters: selectedProviderID == ExternalSourceID.jasmr ? selectedJasmrFilters : .defaultFilter,
            page: 1,
            pageSize: pageSize
        )
        _ = await perform(PageOperation(location: location, opensContentDirectly: false), useCache: true)
    }

    /// 先检查目标，直达详情时不改变父目录、搜索词、页码或当前结果。
    @discardableResult
    func enterDirectory(_ rawWorkKey: String) async -> Work? {
        let path = Self.directoryHierarchy(for: rawWorkKey)
        guard !path.isEmpty,
              !isBrowsing || path.map(ExternalSourceIdentity.keyComponent)
                != directoryPath.map(ExternalSourceIdentity.keyComponent) else {
            cancelPendingNavigation()
            return nil
        }
        let location = PageLocation(providerID: selectedProviderID, keyword: "", directoryPath: path,
                                    category: nil, entity: nil, sortOrder: .latest, sortDirection: .desc,
                                    page: 1, pageSize: pageSize)
        return await perform(PageOperation(location: location, opensContentDirectly: true), useCache: true)
    }

    func goToRoot() async {
        guard !directoryPath.isEmpty || !isBrowsing else {
            cancelPendingNavigation()
            return
        }
        await goToDirectory("")
    }

    /// 面包屑与网盘内联浏览共用路径跳转，始终在当前页面原地展开目录与文件。
    func goToDirectory(_ rawWorkKey: String, useCache: Bool = true, defersInlineDirectoryLoad: Bool = false) async {
        let location = PageLocation(providerID: selectedProviderID, keyword: "",
                                    directoryPath: Self.directoryHierarchy(for: rawWorkKey),
                                    category: nil, entity: nil, sortOrder: .latest, sortDirection: .desc,
                                    page: 1, pageSize: pageSize)
        _ = await perform(
            PageOperation(location: location, opensContentDirectly: false),
            useCache: useCache,
            defersInlineDirectoryLoad: defersInlineDirectoryLoad
        )
    }

    func openDirectoryInline(_ rawWorkKey: String) async {
        let path = Self.directoryHierarchy(for: rawWorkKey)
        guard !path.isEmpty else {
            await goToRoot()
            return
        }
        if isBrowsing,
           path.map(ExternalSourceIdentity.keyComponent) == directoryPath.map(ExternalSourceIdentity.keyComponent) {
            await reloadInlineDirectoryNodesIfNeeded()
            return
        }
        await goToDirectory(rawWorkKey)
    }

    func reloadInlineDirectoryNodesIfNeeded() async {
        await loadInlineDirectoryNodes(forceRefresh: true)
    }

    /// 显式等待目录文件列表加载完成后再执行深链或移除校验，避免并发后台 Task 尚未置位时误判为缺失。
    func awaitInlineDirectoryNodesLoad(forceRefresh: Bool) async {
        directoryNodesTask?.cancel()
        directoryNodesTask = nil
        await loadInlineDirectoryNodes(forceRefresh: forceRefresh)
    }

    /// 跨设置页或主页跳转至目标外源目录并完整拉取文件树，定位到对应分页后核对移除状态。
    @discardableResult
    func jumpToDirectory(
        _ jump: ExternalDirectoryJumpTarget,
        forceRefresh: Bool = true,
        hidingSubtitles: Bool = false
    ) async -> TrackNode? {
        if selectedProviderID != jump.combinedProviderID {
            beginProviderSwitch(jump.combinedProviderID, keyword: "")
        }
        if forceRefresh {
            let providerPrefix = jump.combinedProviderID + "::"
            cache = cache.filter { $0.key.providerID != jump.combinedProviderID }
            directoryNodeCache = directoryNodeCache.filter { !$0.key.hasPrefix(providerPrefix) }
            attemptedDurationKeys = attemptedDurationKeys.filter { !$0.hasPrefix(providerPrefix) }
            await registry.provider(forProviderID: jump.combinedProviderID)?.invalidateDirectoryCache()
        }
        await goToDirectory(jump.rawWorkKey, useCache: !forceRefresh, defersInlineDirectoryLoad: true)
        await awaitInlineDirectoryNodesLoad(forceRefresh: forceRefresh)
        guard !Task.isCancelled,
              hasLoadedDirectoryNodes,
              error == nil,
              directoryNodesError == nil else {
            return nil
        }
        guard let targetKey = jump.highlightTrackKey, !targetKey.isEmpty else {
            return nil
        }
        let targetNorm = ExternalSourceIdentity.keyComponent(targetKey)
        let matchedNode = inlineDirectoryFiles.first { node in
            guard let raw = node.sourceTrackMount?.rawTrackKey else { return false }
            return raw == targetKey || ExternalSourceIdentity.keyComponent(raw) == targetNorm
        }
        if let matchedNode {
            if let recID = jump.savedRecordID {
                ExternalPersonalLibraryStore.shared.clearFileTreeTrackRemoved(
                    scope: .external,
                    trackIdentityKey: recID
                )
            }
            let visibleFiles = hidingSubtitles
                ? inlineDirectoryFiles.filter { !$0.isSubtitleFile }
                : inlineDirectoryFiles
            if let fileIndex = visibleFiles.firstIndex(where: { $0.id == matchedNode.id }) {
                let folderTotal = pagination.totalCount ?? works.count
                let size = max(1, pageSize)
                let targetPage = ((folderTotal + fileIndex) / size) + 1
                let clamped = min(max(1, targetPage), max(1, effectiveTotalPages(hidingSubtitles: hidingSubtitles)))
                if page != clamped {
                    _ = await perform(
                        PageOperation(location: currentLocation(page: clamped), opensContentDirectly: false),
                        useCache: true
                    )
                    if !directoryNodeCache.isEmpty {
                        await awaitInlineDirectoryNodesLoad(forceRefresh: false)
                    }
                }
            }
        } else if let recID = jump.savedRecordID {
            ExternalPersonalLibraryStore.shared.markFileTreeTrackRemoved(
                scope: .external,
                trackIdentityKey: recID
            )
        }
        return matchedNode
    }

    func inlinePlaybackQueue(for selectedNode: TrackNode) -> (work: Work, tracks: [AudioTrack], startIndex: Int)? {
        guard selectedNode.isAudio,
              let work = visibleDirectoryWork,
              let mount = work.sourceMount,
              let provider = registry.provider(for: mount) else {
            return nil
        }
        let audioNodes = inlineDirectoryFiles.filter(\.isAudio)
        let builtTracks: [AudioTrack] = audioNodes.compactMap { node in
            guard let trackKey = node.sourceTrackMount?.rawTrackKey, !trackKey.isEmpty else { return nil }
            let ref = SourceTrackRef(
                work: SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: mount.rawWorkKey),
                rawTrackKey: trackKey
            )
            let resolvedRJ = mount.catalogRJ
                ?? ExternalRJPattern.firstMatch(in: node.title)
                ?? ExternalRJPattern.firstMatch(in: work.title)
            let trackMount: SourceMountIdentity
            if mount.coverURL == nil,
               let resolvedRJ,
               let fallbackCover = ExternalDLsiteArtwork.coverURL(catalogRJ: resolvedRJ) {
                trackMount = SourceMountIdentity(
                    providerID: mount.providerID,
                    instanceID: mount.instanceID,
                    rawWorkKey: mount.rawWorkKey,
                    catalogRJ: resolvedRJ,
                    sourcePageURL: mount.sourcePageURL,
                    coverURL: fallbackCover,
                    displayTitle: mount.displayTitle,
                    sourceBadge: mount.sourceBadge
                )
            } else {
                trackMount = mount
            }
            return AudioTrack.external(
                from: node,
                work: work,
                mount: trackMount,
                capabilities: provider.descriptor.capabilities,
                workTitle: work.title.isEmpty ? nil : work.title,
                sourceTrackRef: ref,
                isFromDirectoryTree: isDirectorySource
            )
        }
        guard let selectedKey = selectedNode.sourceTrackMount?.rawTrackKey,
              let startIndex = builtTracks.firstIndex(where: { $0.hash == selectedKey }) else {
            return nil
        }
        return (work, builtTracks, startIndex)
    }

    func inlineVideoEpisodes(for selectedNode: TrackNode) -> (episodes: [NeiroVideoEpisode], initialIndex: Int) {
        let videos = inlineDirectoryFiles.filter(\.isNativelyPlayableVideoFile)
        let pageURL = visibleDirectoryWork?.sourceMount?.sourcePageURL
        let queueTracks = inlineVideoAudioOnlyQueue(for: selectedNode)?.tracks ?? []
        let trackByHash = Dictionary(queueTracks.compactMap { tr -> (String, AudioTrack)? in
            guard let hash = tr.hash, !hash.isEmpty else { return nil }
            return (hash, tr)
        }, uniquingKeysWith: { first, _ in first })
        guard !videos.isEmpty else {
            return ([NeiroVideoEpisode(node: selectedNode,
                                       sourcePageURL: pageURL,
                                       resolveMedia: inlineMediaResolver(for: selectedNode),
                                       trackingTrack: selectedNode.sourceTrackMount.flatMap { trackByHash[$0.rawTrackKey] })], 0)
        }
        let episodes = videos.map { candidate in
            let tracking = candidate.sourceTrackMount.flatMap { trackByHash[$0.rawTrackKey] }
            return NeiroVideoEpisode(node: candidate,
                                     sourcePageURL: pageURL,
                                     resolveMedia: inlineMediaResolver(for: candidate),
                                     trackingTrack: tracking)
        }
        let index = videos.firstIndex(where: { $0.id == selectedNode.id }) ?? 0
        return (episodes, index)
    }

    func inlineVideoAudioOnlyQueue(for selectedNode: TrackNode) -> (work: Work, tracks: [AudioTrack], startIndex: Int)? {
        guard selectedNode.isNativelyPlayableVideoFile,
              let work = visibleDirectoryWork,
              let mount = work.sourceMount,
              let provider = registry.provider(for: mount) else {
            return nil
        }
        let videoNodes = inlineDirectoryFiles.filter(\.isNativelyPlayableVideoFile)
        let builtTracks: [AudioTrack] = videoNodes.compactMap { node in
            guard let trackKey = node.sourceTrackMount?.rawTrackKey, !trackKey.isEmpty else { return nil }
            let ref = SourceTrackRef(
                work: SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: mount.rawWorkKey),
                rawTrackKey: trackKey
            )
            let resolvedRJ = mount.catalogRJ
                ?? ExternalRJPattern.firstMatch(in: node.title)
                ?? ExternalRJPattern.firstMatch(in: work.title)
            let trackMount: SourceMountIdentity
            if mount.coverURL == nil,
               let resolvedRJ,
               let fallbackCover = ExternalDLsiteArtwork.coverURL(catalogRJ: resolvedRJ) {
                trackMount = SourceMountIdentity(
                    providerID: mount.providerID,
                    instanceID: mount.instanceID,
                    rawWorkKey: mount.rawWorkKey,
                    catalogRJ: resolvedRJ,
                    sourcePageURL: mount.sourcePageURL,
                    coverURL: fallbackCover,
                    displayTitle: mount.displayTitle,
                    sourceBadge: mount.sourceBadge
                )
            } else {
                trackMount = mount
            }
            return AudioTrack.external(
                from: node,
                work: work,
                mount: trackMount,
                capabilities: provider.descriptor.capabilities,
                workTitle: work.title.isEmpty ? nil : work.title,
                sourceTrackRef: ref,
                allowsPlayableVideo: true,
                isFromDirectoryTree: isDirectorySource
            )
        }
        guard let selectedKey = selectedNode.sourceTrackMount?.rawTrackKey,
              let startIndex = builtTracks.firstIndex(where: { $0.hash == selectedKey }) else {
            return nil
        }
        return (work, builtTracks, startIndex)
    }

    func inlineMediaResolver(for node: TrackNode) -> (@MainActor () async throws -> ResolvedExternalMedia)? {
        guard let work = visibleDirectoryWork,
              let mount = work.sourceMount else {
            return nil
        }
        return { [registry] in
            guard let provider = registry.provider(for: mount) else {
                throw ExternalSourceError.providerUnavailable
            }
            guard let key = node.sourceTrackMount?.rawTrackKey, !key.isEmpty else {
                throw ExternalSourceError.mediaNotFound
            }
            let ref = SourceTrackRef(
                work: SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: mount.rawWorkKey),
                rawTrackKey: key
            )
            return try await registry.resolveMedia(for: ref)
        }
    }

    func cancelPendingNavigation() {
        loadGeneration &+= 1
        metadataTask?.cancel()
        metadataTask = nil
        visibleEnrichDebounceTask?.cancel()
        visibleEnrichDebounceTask = nil
        isEnrichingMetadata = false
        directoryLoadGeneration &+= 1
        directoryNodesTask?.cancel()
        directoryNodesTask = nil
        directoryDurationTask?.cancel()
        directoryDurationTask = nil
        isLoadingDirectoryNodes = false
        isLoading = false
    }

    /// 详情返回时继续当前页未完成的补全，不重复加载列表或恢复另一份页面状态。
    func resumeListMetadataEnrichment() {
        let location = currentLocation(page: page)
        guard !isLoading, failure == nil, !works.isEmpty, metadataTask == nil,
              let cached = cache[location.cacheKey], cached.location == location,
              let provider = registry.provider(forProviderID: selectedProviderID) else { return }
        enrichListMetadata(cached, provider: provider, generation: loadGeneration)
    }

    func isPendingMetadataEnrichment(for work: Work) -> Bool {
        guard let key = work.sourceMount?.identityKey else { return false }
        if refreshingWorkKeys.contains(key) { return true }
        guard let provider = registry.provider(forProviderID: selectedProviderID),
              provider.requiresListMetadataEnrichment else {
            return false
        }
        guard work.externalMetadata?.hasCatalogEnrichment != true else { return false }
        if provider.supportsBatchMetadataEnrichment {
            return !attemptedRichWorkKeys.contains(key)
        }
        return work.externalMetadata == nil && !attemptedRichWorkKeys.contains(key)
    }

    func markWorkAppeared(_ work: Work) {
        guard let key = work.sourceMount?.identityKey else { return }
        appearedWorkKeys.insert(key)
        scheduleVisibleEnrichmentDebounce()
    }

    func markWorkDisappeared(_ work: Work) {
        guard let key = work.sourceMount?.identityKey else { return }
        appearedWorkKeys.remove(key)
    }

    /// 长按单张外源卡片「刷新作品」：清理 DLsite 共享缓存（含 HTML 兜底结果），并重新拉取该作品最新信息。
    func refreshWorkMetadata(for work: Work) async {
        guard let mount = work.sourceMount,
              let provider = registry.provider(forProviderID: selectedProviderID),
              mount.belongs(to: provider.descriptor) else { return }
        let generation = loadGeneration
        let key = mount.identityKey
        refreshingWorkKeys.insert(key)
        attemptedRichWorkKeys.remove(key)
        defer { refreshingWorkKeys.remove(key) }

        if let rj = mount.catalogRJ {
            await ExternalDLsiteMetadataClient.shared.invalidateCache(forKeys: [rj])
        }
        var targetCoverURLs: [URL] = []
        if let existing = coverURLs[work.id] { targetCoverURLs.append(existing) }
        if let mountCover = mount.coverURL { targetCoverURLs.append(mountCover) }
        if !targetCoverURLs.isEmpty {
            await ImageLoader.invalidateCachedImages(for: targetCoverURLs, sourceContext: .external)
        }
        await provider.invalidateDirectoryCache()
        guard generation == loadGeneration, !Task.isCancelled else { return }
        itemCoverReloadTokens[key, default: 0] &+= 1
        let location = currentLocation(page: page)
        let reference = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: mount.rawWorkKey)
        if let freshDetail = try? await provider.fetchWork(ref: reference),
           freshDetail.externalMetadata != nil {
            try? mergeListMetadata(freshDetail, reference: reference, location: location)
        } else {
            let enriched = await provider.enrichWorks([work])
            if let first = enriched.first, first.externalMetadata != nil {
                try? mergeListMetadata(first, reference: reference, location: location)
            }
        }
        guard generation == loadGeneration else { return }
        attemptedRichWorkKeys.insert(key)
    }

    func canOpen(_ work: Work) -> Bool {
        guard let mount = work.sourceMount,
              let provider = registry.provider(forProviderID: selectedProviderID) else { return false }
        return mount.belongs(to: provider.descriptor)
    }

    func recordOpenedWork(_ work: Work) {
        let key = work.sourceMount.map { "\($0.providerID)|\($0.instanceID)" } ?? selectedProviderID
        lastViewedWorkByProvider[key] = work
    }

    func clearLastViewedWork() {
        lastViewedWorkByProvider.removeValue(forKey: selectedProviderID)
    }

    // MARK: - 浏览与检索

    func submit(keyword raw: String) async {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let clearsArchiveScopes = selectedProviderID == ExternalSourceID.japaneseAsmr
            && (!trimmed.isEmpty || !selectedKeywordFilters.isEmpty)
        let preservedCategory = clearsArchiveScopes ? nil : selectedCategory
        let preservedArchiveMonth = clearsArchiveScopes ? nil : selectedArchiveMonth
        let location = PageLocation(
            providerID: selectedProviderID, keyword: trimmed, keywordFilters: selectedKeywordFilters,
            directoryPath: directoryPath,
            category: preservedCategory, entity: selectedEntity,
            sortOrder: selectedSortOrder, sortDirection: selectedSortDirection,
            sortTimeRange: selectedSortTimeRange,
            archiveMonth: preservedArchiveMonth,
            jasmrFilters: selectedProviderID == ExternalSourceID.jasmr ? selectedJasmrFilters : .defaultFilter,
            page: 1, pageSize: pageSize)
        _ = await perform(PageOperation(location: location, opensContentDirectly: false))
    }

    func loadInitialContent() async {
        let location = currentLocation(page: page)
        let cachedMatches = cache[location.cacheKey]?.location == location
        _ = await perform(PageOperation(location: location, opensContentDirectly: false), useCache: cachedMatches)
    }

    func load(page requestedPage: Int, refreshCache: Bool = false) async {
        _ = await perform(
            PageOperation(location: currentLocation(page: requestedPage), opensContentDirectly: false),
            refreshCache: refreshCache)
    }

    /// 翻页确认时在置顶前同步进入加载态，避免滚动回顶部先露出一帧旧页卡片。
    func beginPageTransition() {
        isLoading = true
        failure = nil
    }

    /// 搜索或清空时同步切入骨架加载态，防止旧列表在异步任务启动前闪烁一帧。
    func beginSearchTransition() {
        isLoading = true
        failure = nil
    }

    func refresh() async {
        await load(page: 1, refreshCache: true)
    }

    /// 仅针对当前选中外部音源执行全面刷新：保留当前页码与目录位置，清空该站点列表缓存及已缓存关联 RJ 的 DLsite 元数据缓存。
    func refreshCurrentProvider() async {
        let currentRJs = works.compactMap { $0.sourceMount?.catalogRJ }
        let cachedRJs = cache.values
            .filter { $0.location.providerID == selectedProviderID }
            .flatMap { $0.works.compactMap { $0.sourceMount?.catalogRJ } }
        let targetRJs = Array(Set(currentRJs + cachedRJs))
        if !targetRJs.isEmpty {
            await ExternalDLsiteMetadataClient.shared.invalidateCache(forKeys: targetRJs)
        }
        let targetCoverURLs = Array(coverURLs.values) + works.compactMap { $0.sourceMount?.coverURL }
        if !targetCoverURLs.isEmpty {
            await ImageLoader.invalidateCachedImages(for: targetCoverURLs, sourceContext: .external)
        }
        let nextTokenStep = (itemCoverReloadTokens.values.max() ?? 0) &+ 1
        coverReloadToken &+= nextTokenStep
        itemCoverReloadTokens.removeAll()
        _ = await perform(
            PageOperation(location: currentLocation(page: page), opensContentDirectly: false),
            refreshCache: true
        )
    }

    /// 进入目录失败时重试同一个目标；不把“重试”变成刷新仍显示着的父目录。
    @discardableResult
    func retry() async -> Work? {
        let operation = failure?.operation
            ?? PageOperation(location: currentLocation(page: page), opensContentDirectly: false)
        return await perform(operation, refreshCache: true)
    }

    func coverURL(for work: Work) -> URL? { work.sourceMount?.coverURL }

    // MARK: - 共享请求与缓存

    private func perform(_ operation: PageOperation, useCache: Bool = false,
                         refreshCache: Bool = false,
                         defersInlineDirectoryLoad: Bool = false) async -> Work? {
        metadataTask?.cancel()
        metadataTask = nil
        visibleEnrichDebounceTask?.cancel()
        visibleEnrichDebounceTask = nil
        loadGeneration &+= 1
        let generation = loadGeneration
        let location = operation.location
        if useCache, !refreshCache, !operation.opensContentDirectly,
           let cached = cache[location.cacheKey], cached.location == location,
           let provider = registry.provider(forProviderID: location.providerID) {
            failure = nil
            do {
                try validateFilters(in: location, descriptor: provider.descriptor)
                if location != currentLocation(page: page) {
                    appearedWorkKeys.removeAll()
                    attemptedRichWorkKeys.removeAll()
                    refreshingWorkKeys.removeAll()
                }
                applyLocation(location)
                let detail = try consume(cached, opensContentDirectly: false)
                isLoading = false
                if let categories = try await fetchCategoriesIfNeeded(for: location, provider: provider) {
                    guard isCurrent(generation, provider: provider) else { return nil }
                    categoryOptions[location.providerID] = try orderedAudienceCategories(categories, descriptor: provider.descriptor)
                }
                guard isCurrent(generation, provider: provider) else { return nil }
                if detail == nil {
                    enrichListMetadata(cached, provider: provider, generation: generation)
                    if !defersInlineDirectoryLoad {
                        scheduleInlineDirectoryNodesLoadIfNeeded()
                    }
                }
                return detail
            } catch {
                guard isCurrent(generation, provider: provider) else { return nil }
                isLoading = false
                failure = FailedRequest(operation: operation, cause: error)
                return nil
            }
        }
        isLoading = true
        failure = nil
        if !operation.opensContentDirectly {
            if refreshCache || location != currentLocation(page: page) {
                appearedWorkKeys.removeAll()
                attemptedRichWorkKeys.removeAll()
                refreshingWorkKeys.removeAll()
            }
            if location.cacheKey != currentLocation(page: page).cacheKey { clearResults() }
            applyLocation(location)
        }
        defer {
            if generation == loadGeneration { isLoading = false }
        }

        guard let provider = registry.provider(forProviderID: location.providerID) else {
            if !operation.opensContentDirectly { clearResults() }
            failure = FailedRequest(operation: operation, cause: ExternalSourceError.providerUnavailable)
            return nil
        }

        do {
            try validateFilters(in: location, descriptor: provider.descriptor)
            if refreshCache {
                let targetRJs = Array(Set(
                    works.compactMap { $0.sourceMount?.catalogRJ }
                    + cache.values
                        .filter { $0.location.providerID == location.providerID }
                        .flatMap { $0.works.compactMap { $0.sourceMount?.catalogRJ } }
                ))
                if !targetRJs.isEmpty {
                    await ExternalDLsiteMetadataClient.shared.invalidateCache(forKeys: targetRJs)
                }
                cache = cache.filter { $0.key.providerID != location.providerID }
                metricsPrefetchedLocationKeys = metricsPrefetchedLocationKeys.filter { $0.providerID != location.providerID }
                let providerPrefix = location.providerID + "::"
                directoryNodeCache = directoryNodeCache.filter { !$0.key.hasPrefix(providerPrefix) }
                attemptedDurationKeys = attemptedDurationKeys.filter { !$0.hasPrefix(providerPrefix) }
                directoryDurationTask?.cancel()
                directoryDurationTask = nil
                categoryOptions.removeValue(forKey: location.providerID)
                await provider.invalidateDirectoryCache()
                guard isCurrent(generation, provider: provider) else { return nil }
            }
            if useCache, !refreshCache, let cached = cache[location.cacheKey], cached.location == location {
                if let categories = try await fetchCategoriesIfNeeded(for: location, provider: provider) {
                    guard isCurrent(generation, provider: provider) else { return nil }
                    categoryOptions[location.providerID] = try orderedAudienceCategories(categories, descriptor: provider.descriptor)
                }
                guard isCurrent(generation, provider: provider) else { return nil }
                let detail = try consume(cached, opensContentDirectly: operation.opensContentDirectly)
                if detail == nil {
                    enrichListMetadata(cached, provider: provider, generation: generation)
                    if !defersInlineDirectoryLoad {
                        scheduleInlineDirectoryNodesLoadIfNeeded()
                    }
                }
                return detail
            }
            if let fetchedCategories = try await fetchCategoriesIfNeeded(for: location, provider: provider) {
                guard isCurrent(generation, provider: provider) else { return nil }
                categoryOptions[location.providerID] = try orderedAudienceCategories(fetchedCategories, descriptor: provider.descriptor)
            }
            guard isCurrent(generation, provider: provider) else { return nil }
            let response = try await provider.list(location.request)
            guard isCurrent(generation, provider: provider) else { return nil }
            let cached = try mappedPage(response, location: location, descriptor: provider.descriptor)
            if refreshCache {
                if provider.requiresListMetadataEnrichment {
                    let refreshedRJs = Array(Set(cached.works.compactMap { $0.sourceMount?.catalogRJ }))
                    if !refreshedRJs.isEmpty {
                        await ExternalDLsiteMetadataClient.shared.invalidateCache(forKeys: refreshedRJs)
                        guard isCurrent(generation, provider: provider), !Task.isCancelled else { return nil }
                    }
                }
                let postFetchCovers = cached.works.compactMap { $0.sourceMount?.coverURL }
                if !postFetchCovers.isEmpty {
                    await ImageLoader.invalidateCachedImages(for: postFetchCovers, sourceContext: .external)
                    guard isCurrent(generation, provider: provider), !Task.isCancelled else { return nil }
                }
            }
            let detail = try consume(cached, opensContentDirectly: operation.opensContentDirectly)
            cache[location.cacheKey] = cached
            if detail == nil {
                enrichListMetadata(cached, provider: provider, generation: generation)
                if !defersInlineDirectoryLoad {
                    scheduleInlineDirectoryNodesLoadIfNeeded()
                }
            }
            return detail
        } catch {
            guard isCurrent(generation, provider: provider) else { return nil }
            if !operation.opensContentDirectly { clearResults() }
            failure = FailedRequest(operation: operation, cause: error)
            return nil
        }
    }

    private func fetchCategoriesIfNeeded(
        for location: PageLocation,
        provider: any ExternalSourceProvider
    ) async throws -> [SourceEntityRef]? {
        guard location.providerID == ExternalSourceID.asmr18Fans,
              categoryOptions[location.providerID] == nil else {
            return nil
        }
        return try await provider.fetchCategories()
    }

    private func validateFilters(in location: PageLocation, descriptor: ExternalSourceDescriptor) throws {
        let isHentaiAsmr = descriptor.providerID == ExternalSourceID.hentaiAsmrProvider
        let isAsmrHentai = descriptor.providerID == ExternalSourceID.asmrHentaiProvider
        let isJapaneseAsmr = descriptor.providerID == ExternalSourceID.japaneseAsmrProvider
        let isJasmr = descriptor.providerID == ExternalSourceID.jasmrProvider
        let hentaiAllowed: Set<ExternalSourceSortOrder> = [.latest, .longest, .mostViewed, .random]
        let asmrHentaiAllowed: Set<ExternalSourceSortOrder> = [.latest, .latestRelease, .latestUpload]
        let japaneseAllowed: Set<ExternalSourceSortOrder> = [
            .latest, .latestRelease, .oldestRelease, .titleAsc, .titleDesc, .mostViewed, .mostCommented
        ]
        let jasmrAllowed: Set<ExternalSourceSortOrder> = [.latest, .mostViewed, .topRated, .relevance]
        let sortAllowed = (isJasmr ? jasmrAllowed.contains(location.sortOrder) : location.sortOrder == .latest)
            || (!isJasmr && descriptor.identityKey == ExternalSourceID.asmr18Fans)
            || (isHentaiAsmr && hentaiAllowed.contains(location.sortOrder))
            || (isAsmrHentai && asmrHentaiAllowed.contains(location.sortOrder))
            || (isJapaneseAsmr && japaneseAllowed.contains(location.sortOrder))
        guard sortAllowed else {
            throw ExternalSourceError.unsupportedFilter
        }
        if isJasmr {
            let filters = location.jasmrFilters
            guard filters.includeAllAges || filters.includeR15 || filters.includeR18 else {
                throw ExternalSourceError.unsupportedFilter
            }
            if filters.maxDurationMinutes < ExternalJasmrFilterOptions.unlimitedMaxDurationMinutes,
               filters.minDurationMinutes > filters.maxDurationMinutes {
                throw ExternalSourceError.unsupportedFilter
            }
        }
        if location.sortTimeRange != .all {
            guard isJapaneseAsmr,
                  location.archiveMonth == nil,
                  JapaneseAsmrSourceProvider.supportedTimeRanges(for: location.sortOrder)
                      .contains(location.sortTimeRange) else {
                throw ExternalSourceError.unsupportedFilter
            }
        }
        if location.archiveMonth != nil {
            guard isJapaneseAsmr, location.category == nil else {
                throw ExternalSourceError.unsupportedFilter
            }
        }
        if let category = location.category {
            guard category.descriptor == descriptor, category.taxonomy == .category, category.termID > 0 else {
                throw ExternalSourceError.malformedResponse(endpoint: "list", field: "category source identity")
            }
        }
        if let entity = location.entity {
            guard entity.descriptor == descriptor, entity.taxonomy == .cv || entity.taxonomy == .circle,
                  entity.termID > 0 else {
                throw ExternalSourceError.malformedResponse(endpoint: "list", field: "entity source identity")
            }
        }
    }

    private func orderedAudienceCategories(_ categories: [SourceEntityRef],
                                          descriptor: ExternalSourceDescriptor) throws -> [SourceEntityRef] {
        guard categories.allSatisfy({ $0.descriptor == descriptor && $0.taxonomy == .category && $0.termID > 0 }),
              Set(categories.map(\.id)).count == categories.count else {
            throw ExternalSourceError.malformedResponse(endpoint: "categories", field: "source identity")
        }
        return try Audience.allCases.map { audience in
            let slug = audience.rawValue
            let matches = categories.filter { $0.slug == slug }
            guard matches.count == 1, let category = matches.first else {
                throw ExternalSourceError.malformedResponse(endpoint: "categories", field: slug)
            }
            return category
        }
    }

    private func enrichListMetadata(_ cached: CachedPage, provider: any ExternalSourceProvider,
                                    generation: UInt64) {
        guard provider.requiresListMetadataEnrichment else { return }
        let isBatchEnriched = provider.supportsBatchMetadataEnrichment
        let pendingWorks = cached.works.filter { work in
            guard let key = work.sourceMount?.identityKey else { return false }
            if attemptedRichWorkKeys.contains(key) { return false }
            if isBatchEnriched {
                return work.externalMetadata?.hasCatalogEnrichment != true
            }
            return work.externalMetadata == nil
        }
        guard !pendingWorks.isEmpty else { return }
        let location = cached.location

        if isBatchEnriched {
            startBatchEnrichment(location: location, provider: provider, generation: generation)
            return
        }

        let references = pendingWorks.compactMap { work -> SourceWorkRef? in
            guard let mount = work.sourceMount else { return nil }
            return SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: mount.rawWorkKey)
        }
        let fetch: @Sendable (SourceWorkRef) async -> MetadataFetch = { reference in
            do {
                try Task.checkCancellation()
                let work = try await provider.fetchWork(ref: reference)
                return MetadataFetch(reference: reference, result: .success(work))
            } catch { return MetadataFetch(reference: reference, result: .failure(error)) }
        }
        metadataTask = Task { [weak self] in
            defer {
                if let self, generation == self.loadGeneration { self.metadataTask = nil }
            }
            guard self?.isCurrent(generation, provider: provider) == true else { return }
            await withTaskGroup(of: MetadataFetch.self) { group in
                var iterator = references.makeIterator()
                for _ in 0..<Self.metadataConcurrency {
                    if let reference = iterator.next() { group.addTask { await fetch(reference) } }
                }
                for await response in group {
                    guard let self, self.isCurrent(generation, provider: provider),
                          self.currentLocation(page: self.page) == location else {
                        group.cancelAll()
                        return
                    }
                    do {
                        try self.mergeListMetadata(response.result.get(), reference: response.reference, location: location)
                    } catch {
                        let failure = error as NSError
                        Self.metadataLogger.error("补全外源元数据失败 \(response.reference.identityKey, privacy: .public)：\(failure.domain, privacy: .public):\(failure.code) \(failure.localizedDescription, privacy: .public)")
                    }
                    self.attemptedRichWorkKeys.insert(response.reference.identityKey)
                    if let reference = iterator.next() { group.addTask { await fetch(reference) } }
                }
            }
        }
    }

    private func scheduleVisibleEnrichmentDebounce() {
        guard !isLoading, metadataTask == nil,
              let provider = registry.provider(forProviderID: selectedProviderID),
              provider.requiresListMetadataEnrichment,
              provider.supportsBatchMetadataEnrichment else {
            return
        }
        let location = currentLocation(page: page)
        let generation = loadGeneration
        visibleEnrichDebounceTask?.cancel()
        visibleEnrichDebounceTask = Task { [weak self] in
            // 放宽滚屏停留防抖至 380ms，避免百条大页快速滑动途中给一闪而过的卡片发请求。
            try? await Task.sleep(for: .milliseconds(380))
            guard let self, !Task.isCancelled,
                  self.isCurrent(generation, provider: provider),
                  self.currentLocation(page: self.page) == location,
                  self.metadataTask == nil else {
                return
            }
            let currentWorks = self.cache[location.cacheKey]?.works ?? self.works
            let hasVisibleTargets = currentWorks.contains { work in
                guard let key = work.sourceMount?.identityKey else { return false }
                return self.appearedWorkKeys.contains(key)
                    && !self.attemptedRichWorkKeys.contains(key)
                    && work.externalMetadata?.hasCatalogEnrichment != true
            }
            guard hasVisibleTargets else { return }
            self.startBatchEnrichment(location: location, provider: provider, generation: generation)
        }
    }

    private func startBatchEnrichment(location: PageLocation,
                                      provider: any ExternalSourceProvider, generation: UInt64) {
        isEnrichingMetadata = true
        metadataTask = Task { [weak self] in
            defer {
                if let self, generation == self.loadGeneration {
                    self.metadataTask = nil
                    self.isEnrichingMetadata = false
                    self.scheduleVisibleEnrichmentDebounce()
                }
            }
            guard let self, self.isCurrent(generation, provider: provider),
                  self.currentLocation(page: self.page) == location else { return }

            // 阶段一：整页最多 1~2 次批量请求先补齐价格、销量、评分与评论数（最多 100 条/批）。
            if !self.metricsPrefetchedLocationKeys.contains(location.cacheKey) {
                let pageWorks = (self.cache[location.cacheKey]?.works ?? self.works).filter { work in
                    guard let key = work.sourceMount?.identityKey else { return false }
                    return !self.attemptedRichWorkKeys.contains(key)
                        && work.externalMetadata?.hasCatalogEnrichment != true
                }
                if !pageWorks.isEmpty {
                    let metricsBatch = await provider.enrichCatalogBatchMetrics(pageWorks)
                    guard self.isCurrent(generation, provider: provider),
                          self.currentLocation(page: self.page) == location else { return }
                    for detail in metricsBatch where detail.externalMetadata != nil {
                        guard let mount = detail.sourceMount else { continue }
                        let reference = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: mount.rawWorkKey)
                        try? self.mergeListMetadata(detail, reference: reference, location: location)
                    }
                    self.metricsPrefetchedLocationKeys.insert(location.cacheKey)
                }
            }

            // 阶段二：按 6 张卡片一小批补齐当前屏幕可见项的标签与声优，每批前重算视野以淘汰已滑走的卡片。
            let maxCooldownRetries = 2
            var cooldownRetries = 0
            while !Task.isCancelled {
                guard self.isCurrent(generation, provider: provider),
                      self.currentLocation(page: self.page) == location else { return }
                let currentWorks = self.cache[location.cacheKey]?.works ?? self.works
                let allPending = currentWorks.filter { work in
                    guard let key = work.sourceMount?.identityKey else { return false }
                    return !self.attemptedRichWorkKeys.contains(key)
                        && work.externalMetadata?.hasCatalogEnrichment != true
                }
                let visiblePending: [Work]
                if self.appearedWorkKeys.isEmpty {
                    visiblePending = Array(allPending.prefix(4))
                } else {
                    visiblePending = allPending.filter { work in
                        guard let key = work.sourceMount?.identityKey else { return false }
                        return self.appearedWorkKeys.contains(key)
                    }
                }
                let stepTargets = Array(visiblePending.prefix(Self.visibleEnrichChunkSize))
                guard !stepTargets.isEmpty else { return }

                let targetKeys = Set(stepTargets.compactMap { $0.sourceMount?.identityKey })
                self.isEnrichingMetadata = true
                let enriched = await provider.enrichWorks(stepTargets)
                guard self.isCurrent(generation, provider: provider),
                      self.currentLocation(page: self.page) == location else { return }
                for detail in enriched where detail.externalMetadata != nil {
                    guard let mount = detail.sourceMount else { continue }
                    let reference = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: mount.rawWorkKey)
                    try? self.mergeListMetadata(detail, reference: reference, location: location)
                }
                let cooldown = await ExternalDLsiteMetadataClient.shared.cooldownRemainingSeconds()
                let updatedWorks = self.cache[location.cacheKey]?.works ?? self.works
                let remainingTargets = updatedWorks.filter { work in
                    guard let key = work.sourceMount?.identityKey else { return false }
                    return targetKeys.contains(key) && work.externalMetadata?.hasCatalogEnrichment != true
                }
                if remainingTargets.isEmpty {
                    targetKeys.forEach { self.attemptedRichWorkKeys.insert($0) }
                    cooldownRetries = 0
                    continue
                }
                guard cooldownRetries < maxCooldownRetries, let cooldownSeconds = cooldown else {
                    // DLsite 正常无返回值时不永久锁死在骨架态，允许渲染源站原有信息或长按手动再刷新。
                    targetKeys.forEach { self.attemptedRichWorkKeys.insert($0) }
                    return
                }
                cooldownRetries += 1
                self.isEnrichingMetadata = false
                let delaySeconds = min(max(cooldownSeconds, 1) + 1, 95)
                try? await Task.sleep(for: .seconds(delaySeconds))
                guard !Task.isCancelled else { return }
            }
        }
    }

    private func mergeListMetadata(_ detail: Work, reference: SourceWorkRef, location: PageLocation) throws {
        guard let mount = detail.sourceMount, mount.belongs(to: reference.descriptor),
              mount.identityKey == reference.identityKey, detail.externalMetadata != nil,
              let index = works.firstIndex(where: { $0.sourceMount?.identityKey == reference.identityKey }),
              let cached = cache[location.cacheKey], cached.location == location,
              let cachedIndex = cached.works.firstIndex(where: { $0.sourceMount?.identityKey == reference.identityKey }) else {
            throw ExternalSourceError.malformedResponse(endpoint: "list metadata", field: "source identity/metadata")
        }
        guard let stamped = registry.stampLocalID(detail, mount: mount),
              stamped.id == works[index].id, stamped.id == cached.works[cachedIndex].id else {
            throw ExternalSourceError.identityAllocationFailed
        }
        var cachedWorks = cached.works
        cachedWorks[cachedIndex] = stamped
        var covers = cached.coverURLs
        covers[stamped.id] = coverURL(for: stamped)
        cache[location.cacheKey] = CachedPage(location: location, works: cachedWorks,
            currentDirectoryWork: cached.currentDirectoryWork, coverURLs: covers, pagination: cached.pagination)
        works[index] = stamped
        coverURLs[stamped.id] = coverURL(for: stamped)
    }

    private func mappedPage(_ response: ExternalSourcePage<Work>, location: PageLocation,
                            descriptor: ExternalSourceDescriptor) throws -> CachedPage {
        guard response.pagination.isValid, response.page >= 1, response.pageSize > 0,
              response.items.allSatisfy({ $0.sourceMount?.belongs(to: descriptor) == true }) else {
            throw ExternalSourceError.invalidResponse
        }
        guard let stamped = registry.stampLocalIDs(response.items, mountFor: { $0.sourceMount }) else {
            throw ExternalSourceError.identityAllocationFailed
        }
        let directoryWork: Work?
        if let candidate = response.currentDirectoryWork {
            guard let mount = candidate.sourceMount, mount.belongs(to: descriptor) else {
                throw ExternalSourceError.invalidResponse
            }
            guard let stampedDirectory = registry.stampLocalID(candidate, mount: mount) else {
                throw ExternalSourceError.identityAllocationFailed
            }
            directoryWork = stampedDirectory
        } else {
            directoryWork = nil
        }
        var covers = makeCoverURLs(for: stamped)
        if let directoryWork, let cover = coverURL(for: directoryWork) { covers[directoryWork.id] = cover }
        let resolvedLocation = PageLocation(providerID: location.providerID, keyword: location.keyword,
                                            keywordFilters: location.keywordFilters,
                                            directoryPath: location.directoryPath,
                                            category: location.category, entity: location.entity,
                                            sortOrder: location.sortOrder, sortDirection: location.sortDirection,
                                            sortTimeRange: location.sortTimeRange,
                                            archiveMonth: location.archiveMonth,
                                            jasmrFilters: location.jasmrFilters,
                                            page: response.page, pageSize: response.pageSize)
        return CachedPage(location: resolvedLocation, works: stamped, currentDirectoryWork: directoryWork,
                          coverURLs: covers, pagination: response.pagination)
    }

    private func consume(_ cached: CachedPage, opensContentDirectly: Bool) throws -> Work? {
        if opensContentDirectly, let work = cached.currentDirectoryWork {
            guard let rawKey = work.sourceMount?.rawWorkKey,
                  let directory = cached.location.directoryPath.last,
                  ExternalSourceIdentity.keyComponent(rawKey) == ExternalSourceIdentity.keyComponent(directory) else {
                throw ExternalSourceError.invalidResponse
            }
            return work
        }
        apply(cached)
        return nil
    }

    private func isCurrent(_ generation: UInt64, provider: any ExternalSourceProvider) -> Bool {
        generation == loadGeneration && !Task.isCancelled && settings.isEnabled
            && registry.provider(forProviderID: selectedProviderID)?.descriptor == provider.descriptor
    }

    private func apply(_ cached: CachedPage) {
        let previousWorkIdentity = currentDirectoryWork?.sourceMount?.identityKey
        applyLocation(cached.location)
        sourceLocations[cached.location.providerID] = cached.location
        failure = nil
        hasLoaded = true
        works = cached.works
        currentDirectoryWork = cached.currentDirectoryWork
        coverURLs = cached.coverURLs
        pagination = cached.pagination
        if visibleDirectoryWork == nil {
            directoryNodes = []
            directoryNodesError = nil
            hasLoadedDirectoryNodes = false
            directoryDurationTask?.cancel()
            directoryDurationTask = nil
            isLoadingDirectoryNodes = false
        } else if let work = visibleDirectoryWork, let mount = work.sourceMount {
            let cacheKey = selectedProviderID + "::" + ExternalSourceIdentity.keyComponent(mount.rawWorkKey)
            if mount.identityKey != previousWorkIdentity {
                directoryDurationTask?.cancel()
                directoryDurationTask = nil
                directoryNodesError = nil
                if let cachedNodes = directoryNodeCache[cacheKey] {
                    directoryNodes = cachedNodes
                    hasLoadedDirectoryNodes = true
                    isLoadingDirectoryNodes = false
                } else {
                    directoryNodes = []
                    hasLoadedDirectoryNodes = false
                    isLoadingDirectoryNodes = true
                }
            }
        }
    }

    /// 懒探测当前可见分页内的音视频时长并回写节点缓存，不阻塞列表首屏展示或播放起播。
    func enrichVisibleDirectoryDurationsIfNeeded(for visibleNodes: [TrackNode]) async {
        guard isDirectorySource,
              !isLoadingDirectoryNodes,
              let work = visibleDirectoryWork,
              let mount = work.sourceMount,
              let provider = registry.provider(for: mount) else {
            return
        }
        let cacheKey = selectedProviderID + "::" + ExternalSourceIdentity.keyComponent(mount.rawWorkKey)
        let pending = visibleNodes.filter { node in
            guard !node.isFolder,
                  node.isAudio || node.fileExtension == "m3u8",
                  (node.duration ?? 0) <= 0,
                  ExternalAudioDurationParser.supportsExtension(node.fileExtension),
                  let rawKey = node.sourceTrackMount?.rawTrackKey,
                  !rawKey.isEmpty else {
                return false
            }
            let attemptKey = "\(cacheKey)::\(ExternalSourceIdentity.keyComponent(rawKey))"
            return !attemptedDurationKeys.contains(attemptKey)
        }
        guard !pending.isEmpty else { return }

        directoryDurationTask?.cancel()
        let expectedGeneration = directoryLoadGeneration
        let expectedIdentity = mount.identityKey
        let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: mount.rawWorkKey)
        let task = Task<[TrackNode], Never> { [provider] in
            await provider.enrichTracks(pending, ref: ref)
        }
        directoryDurationTask = task
        let enriched = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard !Task.isCancelled,
              directoryLoadGeneration == expectedGeneration,
              visibleDirectoryWork?.sourceMount?.identityKey == expectedIdentity else {
            return
        }
        for node in pending {
            if let rawKey = node.sourceTrackMount?.rawTrackKey {
                attemptedDurationKeys.insert("\(cacheKey)::\(ExternalSourceIdentity.keyComponent(rawKey))")
            }
        }
        var durationsByTrackKey: [String: Double] = [:]
        for node in enriched {
            if let rawKey = node.sourceTrackMount?.rawTrackKey,
               let duration = node.duration, duration > 0 {
                durationsByTrackKey[ExternalSourceIdentity.keyComponent(rawKey)] = duration
            }
        }
        guard !durationsByTrackKey.isEmpty else { return }
        let updatedNodes: [TrackNode] = directoryNodes.map { node in
            guard let rawKey = node.sourceTrackMount?.rawTrackKey,
                  let duration = durationsByTrackKey[ExternalSourceIdentity.keyComponent(rawKey)],
                  (node.duration ?? 0) <= 0,
                  let patched = try? TrackNode(
                      type: node.type,
                      title: node.title,
                      hash: node.hash,
                      work: node.work,
                      workTitle: node.workTitle,
                      mediaStreamUrl: node.mediaStreamUrl,
                      mediaDownloadUrl: node.mediaDownloadUrl,
                      size: node.size,
                      duration: duration,
                      children: node.children,
                      sourceTrackMount: node.sourceTrackMount,
                      sourceModifiedAt: node.sourceModifiedAt,
                      formatHint: node.formatHint
                  ) else {
                return node
            }
            return patched
        }
        directoryNodes = updatedNodes
        directoryNodeCache[cacheKey] = updatedNodes
    }

    private func scheduleInlineDirectoryNodesLoadIfNeeded() {
        directoryNodesTask?.cancel()
        directoryNodesTask = nil
        guard visibleDirectoryWork != nil else { return }
        directoryNodesTask = Task { [weak self] in
            await self?.loadInlineDirectoryNodes(forceRefresh: false)
        }
    }

    private func loadInlineDirectoryNodes(forceRefresh: Bool) async {
        guard let work = visibleDirectoryWork,
              let mount = work.sourceMount,
              let provider = registry.provider(for: mount) else {
            directoryNodes = []
            directoryNodesError = nil
            hasLoadedDirectoryNodes = false
            isLoadingDirectoryNodes = false
            return
        }
        let cacheKey = selectedProviderID + "::" + ExternalSourceIdentity.keyComponent(mount.rawWorkKey)
        if forceRefresh {
            let attemptPrefix = cacheKey + "::"
            attemptedDurationKeys = attemptedDurationKeys.filter { !$0.hasPrefix(attemptPrefix) }
            directoryDurationTask?.cancel()
            directoryDurationTask = nil
        } else if let cachedNodes = directoryNodeCache[cacheKey] {
            directoryNodes = cachedNodes
            directoryNodesError = nil
            hasLoadedDirectoryNodes = true
            isLoadingDirectoryNodes = false
            reconcileLoadedTracksPresence(nodes: cachedNodes, mount: mount)
            return
        }
        directoryLoadGeneration &+= 1
        let expectedGeneration = directoryLoadGeneration
        let expectedIdentity = mount.identityKey
        directoryNodes = []
        directoryNodesError = nil
        hasLoadedDirectoryNodes = false
        isLoadingDirectoryNodes = true
        defer {
            if directoryLoadGeneration == expectedGeneration {
                isLoadingDirectoryNodes = false
            }
        }
        do {
            let ref = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: mount.rawWorkKey)
            let fetched = try await provider.fetchTracks(ref: ref)
            guard !Task.isCancelled,
                  directoryLoadGeneration == expectedGeneration,
                  visibleDirectoryWork?.sourceMount?.identityKey == expectedIdentity else {
                return
            }
            directoryNodeCache[cacheKey] = fetched
            directoryNodes = fetched
            directoryNodesError = nil
            hasLoadedDirectoryNodes = true
            reconcileLoadedTracksPresence(nodes: fetched, mount: mount)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled,
                  directoryLoadGeneration == expectedGeneration,
                  visibleDirectoryWork?.sourceMount?.identityKey == expectedIdentity else {
                return
            }
            directoryNodes = []
            hasLoadedDirectoryNodes = false
            directoryNodesError = NetworkErrorText.message(for: error, fallback: "加载失败")
        }
    }

    /// 目录请求成功后，若当前目录内存在先前被误判“原站已移除”的曲目，自动撤销过期移除标记。
    private func reconcileLoadedTracksPresence(nodes: [TrackNode], mount: SourceMountIdentity) {
        let store = ExternalPersonalLibraryStore.shared
        for node in nodes {
            guard let rawTrackKey = node.sourceTrackMount?.rawTrackKey else { continue }
            let key = store.trackIdentityKey(
                scope: .external,
                providerID: mount.providerID,
                instanceID: mount.instanceID,
                rawWorkKey: mount.rawWorkKey,
                rawTrackKey: rawTrackKey
            )
            store.clearFileTreeTrackRemoved(scope: .external, trackIdentityKey: key)
        }
    }

    private func applyLocation(_ location: PageLocation) {
        selectedProviderID = location.providerID
        keyword = location.keyword
        selectedKeywordFilters = location.keywordFilters
        directoryPath = location.directoryPath
        selectedCategory = location.category
        selectedEntity = location.entity
        selectedSortOrder = location.sortOrder
        selectedSortDirection = location.sortDirection
        selectedSortTimeRange = location.sortTimeRange
        selectedArchiveMonth = location.archiveMonth
        selectedJasmrFilters = location.jasmrFilters
        page = location.page
        pageSize = location.pageSize
    }

    private func currentLocation(page: Int) -> PageLocation {
        PageLocation(providerID: selectedProviderID, keyword: keyword,
                     keywordFilters: selectedKeywordFilters, directoryPath: directoryPath,
                     category: selectedCategory, entity: selectedEntity,
                     sortOrder: selectedSortOrder, sortDirection: selectedSortDirection,
                     sortTimeRange: selectedSortTimeRange,
                     archiveMonth: selectedArchiveMonth,
                     jasmrFilters: selectedProviderID == ExternalSourceID.jasmr ? selectedJasmrFilters : .defaultFilter,
                     page: max(1, page), pageSize: max(1, pageSize))
    }

    static func directoryHierarchy(for rawWorkKey: String) -> [String] {
        let components = AListPaths.components(rawWorkKey)
        return components.indices.map { components.prefix($0 + 1).joined(separator: "/") }
    }

    private func clearResults() {
        isEnrichingMetadata = false
        works = []
        currentDirectoryWork = nil
        directoryNodes = []
        directoryNodesError = nil
        hasLoadedDirectoryNodes = false
        isLoadingDirectoryNodes = false
        coverURLs = [:]
        pagination = .itemCount(0)
    }

    private func makeCoverURLs(for works: [Work]) -> [Int: URL] {
        var urls: [Int: URL] = [:]
        for work in works {
            if let url = coverURL(for: work) { urls[work.id] = url }
        }
        return urls
    }

    /// 错误正文是拼好的 `String`，必须回到语言表的 `%@：%@` 模式组装；
    /// `ExternalSourceError` 的单句文案保留中文原文，在这里查表解析。
    private func message(for failure: Error, providerID: String) -> String {
        String(format: NeiroLocalization.string("%@：%@"),
               ExternalSourceID.displayName(for: providerID),
               NetworkErrorText.message(for: failure, fallback: "操作失败，请稍后重试"))
    }
}
