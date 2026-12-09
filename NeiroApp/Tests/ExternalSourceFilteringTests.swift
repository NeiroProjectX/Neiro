import Foundation
import XCTest
@testable import Neiro

@MainActor
final class ExternalSourceFilteringTests: XCTestCase {
    func testSortingSeparatesCachesAndReturnsToPageOneWhenChangingOrder() async throws {
        let source = FilteringFixtureProvider()
        let harness = try makeModel(providers: [source])
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        await vm.loadInitialContent()
        let latestIDs = vm.works.map(\.id)
        await vm.selectSortOrder(.trending, keyword: "")
        XCTAssertNotEqual(vm.works.map(\.id), latestIDs, "排序不能复用最新列表的缓存")
        vm.pageSize = 60
        await vm.load(page: 2)
        await vm.selectSortOrder(.popular, keyword: "")
        await vm.selectSortOrder(.trending, keyword: "")
        XCTAssertEqual(vm.selectedSortOrder, .trending)
        XCTAssertEqual(vm.page, 1, "已缓存的榜单第 2 页不能变成切换排序后的第 1 页")
        XCTAssertEqual(vm.pageSize, 60)
        await vm.selectSortOrder(.latest, keyword: "")
        XCTAssertEqual(vm.works.map(\.id), latestIDs)
        let calls = await source.calls
        XCTAssertEqual(calls.map(\.sortOrder), [.latest, .trending, .trending, .popular, .trending, .latest])
        XCTAssertEqual(calls.map(\.page), [1, 1, 2, 1, 1, 1])
        XCTAssertEqual(calls.map(\.pageSize), [20, 20, 60, 60, 60, 60], "排序保留用户页长，不能复用其他页长的缓存")
        XCTAssertNil(vm.error)
    }

    func testAudienceAndRankingAreExclusiveWhileSearchRetryAndSourceSwitchingKeepTheirIntent() async throws {
        let source = FilteringFixtureProvider()
        let legacy = FilteringFixtureProvider(id: ExternalSourceID.hentaiAsmr)
        let harness = try makeModel(providers: [source, legacy])
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        await vm.loadInitialContent()
        await vm.selectSortOrder(.topRated, keyword: "")
        let category = vm.audienceCategories[2]
        let entity = source.entity(.circle, id: 501)
        await vm.selectCategory(category, keyword: "旧词")
        XCTAssertEqual(vm.selectedCategory, category)
        XCTAssertEqual(vm.selectedSortOrder, .latest, "选择受众后不能再叠加榜单")
        await vm.selectEntity(entity, keyword: "旧词")
        await vm.selectSortOrder(.topRated, keyword: "旧词")
        XCTAssertNil(vm.selectedCategory, "选择榜单必须清除受众分类")
        await vm.submit(keyword: "  当前搜索  ")
        vm.pageSize = 40
        await source.failNextList()
        await vm.load(page: 3)
        let failed = await source.lastCall()
        _ = await vm.retry()
        let retried = await source.lastCall()
        XCTAssertEqual(retried, failed)
        XCTAssertEqual(retried, ExternalSourceListRequest(keyword: "当前搜索", entity: entity,
            sortOrder: .topRated, page: 3, pageSize: 40))
        XCTAssertEqual(vm.selectedSortOrder, .topRated)
        await vm.refresh()
        XCTAssertEqual(vm.page, 1)
        XCTAssertEqual(vm.selectedSortOrder, .topRated)
        await vm.selectCategory(nil, keyword: "当前搜索")
        XCTAssertNil(vm.selectedCategory)
        XCTAssertEqual(vm.selectedSortOrder, .latest, "全部按钮同时清除受众与榜单")
        await vm.selectProvider(ExternalSourceID.hentaiAsmr)
        let legacyCall = await legacy.lastCall()
        XCTAssertEqual(legacyCall?.sortOrder, .latest)
        XCTAssertNil(legacyCall?.category)
        XCTAssertNil(legacyCall?.entity)
        await vm.selectProvider(ExternalSourceID.asmr18Fans, keyword: "")
        XCTAssertEqual(vm.selectedSortOrder, .latest)
        XCTAssertNil(vm.error)
    }

    func testAudienceSlugsUseFetchedIDsAndSwitchingCannotRestoreTheSeventhPage() async throws {
        let source = FilteringFixtureProvider()
        let harness = try makeModel(providers: [source])
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        await vm.loadInitialContent()
        XCTAssertEqual(vm.audienceCategories.map(\.slug), ["boys", "girls", "allages"])
        XCTAssertEqual(vm.audienceCategories.map(\.termID), [71, 82, 93], "分类 ID 来自响应，不绑定调查快照")
        let boys = try XCTUnwrap(vm.audienceCategories.first)
        let girls = vm.audienceCategories[1]

        await vm.selectCategory(girls, keyword: "  新输入  ")
        await vm.load(page: 7)
        XCTAssertEqual(vm.page, 7)
        await vm.selectCategory(boys, keyword: "新输入")
        await vm.selectCategory(girls, keyword: "新输入")
        XCTAssertEqual(vm.page, 1, "分类缓存中第 7 页不能作为新点击分类的第 1 页")
        XCTAssertEqual(vm.keyword, "新输入")
        XCTAssertEqual(vm.selectedCategory, girls)
        XCTAssertTrue(vm.directoryPath.isEmpty, "受众不能借用 AList 的目录状态")
        let calls = await source.calls
        XCTAssertEqual(calls.map(\.page), [1, 1, 7, 1, 1])
        XCTAssertEqual(calls.suffix(4).map(\.category), [girls, girls, boys, girls])
        XCTAssertTrue(calls.suffix(4).allSatisfy { $0.keyword == "新输入" && $0.directory == nil })
        XCTAssertNil(vm.error)

        vm.pageSize = 40
        await vm.load(page: 1)
        await vm.selectCategory(boys, keyword: "新输入")
        await vm.selectCategory(girls, keyword: "新输入")
        let resizedCalls = await source.calls
        XCTAssertEqual(resizedCalls.count, calls.count + 2, "相同页长的分类缓存可以恢复，旧页长则必须重新请求")
        XCTAssertEqual(resizedCalls.suffix(2).map(\.pageSize), [40, 40])
        XCTAssertEqual(vm.pageSize, 40)
    }

    func testSearchPaginationRetryAndClearingKeepTheExactCombinedFilters() async throws {
        let source = FilteringFixtureProvider()
        let harness = try makeModel(providers: [source])
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        await vm.loadInitialContent()
        let category = vm.audienceCategories[2]
        let entity = source.entity(.cv, id: 501)
        await vm.selectCategory(category, keyword: "旧词")
        vm.pageSize = 40
        await vm.selectEntity(entity, keyword: "  当前输入  ")
        XCTAssertEqual(vm.pageSize, 40, "详情实体反查保留用户选择的页长")
        await source.failNextList()
        await vm.load(page: 3)
        XCTAssertNotNil(vm.error)
        XCTAssertEqual(vm.selectedCategory, category)
        XCTAssertEqual(vm.selectedEntity, entity)
        XCTAssertEqual(vm.keyword, "当前输入")
        let failedCall = await source.lastCall()
        let failed = try XCTUnwrap(failedCall)
        _ = await vm.retry()
        let retryCall = await source.lastCall()
        let retried = try XCTUnwrap(retryCall)
        XCTAssertEqual(failed, retried, "重试必须携带失败时的分类、实体、词、页码和页长")
        XCTAssertEqual(retried, ExternalSourceListRequest(keyword: "当前输入", category: category,
                                                        entity: entity, page: 3, pageSize: 40))
        XCTAssertEqual(vm.page, 3)
        XCTAssertEqual(vm.pageSize, 40)
        XCTAssertNil(vm.error)

        await vm.submit(keyword: "")
        XCTAssertEqual(vm.page, 1)
        XCTAssertEqual(vm.selectedCategory, category)
        XCTAssertEqual(vm.selectedEntity, entity)
        XCTAssertTrue(vm.isBrowsing)
        XCTAssertEqual(vm.pageSize, 40, "清空搜索不能重置用户页长")
        await vm.selectEntity(nil, keyword: "清除时的新输入")
        XCTAssertEqual(vm.selectedCategory, category)
        XCTAssertNil(vm.selectedEntity)
        XCTAssertEqual(vm.keyword, "清除时的新输入")
        let clearedCall = await source.lastCall()
        let cleared = try XCTUnwrap(clearedCall)
        XCTAssertEqual(cleared, ExternalSourceListRequest(keyword: "清除时的新输入", category: category,
                                                        page: 1, pageSize: 40))
    }

    func testDirectoryNavigationAndSearchKeepTheUserSelectedPageSize() async throws {
        let source = FilteringFixtureProvider(id: ExternalSourceID.alistMoon)
        let harness = try makeModel(providers: [source], initial: ExternalSourceID.alistMoon)
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        await vm.loadInitialContent()
        XCTAssertEqual(vm.pageSize, 20)
        vm.pageSize = 60
        await vm.load(page: 2)

        let detail = await vm.enterDirectory("Collection/Series")
        XCTAssertNil(detail)
        XCTAssertEqual(vm.directoryPath, ["Collection", "Collection/Series"])
        XCTAssertEqual(vm.page, 1)
        XCTAssertEqual(vm.pageSize, 60)
        await vm.goToDirectory("Collection")
        await vm.submit(keyword: "  当前输入  ")
        XCTAssertEqual(vm.keyword, "当前输入")
        XCTAssertEqual(vm.pageSize, 60)
        await vm.submit(keyword: "")
        await vm.goToRoot()
        XCTAssertTrue(vm.isDirectoryRoot)
        XCTAssertEqual(vm.pageSize, 60)
        XCTAssertNil(vm.error)

        let calls = await source.calls
        XCTAssertEqual(calls.map(\.pageSize), [20, 60, 60, 60, 60, 60, 60])
        XCTAssertEqual(calls.map(\.page), [1, 2, 1, 1, 1, 1, 1])
        XCTAssertEqual(calls.suffix(5).map(\.directory),
                       ["Collection/Series", "Collection", "Collection", "Collection", nil])
    }

    func testSwitchingSourcesKeepsVisibleInputAndResetsTaxonomyWithoutLosingOtherSourceCache() async throws {
        let source = FilteringFixtureProvider()
        let legacy = FilteringFixtureProvider(id: ExternalSourceID.alistMoon)
        let harness = try makeModel(providers: [source, legacy], initial: ExternalSourceID.alistMoon)
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        await vm.loadInitialContent()
        await vm.selectProvider(ExternalSourceID.asmr18Fans)
        await vm.selectCategory(vm.audienceCategories[1], keyword: "")
        await vm.selectEntity(source.entity(.circle, id: 501), keyword: "")
        await vm.refresh()
        await vm.selectProvider(ExternalSourceID.alistMoon)
        XCTAssertNil(vm.selectedCategory)
        XCTAssertNil(vm.selectedEntity)
        XCTAssertTrue(vm.audienceCategories.isEmpty)
        let legacyCachedCalls = await legacy.calls
        let legacyInvalidations = await legacy.invalidations
        XCTAssertEqual(legacyCachedCalls.count, 1, "新站刷新不能清除旧站的列表缓存")
        XCTAssertEqual(legacyInvalidations, 0)

        await vm.selectProvider(ExternalSourceID.asmr18Fans, keyword: "  尚未提交的输入  ")
        XCTAssertEqual(vm.keyword, "尚未提交的输入")
        XCTAssertNil(vm.selectedCategory)
        XCTAssertNil(vm.selectedEntity)
        XCTAssertEqual(vm.page, 1)
        await vm.selectProvider(ExternalSourceID.alistMoon, keyword: "另一个新词")
        let legacyCall = await legacy.lastCall()
        let legacyRequest = try XCTUnwrap(legacyCall)
        XCTAssertEqual(legacyRequest, ExternalSourceListRequest(keyword: "另一个新词", page: 1, pageSize: 20))
        XCTAssertNil(vm.error, "WP 分类和实体不能泄漏给旧来源")
    }

    func testLateSuccessAndFailureCannotReplaceTheNewAudience() async throws {
        let source = FilteringFixtureProvider()
        let harness = try makeModel(providers: [source])
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        await vm.loadInitialContent()
        let boys = vm.audienceCategories[0]
        let girls = vm.audienceCategories[1]

        for shouldFail in [false, true] {
            await source.suspendNextList()
            let oldTask = Task { await vm.selectCategory(boys, keyword: shouldFail ? "old-failure" : "old-success") }
            try await waitForPendingRequest { await source.hasPendingList }
            await vm.selectCategory(girls, keyword: "最新输入")
            let selectedIDs = vm.works.map(\.id)
            try await source.completePendingList(failing: shouldFail)
            await oldTask.value
            XCTAssertEqual(vm.selectedCategory, girls)
            XCTAssertEqual(vm.keyword, "最新输入")
            XCTAssertEqual(vm.works.map(\.id), selectedIDs)
            XCTAssertNil(vm.error, "过期请求的错误也不能覆盖当前成功结果")
            XCTAssertFalse(vm.isLoading)
        }
    }

    func testLateCategoryResponseCannotStartAListAfterSwitchingSources() async throws {
        let source = FilteringFixtureProvider()
        let legacy = FilteringFixtureProvider(id: ExternalSourceID.hentaiAsmr)
        let harness = try makeModel(providers: [source, legacy])
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        await source.suspendNextCategories()
        let initial = Task { await vm.loadInitialContent() }
        try await waitForPendingRequest { await source.hasPendingCategories }
        await vm.selectProvider(ExternalSourceID.hentaiAsmr, keyword: "当前输入")
        let currentIDs = vm.works.map(\.id)
        try await source.completePendingCategories()
        await initial.value
        XCTAssertEqual(vm.selectedProviderID, ExternalSourceID.hentaiAsmr)
        XCTAssertEqual(vm.keyword, "当前输入")
        XCTAssertEqual(vm.works.map(\.id), currentIDs)
        XCTAssertTrue(vm.audienceCategories.isEmpty)
        let lateCalls = await source.calls
        XCTAssertTrue(lateCalls.isEmpty, "迟到的分类响应不得继续启动旧来源列表请求")
        XCTAssertNil(vm.error)
        XCTAssertFalse(vm.isLoading)
    }

    func testInitialEntityUsesItsOwnSourceAndEqualTermIDsInDifferentTaxonomiesDoNotShareCache() async throws {
        let source = FilteringFixtureProvider()
        let cv = source.entity(.cv, id: 501)
        let circle = source.entity(.circle, id: 501)
        let harness = try makeModel(providers: [source], initial: ExternalSourceID.hentaiAsmr, initialEntity: cv)
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        await vm.loadInitialContent()
        XCTAssertEqual(vm.selectedProviderID, ExternalSourceID.asmr18Fans)
        XCTAssertEqual(vm.selectedEntity, cv)
        let cvIDs = vm.works.map(\.id)
        await vm.selectEntity(circle, keyword: "")
        XCTAssertEqual(vm.selectedEntity, circle)
        XCTAssertNotEqual(vm.works.map(\.id), cvIDs)
        let calls = await source.calls
        XCTAssertEqual(calls.map(\.entity), [cv, circle])
        XCTAssertNil(vm.error)
    }

    func testForeignCategoryAndChangedEntityDescriptorFailBeforeFetchingAList() async throws {
        let source = FilteringFixtureProvider()
        let foreign = FilteringFixtureProvider(id: ExternalSourceID.alistMoon)
        let harness = try makeModel(providers: [source, foreign])
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        await vm.loadInitialContent()
        let wrongCategory = foreign.entity(.category, id: 71, slug: "boys")
        await vm.selectCategory(wrongCategory, keyword: "query")
        XCTAssertNotNil(vm.error)
        _ = await vm.retry()
        let afterForeignCategory = await source.calls
        XCTAssertEqual(afterForeignCategory.count, 1)

        await vm.selectCategory(nil, keyword: "")
        let descriptor = source.descriptor
        let changed = ExternalSourceDescriptor(providerID: descriptor.providerID, instanceID: descriptor.instanceID,
            displayName: descriptor.displayName, badgeName: descriptor.badgeName,
            baseURL: URL(string: "https://foreign.invalid/")!, capabilities: descriptor.capabilities)
        let wrongEntity = SourceEntityRef(descriptor: changed, taxonomy: .cv, termID: 501, name: "CV", slug: "cv")
        let beforeEntity = await source.calls
        await vm.selectEntity(wrongEntity, keyword: "query")
        XCTAssertNotNil(vm.error)
        let afterEntity = await source.calls
        XCTAssertEqual(afterEntity.count, beforeEntity.count)
        XCTAssertTrue(vm.works.isEmpty)
    }

    func testMissingAudienceSlugIsAnExplicitFailureAndRetryReloadsCategories() async throws {
        let source = FilteringFixtureProvider()
        await source.omitGirlsCategory(true)
        let harness = try makeModel(providers: [source])
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        await vm.loadInitialContent()
        XCTAssertNotNil(vm.error)
        XCTAssertTrue(vm.audienceCategories.isEmpty)
        let failedCalls = await source.calls
        XCTAssertTrue(failedCalls.isEmpty, "分类损坏不能降级成无筛选的成功列表")
        await source.omitGirlsCategory(false)
        _ = await vm.retry()
        XCTAssertNil(vm.error)
        XCTAssertEqual(vm.audienceCategories.count, 3)
        XCTAssertEqual(vm.works.count, 1)
    }

    func testBrowserVerificationRetryPreservesTheFailedSearchAndPageAfterSheetCancellation() async throws {
        let source = FilteringFixtureProvider(id: ExternalSourceID.japaneseAsmr)
        let harness = try makeModel(providers: [source], initial: ExternalSourceID.japaneseAsmr)
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        await vm.submit(keyword: "  当前搜索  ")
        let url = try XCTUnwrap(URL(string: "https://japaneseasmr.com/page/4/?s=voice"))
        await source.failNextList(.browserVerificationRequired(sourcePageURL: url))
        vm.pageSize = 40
        await vm.load(page: 4)
        XCTAssertEqual(vm.browserVerificationURL, url)
        XCTAssertEqual(vm.errorTitle, "需要网站验证")
        XCTAssertNil(vm.errorSourcePageURL)
        let failed = await source.lastCall()

        vm.cancelPendingNavigation()
        vm.page = 1
        vm.pageSize = 20
        _ = await vm.retry()
        let retried = await source.lastCall()
        XCTAssertEqual(retried, failed, "验证返回必须重试原失败目标，不能重新搜索第一页")
        XCTAssertEqual(vm.keyword, "当前搜索")
        XCTAssertEqual(vm.page, 4)
        XCTAssertEqual(vm.pageSize, 40)
        XCTAssertNil(vm.browserVerificationURL)
        XCTAssertNil(vm.error)
    }

    func testJapaneseAsmrCombinesCategorySortAndTimeRangeAndNormalizesInvalidRange() async throws {
        let source = FilteringFixtureProvider(id: ExternalSourceID.japaneseAsmr)
        let harness = try makeModel(providers: [source], initial: ExternalSourceID.japaneseAsmr)
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        let sfw = try XCTUnwrap(JapaneseAsmrSourceProvider.categoryDefinitions.first { $0.slug == "rating/sfw" })
        await vm.selectJapaneseAsmrCategory(sfw, keyword: "")
        await vm.selectSortOrder(.mostCommented, keyword: "")
        await vm.selectSortTimeRange(.week, keyword: "")
        let lastCommentCall = await source.lastCall()
        let commentCall = try XCTUnwrap(lastCommentCall)
        XCTAssertEqual(commentCall.category?.slug, "rating/sfw")
        XCTAssertEqual(commentCall.sortOrder, .mostCommented)
        XCTAssertEqual(commentCall.sortTimeRange, .week)

        await vm.selectSortOrder(.mostViewed, keyword: "")
        let lastViewedCall = await source.lastCall()
        let viewedCall = try XCTUnwrap(lastViewedCall)
        XCTAssertEqual(viewedCall.category?.slug, "rating/sfw")
        XCTAssertEqual(viewedCall.sortOrder, .mostViewed)
        XCTAssertEqual(viewedCall.sortTimeRange, .all, "切回不支持本周的观看榜时应自动归零时间范围")

        let year2025 = try XCTUnwrap(ExternalSourceArchiveMonth(year: 2025, month: 11))
        await vm.selectJapaneseAsmrArchiveMonth(year2025, keyword: "")
        let lastArchiveCall = await source.lastCall()
        let archiveCall = try XCTUnwrap(lastArchiveCall)
        XCTAssertNil(archiveCall.category, "年月归档与分类归档应互斥")
        XCTAssertEqual(archiveCall.archiveMonth, year2025)
        XCTAssertEqual(archiveCall.sortOrder, .mostViewed)
        XCTAssertEqual(archiveCall.sortTimeRange, .all)
    }

    func testRefreshCurrentProviderKeepsPageAndInvalidatesOnlySelectedProvider() async throws {
        let primary = FilteringFixtureProvider(id: ExternalSourceID.asmr18Fans)
        let secondary = FilteringFixtureProvider(id: ExternalSourceID.japaneseAsmr)
        let harness = try makeModel(providers: [primary, secondary], initial: ExternalSourceID.asmr18Fans)
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm

        await vm.load(page: 2)
        XCTAssertEqual(vm.page, 2)
        await vm.selectProvider(ExternalSourceID.japaneseAsmr, keyword: "")
        await vm.selectProvider(ExternalSourceID.asmr18Fans, keyword: "")
        XCTAssertEqual(vm.page, 2)

        await vm.refreshCurrentProvider()
        XCTAssertEqual(vm.page, 2, "刷新当前音源应保留当前页码")
        let primaryInvalidations = await primary.invalidations
        let secondaryInvalidations = await secondary.invalidations
        let lastPrimaryCall = await primary.lastCall()
        XCTAssertEqual(primaryInvalidations, 1)
        XCTAssertEqual(secondaryInvalidations, 0, "刷新当前站点不得清除其余外部音源缓存")
        XCTAssertEqual(lastPrimaryCall?.page, 2)
    }

    func testKeywordFilterAppendsOntoEntityWithDeduplicationAndIndependentRemoval() async throws {
        let primary = FilteringFixtureProvider(id: ExternalSourceID.asmr18Fans)
        let secondary = FilteringFixtureProvider(id: ExternalSourceID.japaneseAsmr)
        let harness = try makeModel(providers: [primary, secondary], initial: ExternalSourceID.asmr18Fans)
        defer { harness.defaults.removePersistentDomain(forName: harness.suite) }
        let vm = harness.vm
        await vm.loadInitialContent()

        let entity = primary.entity(.circle, id: 501)
        await vm.selectEntity(entity, keyword: "", preserveKeywordFilters: true)
        XCTAssertEqual(vm.selectedEntity, entity)
        XCTAssertTrue(vm.selectedKeywordFilters.isEmpty)

        // 在社团筛选下进入作品点击标签 -> 保留社团并追加标签
        await vm.appendKeywordFilter(ExternalKeywordFilter(term: "  耳舐め  ", kind: .tag),
                                     keyword: "", preserveEntity: true)
        XCTAssertEqual(vm.keyword, "")
        XCTAssertEqual(vm.selectedEntity, entity)
        XCTAssertEqual(vm.selectedKeywordFilters, [ExternalKeywordFilter(term: "耳舐め", kind: .tag)])
        XCTAssertFalse(vm.isBrowsing)
        let lastCombinedCall = await primary.lastCall()
        let combinedCall = try XCTUnwrap(lastCombinedCall)
        XCTAssertEqual(combinedCall.entity, entity)
        XCTAssertEqual(combinedCall.keyword, "耳舐め")

        await vm.appendKeywordFilter(ExternalKeywordFilter(term: "催眠", kind: .tag),
                                     keyword: "", preserveEntity: true)
        XCTAssertEqual(vm.selectedKeywordFilters, [
            ExternalKeywordFilter(term: "耳舐め", kind: .tag),
            ExternalKeywordFilter(term: "催眠", kind: .tag)
        ])

        // 重复点击同一标签或同一社团（含实体和纯文本创作者）-> 去重，不重复挂载
        await vm.appendKeywordFilter(ExternalKeywordFilter(term: "耳舐め", kind: .tag),
                                     keyword: "", preserveEntity: true)
        await vm.appendKeywordFilter(ExternalKeywordFilter(term: entity.name, kind: .circle),
                                     keyword: "", preserveEntity: true)
        await vm.selectEntity(entity, keyword: "", preserveKeywordFilters: true)
        XCTAssertEqual(vm.selectedKeywordFilters.count, 2)
        XCTAssertEqual(vm.selectedEntity, entity)

        await vm.removeKeywordFilter(ExternalKeywordFilter(term: "耳舐め", kind: .tag), keyword: "")
        XCTAssertEqual(vm.selectedKeywordFilters, [ExternalKeywordFilter(term: "催眠", kind: .tag)])
        XCTAssertEqual(vm.selectedEntity, entity)

        await vm.selectEntity(nil, keyword: "", preserveKeywordFilters: true)
        XCTAssertNil(vm.selectedEntity)
        XCTAssertEqual(vm.selectedKeywordFilters, [ExternalKeywordFilter(term: "催眠", kind: .tag)])

        await vm.selectProvider(ExternalSourceID.japaneseAsmr, keyword: "")
        XCTAssertTrue(vm.selectedKeywordFilters.isEmpty)
        XCTAssertNil(vm.selectedEntity)
    }

    private func makeModel(providers: [FilteringFixtureProvider], initial: String = ExternalSourceID.asmr18Fans,
                           initialEntity: SourceEntityRef? = nil) throws
        -> (vm: ExternalSourcesViewModel, defaults: UserDefaults, suite: String) {
        let suite = "ExternalSourceFilteringTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = ExternalSourcesSettings(defaults: defaults)
        settings.setEnabled(true)
        settings.setSelectedProviderID(initial)
        let registry = ExternalSourceRegistry(settings: settings)
        providers.forEach { registry.register($0) }
        return (ExternalSourcesViewModel(registry: registry, settings: settings,
                                         initialProviderID: initial, initialEntity: initialEntity), defaults, suite)
    }

    private func waitForPendingRequest(_ hasPending: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await hasPending()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let pending = await hasPending()
        guard pending else {
            XCTFail("筛选请求没有进入可控等待状态")
            throw ExternalSourceError.invalidResponse
        }
    }
}

private actor FilteringFixtureProvider: ExternalSourceProvider {
    nonisolated let descriptor: ExternalSourceDescriptor
    private(set) var calls: [ExternalSourceListRequest] = []
    private(set) var invalidations = 0
    private var nextListError: ExternalSourceError?
    private var shouldSuspendNextList = false
    private var shouldSuspendNextCategories = false
    private var shouldOmitGirls = false
    private var pendingList: (ExternalSourceListRequest, CheckedContinuation<ExternalSourcePage<Work>, Error>)?
    private var pendingCategories: CheckedContinuation<[SourceEntityRef], Error>?
    var hasPendingList: Bool { pendingList != nil }
    var hasPendingCategories: Bool { pendingCategories != nil }

    init(id: String = ExternalSourceID.asmr18Fans) {
        let parts = id.split(separator: "|")
        descriptor = ExternalSourceDescriptor(providerID: String(parts[0]), instanceID: String(parts[1]),
            displayName: ExternalSourceID.displayName(for: id), badgeName: ExternalSourceID.badgeName(for: id),
            baseURL: URL(string: "https://filtering.invalid/")!, capabilities: .readOnlyExternal)
    }

    nonisolated func entity(_ taxonomy: ExternalSourceTaxonomy, id: Int, slug: String = "fixture") -> SourceEntityRef {
        SourceEntityRef(descriptor: descriptor, taxonomy: taxonomy, termID: id, name: "\(taxonomy.rawValue)-\(id)", slug: slug)
    }

    func fetchCategories() async throws -> [SourceEntityRef] {
        guard descriptor.identityKey == ExternalSourceID.asmr18Fans else { return [] }
        if shouldSuspendNextCategories {
            shouldSuspendNextCategories = false
            return try await withCheckedThrowingContinuation { pendingCategories = $0 }
        }
        return categoryResponse()
    }

    private func categoryResponse() -> [SourceEntityRef] {
        let categories = [entity(.category, id: 93, slug: "allages"), entity(.category, id: 71, slug: "boys"),
                          entity(.category, id: 82, slug: "girls")]
        return shouldOmitGirls ? categories.filter { $0.slug != "girls" } : categories
    }

    func list(_ request: ExternalSourceListRequest) async throws -> ExternalSourcePage<Work> {
        calls.append(request)
        if ![ExternalSourceID.asmr18Fans, ExternalSourceID.japaneseAsmr].contains(descriptor.identityKey),
           request.category != nil || request.entity != nil || request.sortOrder != .latest {
            throw ExternalSourceError.unsupportedFilter
        }
        if let error = nextListError {
            nextListError = nil
            throw error
        }
        if shouldSuspendNextList {
            shouldSuspendNextList = false
            return try await withCheckedThrowingContinuation { pendingList = (request, $0) }
        }
        return try response(request)
    }

    func lastCall() -> ExternalSourceListRequest? { calls.last }
    func failNextList(_ error: ExternalSourceError = .remoteApplicationError(code: 503, message: "fixture failure")) {
        nextListError = error
    }
    func suspendNextList() { shouldSuspendNextList = true }
    func suspendNextCategories() { shouldSuspendNextCategories = true }
    func omitGirlsCategory(_ value: Bool) { shouldOmitGirls = value }

    func completePendingCategories() throws {
        guard let pending = pendingCategories else { throw ExternalSourceError.invalidResponse }
        pendingCategories = nil
        pending.resume(returning: categoryResponse())
    }

    func completePendingList(failing: Bool) throws {
        guard let pending = pendingList else { throw ExternalSourceError.invalidResponse }
        pendingList = nil
        if failing { pending.1.resume(throwing: ExternalSourceError.invalidResponse) }
        else { pending.1.resume(returning: try response(pending.0)) }
    }

    func invalidateDirectoryCache() async { invalidations += 1 }
    func search(keyword: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        throw ExternalSourceError.invalidResponse
    }
    func fetchWork(ref: SourceWorkRef) async throws -> Work { throw ExternalSourceError.workNotFound }
    func fetchTracks(ref: SourceWorkRef) async throws -> [TrackNode] { throw ExternalSourceError.mediaNotFound }
    func resolveMedia(track: SourceTrackRef) async throws -> ResolvedExternalMedia { throw ExternalSourceError.mediaNotFound }

    private func response(_ request: ExternalSourceListRequest) throws -> ExternalSourcePage<Work> {
        let key = "\(request.keyword)/\(request.category?.id ?? "all")/\(request.entity?.id ?? "all")/\(request.sortOrder.rawValue)/\(request.page)"
        let work = try Work(id: 0, title: key, sourceMount: SourceMountIdentity(
            providerID: descriptor.providerID, instanceID: descriptor.instanceID, rawWorkKey: key,
            catalogRJ: nil, sourcePageURL: nil, coverURL: nil))
        return ExternalSourcePage(items: [work], page: request.page, pageSize: request.pageSize, totalCount: 900)
    }
}
