import Foundation
import XCTest
@testable import Neiro

private actor RJSearchStubProvider: ExternalSourceProvider {
    nonisolated let descriptor: ExternalSourceDescriptor
    private var nextResult: Result<ExternalSourcePage<Work>, Error>
    private(set) var recordedRequests: [ExternalSourceListRequest] = []

    init(id: String, initialResult: Result<ExternalSourcePage<Work>, Error>) {
        let parts = id.split(separator: "|")
        self.descriptor = ExternalSourceDescriptor(
            providerID: String(parts[0]),
            instanceID: String(parts[1]),
            displayName: ExternalSourceID.displayName(for: id),
            badgeName: ExternalSourceID.badgeName(for: id),
            baseURL: URL(string: "https://\(parts[1])")!,
            capabilities: .readOnlyExternal
        )
        self.nextResult = initialResult
    }

    func setNextResult(_ result: Result<ExternalSourcePage<Work>, Error>) {
        nextResult = result
    }

    func list(_ request: ExternalSourceListRequest) async throws -> ExternalSourcePage<Work> {
        recordedRequests.append(request)
        return try nextResult.get()
    }

    func search(keyword: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        try await list(ExternalSourceListRequest(keyword: keyword, page: page, pageSize: pageSize))
    }

    func fetchWork(ref: SourceWorkRef) async throws -> Work {
        throw ExternalSourceError.workNotFound
    }

    func fetchTracks(ref: SourceWorkRef) async throws -> [TrackNode] {
        []
    }

    func resolveMedia(track: SourceTrackRef) async throws -> ResolvedExternalMedia {
        throw ExternalSourceError.workNotFound
    }
}

@MainActor
final class HomeRJSearchCoordinatorTests: XCTestCase {
    private func makeSettings(
        enabled: Bool = true,
        placement: ExternalSourceEntryPlacement = .home,
        homeProvider: String? = nil
    ) -> ExternalSourcesSettings {
        let suiteName = "HomeRJSearchCoordinatorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let settings = ExternalSourcesSettings(defaults: defaults)
        settings.setEnabled(enabled)
        settings.setEntryPlacement(placement)
        if let homeProvider {
            settings.selectHomeProvider(homeProvider)
        }
        return settings
    }

    private func makeExternalWork(
        provider: RJSearchStubProvider,
        key: String,
        catalogRJ: String?,
        title: String
    ) throws -> Work {
        let mount = SourceMountIdentity(
            providerID: provider.descriptor.providerID,
            instanceID: provider.descriptor.instanceID,
            rawWorkKey: key,
            catalogRJ: catalogRJ,
            sourcePageURL: URL(string: "https://\(provider.descriptor.instanceID)/\(key)"),
            coverURL: URL(string: "https://covers.invalid/\(key).jpg")
        )
        return try Work(id: 0, title: title, sourceId: catalogRJ, sourceMount: mount)
    }

    func testShortCodesAndProviderEligibilityExcludeAListDrives() throws {
        XCTAssertEqual(HomeRJSourceCode.official, "AO")
        XCTAssertEqual(HomeRJSourceCode.sourceCode(forProviderID: ExternalSourceID.jasmr), "JM")
        XCTAssertEqual(HomeRJSourceCode.sourceCode(forProviderID: ExternalSourceID.asmrHentai), "AH")
        XCTAssertEqual(HomeRJSourceCode.sourceCode(forProviderID: ExternalSourceID.asmr18Fans), "AF")
        XCTAssertEqual(HomeRJSourceCode.sourceCode(forProviderID: ExternalSourceID.hentaiAsmr), "HA")
        XCTAssertEqual(HomeRJSourceCode.sourceCode(forProviderID: ExternalSourceID.japaneseAsmr), "JA")
        XCTAssertNil(HomeRJSourceCode.sourceCode(forProviderID: ExternalSourceID.alistMoon))
        XCTAssertNil(HomeRJSourceCode.sourceCode(forProviderID: ExternalSourceID.alistGay))
        XCTAssertNil(HomeRJSourceCode.sourceCode(forProviderID: ExternalSourceID.alistRainyAsmr))
        XCTAssertFalse(HomeRJSourceCode.isEligibleContentProvider(ExternalSourceID.alistMoon))
        XCTAssertFalse(HomeRJSourceCode.isEligibleContentProvider(ExternalSourceID.alistGay))
        XCTAssertFalse(HomeRJSourceCode.isEligibleContentProvider(ExternalSourceID.alistRainyAsmr))

        let settingsHomepage = makeSettings(enabled: true, placement: .home, homeProvider: nil)
        XCTAssertTrue(HomeRJSearchCoordinator.shouldAggregateOfficialHome(settings: settingsHomepage, isSelfHosted: false))
        XCTAssertFalse(HomeRJSearchCoordinator.shouldAggregateOfficialHome(settings: settingsHomepage, isSelfHosted: true))

        let settingsInSettings = makeSettings(enabled: true, placement: .settings, homeProvider: nil)
        XCTAssertFalse(HomeRJSearchCoordinator.shouldAggregateOfficialHome(settings: settingsInSettings, isSelfHosted: false))

        let settingsJasmr = makeSettings(enabled: true, placement: .home, homeProvider: ExternalSourceID.jasmr)
        XCTAssertTrue(HomeRJSearchCoordinator.shouldAggregateExternalHome(settings: settingsJasmr, providerID: ExternalSourceID.jasmr))
        XCTAssertFalse(HomeRJSearchCoordinator.shouldAggregateOfficialHome(settings: settingsJasmr, isSelfHosted: false))

        let settingsMoon = makeSettings(enabled: true, placement: .home, homeProvider: ExternalSourceID.alistMoon)
        XCTAssertFalse(HomeRJSearchCoordinator.shouldAggregateExternalHome(settings: settingsMoon, providerID: ExternalSourceID.alistMoon))
    }

    func testStrictRJQueryParsingRejectsTagsAndMixedKeywords() {
        XCTAssertEqual(HomeRJSearchCoordinator.strictRJQuery(" rj01743137 "), "RJ01743137")
        XCTAssertEqual(HomeRJSearchCoordinator.strictRJQuery(fromSearchExpression: "\"RJ1743137\""), "RJ1743137")
        XCTAssertNil(HomeRJSearchCoordinator.strictRJQuery("RJ01743137 纯爱"))
        XCTAssertNil(HomeRJSearchCoordinator.strictRJQuery(fromSearchExpression: "$tag:纯爱$\n\"RJ01743137\""))
        XCTAssertNil(HomeRJSearchCoordinator.strictRJQuery(fromSearchExpression: "$tag:RJ01743137$"))
        XCTAssertNil(HomeRJSearchCoordinator.strictRJQuery("VJ01743137"))
    }

    func testLocalRJMatchingFiltersFuzzyRecommendations() throws {
        let jasmr = RJSearchStubProvider(
            id: ExternalSourceID.jasmr,
            initialResult: .success(ExternalSourcePage(items: [], page: 1, pageSize: 20, totalCount: 0))
        )
        let exact = try makeExternalWork(provider: jasmr, key: "1", catalogRJ: "RJ1743137", title: "Exact")
        let paddedOfficial = try Work(id: 1_743_137, title: "Official", sourceId: "RJ01743137")
        let fuzzyOther = try makeExternalWork(provider: jasmr, key: "2", catalogRJ: "RJ01743138", title: "Mentioned RJ01743137")
        let vjWork = try makeExternalWork(provider: jasmr, key: "3", catalogRJ: "VJ01743137", title: "Game VJ")

        XCTAssertTrue(HomeRJSearchCoordinator.workMatchesExactRJ(exact, targetRJ: "RJ01743137"))
        XCTAssertTrue(HomeRJSearchCoordinator.workMatchesExactRJ(paddedOfficial, targetRJ: "RJ1743137"))
        XCTAssertFalse(HomeRJSearchCoordinator.workMatchesExactRJ(fuzzyOther, targetRJ: "RJ01743137"))
        XCTAssertFalse(HomeRJSearchCoordinator.workMatchesExactRJ(vjWork, targetRJ: "RJ01743137"))
    }

    func testExternalHistoryQueryExtractionPreservesTermsAndDropsNegations() {
        XCTAssertEqual(
            HomeRJSearchCoordinator.externalSearchQuery(fromHistoryItem: "\"RJ01743137\""),
            "RJ01743137"
        )
        XCTAssertEqual(
            HomeRJSearchCoordinator.externalSearchQuery(fromHistoryItem: "$tag:纯爱$\n\"耳舐め\"\n$-tag:NTR$\n-\"睡眠\""),
            "纯爱 耳舐め"
        )
        XCTAssertEqual(
            HomeRJSearchCoordinator.historyChipDisplayText(for: "\"RJ01743137\""),
            "RJ01743137"
        )
        XCTAssertEqual(
            HomeRJSearchCoordinator.historyChipDisplayText(for: "$tag:纯爱$"),
            "$tag:纯爱$"
        )
    }

    func testAggregatedSearchFiltersFuzzyHitsIsolatesVerificationAndMergesAfterVerify() async throws {
        let settings = makeSettings(enabled: true, placement: .home, homeProvider: nil)
        let registry = ExternalSourceRegistry(settings: settings)

        let jasmr = RJSearchStubProvider(
            id: ExternalSourceID.jasmr,
            initialResult: .success(ExternalSourcePage(items: [], page: 1, pageSize: 20, totalCount: 0))
        )
        let jasmrExact = try makeExternalWork(provider: jasmr, key: "jm-1", catalogRJ: "RJ01743137", title: "JM Exact")
        let jasmrFuzzy = try makeExternalWork(provider: jasmr, key: "jm-fuzzy", catalogRJ: "RJ01749999", title: "JM Fuzzy")
        await jasmr.setNextResult(.success(ExternalSourcePage(
            items: [jasmrFuzzy, jasmrExact], page: 1, pageSize: 20, totalCount: 2
        )))

        let asmrHentai = RJSearchStubProvider(
            id: ExternalSourceID.asmrHentai,
            initialResult: .success(ExternalSourcePage(items: [], page: 1, pageSize: 20, totalCount: 0))
        )
        let asmr18Fans = RJSearchStubProvider(
            id: ExternalSourceID.asmr18Fans,
            initialResult: .success(ExternalSourcePage(items: [], page: 1, pageSize: 20, totalCount: 0))
        )
        let verifyURL = URL(string: "https://hentaiasmr.moe/?s=RJ01743137")!
        let hentaiAsmr = RJSearchStubProvider(
            id: ExternalSourceID.hentaiAsmr,
            initialResult: .failure(ExternalSourceError.browserVerificationRequired(sourcePageURL: verifyURL))
        )
        let japaneseAsmr = RJSearchStubProvider(
            id: ExternalSourceID.japaneseAsmr,
            initialResult: .success(ExternalSourcePage(items: [], page: 1, pageSize: 20, totalCount: 0))
        )
        let alistMoon = RJSearchStubProvider(
            id: ExternalSourceID.alistMoon,
            initialResult: .failure(ExternalSourceError.providerUnavailable)
        )

        [jasmr, asmrHentai, asmr18Fans, hentaiAsmr, japaneseAsmr, alistMoon].forEach {
            registry.register($0)
        }

        let officialExact = try Work(id: 1_743_137, title: "AO Exact", sourceId: "RJ01743137")
        let officialFuzzy = try Work(id: 1_999_999, title: "AO Fuzzy", sourceId: "RJ01999999")

        let coordinator = HomeRJSearchCoordinator { _ in
            [officialExact, officialFuzzy]
        }

        await coordinator.search(
            rj: "rj01743137",
            scope: .officialMain,
            api: AsmrAPI(),
            registry: registry,
            settings: settings
        )

        XCTAssertTrue(coordinator.isActive)
        XCTAssertFalse(coordinator.isLoading)
        XCTAssertEqual(coordinator.mergedWorks.map(\.title), ["AO Exact", "JM Exact"])
        XCTAssertEqual(coordinator.mergedWorks.compactMap { coordinator.sourceCodesByWorkID[$0.id] }, ["AO", "JM"])
        XCTAssertEqual(coordinator.pendingVerifications.map(\.providerID), [ExternalSourceID.hentaiAsmr])
        let alistCalls = await alistMoon.recordedRequests.count
        XCTAssertEqual(alistCalls, 0)

        let hentaiExact = try makeExternalWork(provider: hentaiAsmr, key: "ha-1", catalogRJ: "RJ01743137", title: "HA Exact")
        await hentaiAsmr.setNextResult(.success(ExternalSourcePage(
            items: [hentaiExact], page: 1, pageSize: 20, totalCount: 1
        )))

        await coordinator.retryProvider(ExternalSourceID.hentaiAsmr, registry: registry)

        XCTAssertTrue(coordinator.pendingVerifications.isEmpty)
        XCTAssertEqual(coordinator.mergedWorks.map(\.title), ["AO Exact", "JM Exact", "HA Exact"])
        XCTAssertEqual(coordinator.mergedWorks.compactMap { coordinator.sourceCodesByWorkID[$0.id] }, ["AO", "JM", "HA"])
    }

    @MainActor
    func testCommitExternalHandledQueryPopulatesTokensAndClearsDraft() {
        let vm = SearchViewModel(api: AsmrAPI(client: APIClient(baseURL: URL(string: "https://api.asmr.one")!)))
        vm.draftText = "RJ01664189"
        vm.commitExternalHandledQuery("RJ01664189")
        XCTAssertEqual(vm.draftText, "")
        XCTAssertEqual(vm.tokens, SearchExpression.parse("RJ01664189"))
        XCTAssertTrue(vm.hasActiveQuery)
        XCTAssertEqual(vm.activeExpression, "RJ01664189")
    }
}
