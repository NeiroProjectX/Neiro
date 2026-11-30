import Foundation
import SwiftUI
import Observation
import OSLog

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
    private(set) var selectedCategory: SourceEntityRef?
    private(set) var selectedEntity: SourceEntityRef?
    private(set) var selectedSortOrder: ExternalSourceSortOrder = .latest
    /// 每项都是实际路径前缀；从搜索进入深层目录时也包含全部祖先。
    private(set) var directoryPath: [String] = []
    private(set) var hasLoaded = false

    static let defaultPageSize = 20

    var totalPages: Int { pagination.totalPages(pageSize: pageSize) }
    var allowsPageSizeSelection: Bool { pagination.allowsPageSizeSelection }
    var isBrowsing: Bool { keyword.isEmpty }
    var showsAudienceFilter: Bool { selectedProviderID == ExternalSourceID.asmr18Fans }
    var audienceCategories: [SourceEntityRef] { categoryOptions[selectedProviderID] ?? [] }
    var canGoUp: Bool { isBrowsing && !directoryPath.isEmpty }
    var currentDirectoryName: String? { directoryPath.last.map { AListPaths.lastComponent($0) } }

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
        return failure?.operation.location.keyword.isEmpty == false ? "搜索失败" : "加载失败"
    }

    var errorSourcePageURL: URL? { failure?.accessRestriction?.sourcePageURL }
    var browserVerificationURL: URL? { failure?.browserVerificationURL }

    private let registry: ExternalSourceRegistry
    private let settings: ExternalSourcesSettings
    private var loadGeneration: UInt64 = 0
    private var cache: [CacheKey: CachedPage] = [:]
    private var sourceLocations: [String: PageLocation] = [:]
    private var categoryOptions: [String: [SourceEntityRef]] = [:]
    private var failure: FailedRequest?
    @ObservationIgnored private(set) var metadataTask: Task<Void, Never>?
    private static let metadataLogger = Logger(subsystem: "Neiro", category: "ExternalListMetadata")
    private static let metadataConcurrency = 3

    private struct MetadataFetch: Sendable {
        let reference: SourceWorkRef
        let result: Result<Work, Error>
    }

    private struct CacheKey: Hashable {
        let providerID: String
        let keyword: String
        let directory: String
        let categoryID: String?
        let entityID: String?
        let sortOrder: ExternalSourceSortOrder
    }

    private struct PageLocation: Equatable {
        let providerID: String
        let keyword: String
        let directoryPath: [String]
        let category: SourceEntityRef?
        let entity: SourceEntityRef?
        let sortOrder: ExternalSourceSortOrder
        let page: Int
        let pageSize: Int

        var cacheKey: CacheKey {
            CacheKey(providerID: providerID,
                     keyword: ExternalSourceIdentity.keyComponent(keyword),
                     directory: ExternalSourceIdentity.keyComponent(directoryPath.last ?? ""),
                     categoryID: category?.id, entityID: entity?.id, sortOrder: sortOrder)
        }

        var request: ExternalSourceListRequest {
            ExternalSourceListRequest(keyword: keyword, directory: directoryPath.last,
                                      category: category, entity: entity, sortOrder: sortOrder,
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
        selectedProviderID = initialEntity?.descriptor.identityKey ?? initialProviderID ?? settings.selectedProviderID
        selectedEntity = initialEntity
    }

    // MARK: - 来源与目录导航

    func selectProvider(_ providerID: String, keyword raw: String? = nil) async {
        guard ExternalSourceID.allProviderIDs.contains(providerID),
              providerID != selectedProviderID else { return }
        let query = (raw ?? keyword).trimmingCharacters(in: .whitespacesAndNewlines)
        settings.setSelectedProviderID(providerID)
        // 搜索词属于当前输入；只在无搜索词时恢复各站自己的浏览位置。
        let saved = sourceLocations[providerID]
        let location: PageLocation
        if query.isEmpty, providerID != ExternalSourceID.asmr18Fans,
           let saved, saved.keyword.isEmpty, saved.category == nil, saved.entity == nil {
            location = saved
        } else {
            location = PageLocation(providerID: providerID, keyword: query, directoryPath: [],
                                    category: nil, entity: nil, sortOrder: .latest,
                                    page: 1, pageSize: pageSize)
        }
        _ = await perform(PageOperation(location: location, opensContentDirectly: false), useCache: query.isEmpty)
    }

    func selectCategory(_ category: SourceEntityRef?, keyword raw: String) async {
        await selectBrowseSection(category: category, sortOrder: .latest, keyword: raw)
    }

    func selectSortOrder(_ sortOrder: ExternalSourceSortOrder, keyword raw: String) async {
        await selectBrowseSection(category: nil, sortOrder: sortOrder, keyword: raw)
    }

    /// 受众分类与原站榜单是互斥入口；关键词与作者反查继续保留。
    private func selectBrowseSection(category: SourceEntityRef?, sortOrder: ExternalSourceSortOrder,
                                     keyword raw: String) async {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let location = PageLocation(providerID: selectedProviderID, keyword: query, directoryPath: [],
                                    category: category, entity: selectedEntity, sortOrder: sortOrder,
                                    page: 1, pageSize: pageSize)
        _ = await perform(PageOperation(location: location, opensContentDirectly: false), useCache: true)
    }

    /// 详情反查与清除筛选共用列表入口；换来源时受众条件不跨站传递。
    func selectEntity(_ entity: SourceEntityRef?, keyword raw: String) async {
        let providerID = entity?.descriptor.identityKey ?? selectedProviderID
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let location = PageLocation(providerID: providerID, keyword: query, directoryPath: [],
                                    category: providerID == selectedProviderID ? selectedCategory : nil, entity: entity,
                                    sortOrder: providerID == selectedProviderID ? selectedSortOrder : .latest,
                                    page: 1, pageSize: pageSize)
        settings.setSelectedProviderID(providerID)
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
                                    category: nil, entity: nil, sortOrder: .latest,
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

    /// 面包屑按真实前缀返回，不依赖用户此前是否访问过这个祖先目录。
    func goToDirectory(_ rawWorkKey: String) async {
        let location = PageLocation(providerID: selectedProviderID, keyword: "",
                                    directoryPath: Self.directoryHierarchy(for: rawWorkKey),
                                    category: nil, entity: nil, sortOrder: .latest,
                                    page: 1, pageSize: pageSize)
        _ = await perform(PageOperation(location: location, opensContentDirectly: false), useCache: true)
    }

    func cancelPendingNavigation() {
        loadGeneration &+= 1
        metadataTask?.cancel()
        metadataTask = nil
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

    func canOpen(_ work: Work) -> Bool {
        guard let mount = work.sourceMount,
              let provider = registry.provider(forProviderID: selectedProviderID) else { return false }
        return mount.belongs(to: provider.descriptor)
    }

    // MARK: - 浏览与检索

    func submit(keyword raw: String) async {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let location = PageLocation(
            providerID: selectedProviderID, keyword: trimmed, directoryPath: directoryPath,
            category: selectedCategory, entity: selectedEntity, sortOrder: selectedSortOrder,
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

    func refresh() async {
        await load(page: 1, refreshCache: true)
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
                         refreshCache: Bool = false) async -> Work? {
        metadataTask?.cancel()
        metadataTask = nil
        loadGeneration &+= 1
        let generation = loadGeneration
        let location = operation.location
        isLoading = true
        failure = nil
        if !operation.opensContentDirectly {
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
                cache = cache.filter { $0.key.providerID != location.providerID }
                categoryOptions.removeValue(forKey: location.providerID)
                await provider.invalidateDirectoryCache()
                guard isCurrent(generation, provider: provider) else { return nil }
            }
            if location.providerID == ExternalSourceID.asmr18Fans, categoryOptions[location.providerID] == nil {
                let categories = try await provider.fetchCategories()
                guard isCurrent(generation, provider: provider) else { return nil }
                categoryOptions[location.providerID] = try orderedAudienceCategories(categories, descriptor: provider.descriptor)
            }
            if useCache, !refreshCache, let cached = cache[location.cacheKey], cached.location == location {
                guard isCurrent(generation, provider: provider) else { return nil }
                let detail = try consume(cached, opensContentDirectly: operation.opensContentDirectly)
                if detail == nil { enrichListMetadata(cached, provider: provider, generation: generation) }
                return detail
            }
            let response = try await provider.list(location.request)
            guard isCurrent(generation, provider: provider) else { return nil }
            let cached = try mappedPage(response, location: location, descriptor: provider.descriptor)
            let detail = try consume(cached, opensContentDirectly: operation.opensContentDirectly)
            cache[location.cacheKey] = cached
            if detail == nil { enrichListMetadata(cached, provider: provider, generation: generation) }
            return detail
        } catch {
            guard isCurrent(generation, provider: provider) else { return nil }
            if !operation.opensContentDirectly { clearResults() }
            failure = FailedRequest(operation: operation, cause: error)
            return nil
        }
    }

    private func validateFilters(in location: PageLocation, descriptor: ExternalSourceDescriptor) throws {
        guard location.sortOrder == .latest || descriptor.identityKey == ExternalSourceID.asmr18Fans else {
            throw ExternalSourceError.unsupportedFilter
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
        let references = cached.works.compactMap { work -> SourceWorkRef? in
            guard work.externalMetadata == nil, let mount = work.sourceMount else { return nil }
            return SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: mount.rawWorkKey)
        }
        guard !references.isEmpty else { return }
        let location = cached.location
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
                    if let reference = iterator.next() { group.addTask { await fetch(reference) } }
                }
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
                                            directoryPath: location.directoryPath,
                                            category: location.category, entity: location.entity,
                                            sortOrder: location.sortOrder,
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
        applyLocation(cached.location)
        sourceLocations[cached.location.providerID] = cached.location
        failure = nil
        hasLoaded = true
        works = cached.works
        currentDirectoryWork = cached.currentDirectoryWork
        coverURLs = cached.coverURLs
        pagination = cached.pagination
    }

    private func applyLocation(_ location: PageLocation) {
        selectedProviderID = location.providerID
        keyword = location.keyword
        directoryPath = location.directoryPath
        selectedCategory = location.category
        selectedEntity = location.entity
        selectedSortOrder = location.sortOrder
        page = location.page
        pageSize = location.pageSize
    }

    private func currentLocation(page: Int) -> PageLocation {
        PageLocation(providerID: selectedProviderID, keyword: keyword, directoryPath: directoryPath,
                     category: selectedCategory, entity: selectedEntity, sortOrder: selectedSortOrder,
                     page: max(1, page), pageSize: max(1, pageSize))
    }

    static func directoryHierarchy(for rawWorkKey: String) -> [String] {
        let components = AListPaths.components(rawWorkKey)
        return components.indices.map { components.prefix($0 + 1).joined(separator: "/") }
    }

    private func clearResults() {
        works = []
        currentDirectoryWork = nil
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
