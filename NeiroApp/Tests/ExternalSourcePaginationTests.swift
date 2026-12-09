import Foundation
import XCTest
@testable import Neiro

@MainActor
final class ExternalSourcePaginationTests: XCTestCase {
    func testMappedSourcesDefaultToTwentyAndRestoreSelectedSizesAndPages() async throws {
        let japanese = PaginationFixtureProvider(id: ExternalSourceID.japaneseAsmr, totalCount: 84)
        let hentai = PaginationFixtureProvider(id: ExternalSourceID.asmrHentai, totalCount: 216)
        let harness = try makeModel(providers: [japanese, hentai], initial: ExternalSourceID.japaneseAsmr)
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm

        await vm.loadInitialContent()
        assertPage(vm, page: 1, size: 20, total: 84, pages: 5)
        XCTAssertEqual(vm.works.count, 20)
        vm.pageSize = 40
        await vm.load(page: 2)
        assertPage(vm, page: 2, size: 40, total: 84, pages: 3)
        XCTAssertEqual(vm.works.count, 40)
        let savedJapaneseIDs = vm.works.map(\.id)
        await vm.selectProvider(ExternalSourceID.asmrHentai)
        assertPage(vm, page: 1, size: 40, total: 216, pages: 6)
        vm.pageSize = 60
        await vm.load(page: 3)
        assertPage(vm, page: 3, size: 60, total: 216, pages: 4)
        let savedHentaiIDs = vm.works.map(\.id)

        await vm.selectProvider(ExternalSourceID.japaneseAsmr)
        assertPage(vm, page: 2, size: 40, total: 84, pages: 3)
        XCTAssertEqual(vm.works.map(\.id), savedJapaneseIDs)
        await vm.loadInitialContent()
        await vm.selectProvider(ExternalSourceID.asmrHentai)
        assertPage(vm, page: 3, size: 60, total: 216, pages: 4)
        XCTAssertEqual(vm.works.map(\.id), savedHentaiIDs)
        let japaneseCalls = await japanese.calls
        let hentaiCalls = await hentai.calls
        XCTAssertEqual(japaneseCalls, [.init(keyword: "", page: 1, size: 20), .init(keyword: "", page: 2, size: 40)])
        XCTAssertEqual(hentaiCalls, [.init(keyword: "", page: 1, size: 40), .init(keyword: "", page: 3, size: 60)])
    }

    func testSwitchingSourcesKeepsTheQueryAndSearchesEachFirstPage() async throws {
        let japanese = PaginationFixtureProvider(id: ExternalSourceID.japaneseAsmr, totalCount: 28)
        let hentai = PaginationFixtureProvider(id: ExternalSourceID.asmrHentai, totalCount: 210)
        let harness = try makeModel(providers: [japanese, hentai], initial: ExternalSourceID.asmrHentai)
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        await vm.loadInitialContent()
        await vm.submit(keyword: "  癒し  ")
        assertPage(vm, page: 1, size: 20, total: 210, pages: 11)
        XCTAssertEqual(vm.keyword, "癒し")
        await vm.load(page: 2)
        assertPage(vm, page: 2, size: 20, total: 210, pages: 11)
        await vm.selectProvider(ExternalSourceID.japaneseAsmr)
        assertPage(vm, page: 1, size: 20, total: 28, pages: 2)
        XCTAssertEqual(vm.keyword, "癒し")
        await vm.selectProvider(ExternalSourceID.asmrHentai)
        await vm.loadInitialContent()
        assertPage(vm, page: 1, size: 20, total: 210, pages: 11)
        XCTAssertEqual(vm.keyword, "癒し")
        XCTAssertTrue(vm.works.allSatisfy { $0.title.hasPrefix("癒し/page-1/") })
        let japaneseCalls = await japanese.calls
        XCTAssertEqual(japaneseCalls, [.init(keyword: "癒し", page: 1, size: 20)])
        let calls = await hentai.calls
        XCTAssertEqual(calls, [.init(keyword: "", page: 1, size: 20),
                               .init(keyword: "癒し", page: 1, size: 20),
                               .init(keyword: "癒し", page: 2, size: 20),
                               .init(keyword: "癒し", page: 1, size: 20)])
    }

    func testSwitchingUsesTheLatestInputAndClearingDoesNotRestoreAnotherSitesOldQuery() async throws {
        let japanese = PaginationFixtureProvider(id: ExternalSourceID.japaneseAsmr, totalCount: 84)
        let hentai = PaginationFixtureProvider(id: ExternalSourceID.asmrHentai, totalCount: 216)
        let harness = try makeModel(providers: [japanese, hentai], initial: ExternalSourceID.asmrHentai)
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm

        await vm.submit(keyword: "旧关键词")
        await vm.selectProvider(ExternalSourceID.japaneseAsmr, keyword: "  新关键词  ")
        XCTAssertEqual(vm.keyword, "新关键词", "未再次点搜索的输入也应在切站时提交")
        XCTAssertTrue(vm.works.allSatisfy { $0.title.hasPrefix("新关键词/page-1/") })
        await vm.selectProvider(ExternalSourceID.asmrHentai, keyword: "")
        XCTAssertTrue(vm.isBrowsing)
        assertPage(vm, page: 1, size: 20, total: 216, pages: 11)
        await vm.selectProvider(ExternalSourceID.japaneseAsmr)
        XCTAssertTrue(vm.isBrowsing, "清空输入后不能把目标站上次的关键词填回去")
        assertPage(vm, page: 1, size: 20, total: 84, pages: 5)

        let japaneseCalls = await japanese.calls
        XCTAssertEqual(japaneseCalls, [.init(keyword: "新关键词", page: 1, size: 20),
                                       .init(keyword: "", page: 1, size: 20)])
    }

    func testExistingWordPressAndDirectorySourcesKeepRealCountsAndUserSelectedPageSizes() async throws {
        let wordpress = PaginationFixtureProvider(id: ExternalSourceID.hentaiAsmr, totalCount: 125)
        let directory = PaginationFixtureProvider(id: ExternalSourceID.alistMoon, totalCount: 61)
        let harness = try makeModel(providers: [wordpress, directory], initial: ExternalSourceID.hentaiAsmr)
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        await vm.loadInitialContent()
        assertPage(vm, page: 1, size: 20, total: 125, pages: 7)
        await vm.load(page: 7)
        XCTAssertEqual(vm.works.count, 5, "旧来源末页仍由真实作品总数决定")
        vm.pageSize = 60
        await vm.load(page: 3)
        assertPage(vm, page: 3, size: 60, total: 125, pages: 3)
        XCTAssertEqual(vm.works.count, 5)
        await vm.selectProvider(ExternalSourceID.alistMoon)
        assertPage(vm, page: 1, size: 60, total: 61, pages: 2)
        vm.pageSize = 40
        await vm.load(page: 2)
        assertPage(vm, page: 2, size: 40, total: 61, pages: 2)
        XCTAssertEqual(vm.works.count, 21)
        await vm.selectProvider(ExternalSourceID.hentaiAsmr)
        assertPage(vm, page: 3, size: 60, total: 125, pages: 3)
        let calls = await wordpress.calls
        XCTAssertEqual(calls, [.init(keyword: "", page: 1, size: 20),
                               .init(keyword: "", page: 7, size: 20),
                               .init(keyword: "", page: 3, size: 60)])
    }

    func testOptInProviderShowsListBeforeBoundedMetadataEnrichmentAndCachesCompleteTags() async throws {
        let source = PaginationFixtureProvider(id: ExternalSourceID.hentaiAsmr, totalCount: 5, enrichMetadata: true)
        let other = PaginationFixtureProvider(id: ExternalSourceID.japaneseAsmr, totalCount: 1)
        let harness = try makeModel(providers: [source, other], initial: ExternalSourceID.hentaiAsmr)
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        await vm.loadInitialContent()
        let originalIDs = vm.works.map(\.id)
        XCTAssertEqual(vm.works.count, 5)
        XCTAssertFalse(vm.isLoading, "首屏不能等待详情标签")
        XCTAssertTrue(vm.works.allSatisfy { $0.externalMetadata == nil })
        let task = try XCTUnwrap(vm.metadataTask)
        try await waitForMetadataRequests(source, pending: 3)
        try await source.completeMetadata()
        try await waitForMetadataRequests(source, pending: 2)
        try await source.completeMetadata()
        await task.value
        XCTAssertEqual(vm.works.map(\.id), originalIDs)
        XCTAssertTrue(vm.works.allSatisfy { $0.externalMetadata?.genres == PaginationFixtureProvider.metadataGenres })
        let maximum = await source.maximumConcurrentMetadata
        XCTAssertEqual(maximum, 3)

        await vm.selectProvider(ExternalSourceID.japaneseAsmr)
        await vm.selectProvider(ExternalSourceID.hentaiAsmr)
        XCTAssertEqual(vm.works.map(\.id), originalIDs)
        XCTAssertTrue(vm.works.allSatisfy { $0.externalMetadata?.genres.count == 6 })
        XCTAssertNil(vm.metadataTask, "已完成的当前页缓存不应再次抓取详情")
        let requestCount = await source.metadataRequestCount
        let otherRequestCount = await other.metadataRequestCount
        XCTAssertEqual(requestCount, 5)
        XCTAssertEqual(otherRequestCount, 0, "默认来源不能被新增补全路径影响")
    }

    func testLateMetadataAndForeignIdentityCannotReplaceTheSelectedSource() async throws {
        let old = PaginationFixtureProvider(id: ExternalSourceID.hentaiAsmr, totalCount: 3, enrichMetadata: true)
        let current = PaginationFixtureProvider(id: ExternalSourceID.japaneseAsmr, totalCount: 2, enrichMetadata: true)
        let harness = try makeModel(providers: [old, current], initial: ExternalSourceID.hentaiAsmr)
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        await vm.loadInitialContent()
        let oldTask = try XCTUnwrap(vm.metadataTask)
        try await waitForMetadataRequests(old, pending: 3)
        await vm.selectProvider(ExternalSourceID.japaneseAsmr)
        let selectedIDs = vm.works.map(\.id)
        let currentTask = try XCTUnwrap(vm.metadataTask)
        try await waitForMetadataRequests(current, pending: 2)
        try await old.completeMetadata()
        await oldTask.value
        XCTAssertEqual(vm.works.map(\.id), selectedIDs)
        XCTAssertTrue(vm.works.allSatisfy { $0.externalMetadata == nil })

        try await current.completeMetadata(wrongSource: true)
        await currentTask.value
        XCTAssertEqual(vm.works.map(\.id), selectedIDs)
        XCTAssertTrue(vm.works.allSatisfy { $0.externalMetadata == nil }, "同作品键的异源数据不得写入卡片或缓存")
        XCTAssertNil(vm.error, "可选标签失败不能清空已经成功的列表")
    }

    func testReturningToTheListResumesCancelledMetadataForTheSamePage() async throws {
        let source = PaginationFixtureProvider(id: ExternalSourceID.hentaiAsmr, totalCount: 4, enrichMetadata: true)
        let harness = try makeModel(providers: [source], initial: ExternalSourceID.hentaiAsmr)
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        await vm.loadInitialContent()
        let originalIDs = vm.works.map(\.id)
        let oldTask = try XCTUnwrap(vm.metadataTask)
        try await waitForMetadataRequests(source, pending: 3)
        vm.cancelPendingNavigation()
        try await source.completeMetadata()
        await oldTask.value
        XCTAssertTrue(vm.works.allSatisfy { $0.externalMetadata == nil })

        vm.resumeListMetadataEnrichment()
        let resumed = try XCTUnwrap(vm.metadataTask)
        try await waitForMetadataRequests(source, pending: 3)
        try await source.completeMetadata()
        try await waitForMetadataRequests(source, pending: 1)
        try await source.completeMetadata()
        await resumed.value
        XCTAssertEqual(vm.works.map(\.id), originalIDs)
        XCTAssertTrue(vm.works.allSatisfy { $0.externalMetadata?.genres.count == 6 })
        let browseCalls = await source.calls
        XCTAssertEqual(browseCalls.count, 1, "详情返回只补标签，不重新请求列表")
    }

    private func waitForMetadataRequests(_ provider: PaginationFixtureProvider, pending: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await provider.pendingMetadataCount != pending, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let actual = await provider.pendingMetadataCount
        guard actual == pending else {
            XCTFail("元数据在途请求为 \(actual)，预期 \(pending)")
            throw ExternalSourceError.invalidResponse
        }
    }

    private func assertPage(_ vm: ExternalSourcesViewModel, page: Int, size: Int, total: Int, pages: Int,
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(vm.page, page, file: file, line: line)
        XCTAssertEqual(vm.pageSize, size, file: file, line: line)
        XCTAssertEqual(vm.totalPages, pages, file: file, line: line)
        XCTAssertEqual(vm.totalCount, total, file: file, line: line)
        XCTAssertTrue(vm.allowsPageSizeSelection, file: file, line: line)
        XCTAssertNil(vm.error, file: file, line: line)
    }

    private func makeModel(providers: [PaginationFixtureProvider], initial: String) throws
        -> (vm: ExternalSourcesViewModel, defaults: UserDefaults, suite: String) {
        let suite = "ExternalSourcePaginationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = ExternalSourcesSettings(defaults: defaults)
        settings.setEnabled(true)
        settings.setSelectedProviderID(initial)
        let registry = ExternalSourceRegistry(settings: settings)
        providers.forEach { registry.register($0) }
        return (ExternalSourcesViewModel(registry: registry, settings: settings, initialProviderID: initial), defaults, suite)
    }
}

private actor PaginationFixtureProvider: ExternalSourceProvider {
    struct Call: Equatable, Sendable {
        let keyword: String
        let page: Int
        let size: Int
    }
    nonisolated let descriptor: ExternalSourceDescriptor
    nonisolated let requiresListMetadataEnrichment: Bool
    nonisolated static let metadataGenres = ["学生", "メイド", "方言", "教師", "ギャル", "ヤンデレ"]
    private let totalCount: Int
    private(set) var calls: [Call] = []
    private(set) var metadataRequestCount = 0
    private(set) var maximumConcurrentMetadata = 0
    private var pendingMetadata: [(SourceWorkRef, CheckedContinuation<Work, Error>)] = []
    var pendingMetadataCount: Int { pendingMetadata.count }

    init(id: String, totalCount: Int, enrichMetadata: Bool = false) {
        let parts = id.split(separator: "|")
        self.descriptor = ExternalSourceDescriptor(
            providerID: String(parts[0]), instanceID: String(parts[1]),
            displayName: ExternalSourceID.displayName(for: id), badgeName: ExternalSourceID.badgeName(for: id),
            baseURL: URL(string: "https://pagination.invalid/")!, capabilities: .readOnlyExternal)
        self.totalCount = totalCount
        requiresListMetadataEnrichment = enrichMetadata
    }

    func browse(page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        try result(keyword: "", page: page, requestedSize: pageSize)
    }
    func search(keyword: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        try result(keyword: keyword, page: page, requestedSize: pageSize)
    }
    func list(_ request: ExternalSourceListRequest) async throws -> ExternalSourcePage<Work> {
        let supportsSort = request.sortOrder == .latest
            || (descriptor.identityKey == ExternalSourceID.asmrHentai && request.sortOrder == .latestRelease)
        guard request.category == nil, request.entity == nil, supportsSort else {
            throw ExternalSourceError.unsupportedFilter
        }
        let query = request.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty
            ? try await browse(page: request.page, pageSize: request.pageSize)
            : try await search(keyword: query, page: request.page, pageSize: request.pageSize)
    }
    func fetchWork(ref: SourceWorkRef) async throws -> Work {
        guard requiresListMetadataEnrichment else { throw ExternalSourceError.workNotFound }
        metadataRequestCount += 1
        return try await withCheckedThrowingContinuation { continuation in
            pendingMetadata.append((ref, continuation))
            maximumConcurrentMetadata = max(maximumConcurrentMetadata, pendingMetadata.count)
        }
    }

    /// 故意允许取消后的结果迟到，验证 VM 的代次和完整来源隔离。
    func completeMetadata(wrongSource: Bool = false) throws {
        let pending = pendingMetadata
        pendingMetadata.removeAll()
        for (reference, continuation) in pending {
            var work = try Work(id: 0, title: reference.rawWorkKey, sourceMount: SourceMountIdentity(
                providerID: wrongSource ? "foreign" : descriptor.providerID,
                instanceID: descriptor.instanceID, rawWorkKey: reference.rawWorkKey,
                catalogRJ: nil, sourcePageURL: nil, coverURL: nil))
            work.externalMetadata = ExternalWorkMetadata(genres: Self.metadataGenres)
            continuation.resume(returning: work)
        }
    }
    func fetchTracks(ref: SourceWorkRef) async throws -> [TrackNode] { throw ExternalSourceError.mediaNotFound }
    func resolveMedia(track: SourceTrackRef) async throws -> ResolvedExternalMedia { throw ExternalSourceError.mediaNotFound }

    private func result(keyword: String, page: Int, requestedSize: Int) throws -> ExternalSourcePage<Work> {
        calls.append(Call(keyword: keyword, page: page, size: requestedSize))
        let count = max(0, min(requestedSize, totalCount - (page - 1) * requestedSize))
        return ExternalSourcePage(items: try works(count: count, page: page, keyword: keyword),
                                  page: page, pageSize: requestedSize, totalCount: totalCount)
    }

    private func works(count: Int, page: Int, keyword: String) throws -> [Work] {
        try (0..<count).map { index in
            let key = "\(keyword)/page-\(page)/work-\(index)"
            return try Work(id: 0, title: key, sourceMount: SourceMountIdentity(
                providerID: descriptor.providerID, instanceID: descriptor.instanceID, rawWorkKey: key,
                catalogRJ: nil, sourcePageURL: nil, coverURL: nil))
        }
    }
}
