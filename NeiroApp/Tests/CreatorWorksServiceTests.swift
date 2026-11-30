import XCTest
@testable import Neiro

/// 验证关联作品开关的默认值、持久化与损坏值恢复。
@MainActor
final class RelatedWorksDisplaySettingsTests: XCTestCase {

    func testDefaultsAllTrue() {
        let defaults = isolatedDefaults()
        let settings = RelatedWorksDisplaySettings(defaults: defaults)
        XCTAssertTrue(settings.showSimilarWorks, "首次安装默认显示相似作品")
        XCTAssertTrue(settings.showCircleWorks, "首次安装默认显示同社团作品")
        XCTAssertTrue(settings.showVoiceActorWorks, "首次安装默认显示同声优作品")
    }

    func testPersistAndReload() throws {
        let suite = "neiro.test.related.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = RelatedWorksDisplaySettings(defaults: defaults)
        settings.setShowSimilarWorks(false)
        settings.setShowCircleWorks(false)
        settings.setShowVoiceActorWorks(false)

        let reload = RelatedWorksDisplaySettings(defaults: UserDefaults(suiteName: suite)!)
        XCTAssertFalse(reload.showSimilarWorks)
        XCTAssertFalse(reload.showCircleWorks)
        XCTAssertFalse(reload.showVoiceActorWorks)
    }

    func testToggleIndividualPersistence() throws {
        let suite = "neiro.test.related.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = RelatedWorksDisplaySettings(defaults: defaults)
        settings.setShowCircleWorks(false)

        let reload = RelatedWorksDisplaySettings(defaults: UserDefaults(suiteName: suite)!)
        XCTAssertFalse(reload.showCircleWorks)
        XCTAssertTrue(reload.showSimilarWorks)
        XCTAssertTrue(reload.showVoiceActorWorks)
    }

    func testCorruptValueFallsBackToDefault() {
        let suite = "neiro.test.related.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        // 写入非 Bool 损毁值模拟存储损坏。
        defaults.set("corrupt", forKey: "neiro.relatedWorks.showCircle")
        let settings = RelatedWorksDisplaySettings(defaults: defaults)
        XCTAssertTrue(settings.showCircleWorks, "损毁值应回退默认 true")
        XCTAssertTrue(settings.showSimilarWorks)
        XCTAssertTrue(settings.showVoiceActorWorks)
    }

    private func isolatedDefaults() -> UserDefaults {
        UserDefaults(suiteName: "neiro.test.related.\(UUID().uuidString)")!
    }
}

/// 创作者关联作品服务测试：社团分页与多声优合并、去重、失败保旧、取消及并发上限。
/// 门闩控制在飞请求，覆盖页码回滚、加载互斥和迟到响应隔离。
@MainActor
final class CreatorWorksServiceTests: XCTestCase {

    // MARK: - 基础加载与排除/去重

    func testLoadCircleAndVoiceActors() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setCirclePage(10, page: 1, works: try works(101, 102))
        await stub.setVaPage("a", page: 1, works: try works(201, 202))
        await stub.setVaPage("b", page: 1, works: try works(301))
        let service = makeService(stub: stub)

        await service.load(workID: 1, circleId: 10, vas: try vas("a", "b"), excludeWorkID: 1)

        let st = service.state(for: 1)
        XCTAssertEqual(st.state, .loaded)
        XCTAssertEqual(st.vaOrder, ["a", "b"], "应记录原始 VA 顺序")
        XCTAssertEqual(st.circle.works.map(\.id), [101, 102])
        XCTAssertEqual(st.voiceActors["a"]?.works.map(\.id), [201, 202])
        XCTAssertEqual(st.voiceActors["b"]?.works.map(\.id), [301])
    }

    func testExcludeCurrentWorkIDEverywhere() async throws {
        let stub = SourceStub(gate: nil)
        // 当前作品 id=1 出现在社团与各 VA 源中，应被全部排除。
        await stub.setCirclePage(10, page: 1, works: try works(1, 101))
        await stub.setVaPage("a", page: 1, works: try works(1, 201))
        await stub.setVaPage("b", page: 1, works: try works(1, 301))
        let service = makeService(stub: stub)

        await service.load(workID: 1, circleId: 10, vas: try vas("a", "b"), excludeWorkID: 1)

        let st = service.state(for: 1)
        XCTAssertFalse(st.circle.works.contains { $0.id == 1 }, "社团源应排除当前作品")
        XCTAssertFalse(st.vaMerged.contains { $0.id == 1 }, "VA 合并应排除当前作品")
        XCTAssertEqual(st.circle.works.map(\.id), [101])
        XCTAssertEqual(st.vaMerged.map(\.id), [201, 301])
    }

    func testDedupWithinSourceAndAcrossVoiceActors() async throws {
        let stub = SourceStub(gate: nil)
        // 社团源内重复 101；VA a 与 b 都含 302（跨 VA 去重）。
        await stub.setCirclePage(10, page: 1, works: try works(101, 101, 102))
        await stub.setVaPage("a", page: 1, works: try works(301, 302))
        await stub.setVaPage("b", page: 1, works: try works(302, 304))
        let service = makeService(stub: stub)

        await service.load(workID: 1, circleId: 10, vas: try vas("a", "b"), excludeWorkID: 1)

        let st = service.state(for: 1)
        XCTAssertEqual(st.circle.works.map(\.id), [101, 102], "社团源内应去重")
        // 合并时跳过跨声优重复项，保持输入源的轮流取用顺序。
        XCTAssertEqual(st.vaMerged.map(\.id), [301, 302, 304], "跨 VA 应去重且按原序 round-robin")
    }

    func testRoundRobinPreservesVaOrderAndHandlesUnequalLengths() async throws {
        let stub = SourceStub(gate: nil)
        // a 较长，b 较短；round-robin 按 [a,b] 原序交错，b 取尽后 a 继续。
        await stub.setVaPage("a", page: 1, works: try works(301, 302, 303))
        await stub.setVaPage("b", page: 1, works: try works(304))
        let service = makeService(stub: stub)

        await service.load(workID: 1, circleId: nil, vas: try vas("a", "b"), excludeWorkID: 1)

        let st = service.state(for: 1)
        XCTAssertEqual(st.vaMerged.map(\.id), [301, 304, 302, 303])
        XCTAssertEqual(st.vaOrder, ["a", "b"])
    }

    func testVaOrderFollowsInputNotResponse() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setVaPage("z", page: 1, works: try works(901))
        await stub.setVaPage("a", page: 1, works: try works(902))
        // 输入顺序 z 在前；合并应按 z,a 交错，不按字母序。
        let service = makeService(stub: stub)
        await service.load(workID: 1, circleId: nil, vas: try vas("z", "a"), excludeWorkID: 1)
        let st = service.state(for: 1)
        XCTAssertEqual(st.vaMerged.map(\.id), [901, 902])
        XCTAssertEqual(st.vaOrder, ["z", "a"])
    }

    // MARK: - 单源失败容错

    func testSingleSourceFailureTolerated() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setCirclePage(10, page: 1, works: try works(101))
        await stub.setVaError("a", transportError())
        await stub.setVaPage("b", page: 1, works: try works(201))
        let service = makeService(stub: stub)

        await service.load(workID: 1, circleId: 10, vas: try vas("a", "b"), excludeWorkID: 1)

        let st = service.state(for: 1)
        XCTAssertEqual(st.state, .loaded, "部分成功应 loaded")
        XCTAssertEqual(st.circle.works.map(\.id), [101])
        XCTAssertNotNil(st.voiceActors["a"]?.error, "失败 VA 应记错误")
        XCTAssertTrue((st.voiceActors["a"]?.works ?? []).isEmpty, "首次失败 VA 无旧数据")
        XCTAssertEqual(st.voiceActors["b"]?.works.map(\.id), [201])
        XCTAssertEqual(st.vaMerged.map(\.id), [201], "失败 VA 不贡献合并结果")
    }

    func testCircleFailureToleratedWithVaSuccess() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setCircleError(transportError())
        await stub.setVaPage("a", page: 1, works: try works(201))
        let service = makeService(stub: stub)

        await service.load(workID: 1, circleId: 10, vas: try vas("a"), excludeWorkID: 1)

        let st = service.state(for: 1)
        XCTAssertEqual(st.state, .loaded, "部分成功应 loaded")
        XCTAssertNotNil(st.circle.error)
        XCTAssertTrue(st.circle.works.isEmpty)
        XCTAssertEqual(st.vaMerged.map(\.id), [201])
    }

    // MARK: - 失败保留旧数据

    func testFailurePreservesOldWorksAndSetsErrorState() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setCirclePage(10, page: 1, works: try works(101))
        await stub.setVaPage("a", page: 1, works: try works(201))
        let service = makeService(stub: stub)

        await service.load(workID: 1, circleId: 10, vas: try vas("a"), excludeWorkID: 1)
        var st = service.state(for: 1)
        XCTAssertEqual(st.state, .loaded)
        XCTAssertEqual(st.circle.works.map(\.id), [101])
        XCTAssertEqual(st.vaMerged.map(\.id), [201])

        await stub.setCircleError(transportError())
        await stub.setVaError("a", transportError())
        await service.load(workID: 1, circleId: 10, vas: try vas("a"), excludeWorkID: 1)

        st = service.state(for: 1)
        if case .error = st.state {
        } else {
            XCTFail("全部失败且有旧数据应整体 .error，实际 \(st.state)")
        }
        XCTAssertEqual(st.circle.works.map(\.id), [101], "失败应保留旧社团作品")
        XCTAssertEqual(st.vaMerged.map(\.id), [201], "失败应保留旧 VA 合并")
        XCTAssertNotNil(st.circle.error)
        XCTAssertNotNil(st.voiceActors["a"]?.error)
    }

    // MARK: - 取消与迟到响应

    func testCancelDiscardsLateResponse() async throws {
        let gate = Gate()
        let stub = SourceStub(gate: gate)
        await stub.setCirclePage(10, page: 1, works: try works(101))
        await stub.setVaPage("a", page: 1, works: try works(201))
        let service = makeService(stub: stub)

        // arm 后启动加载，请求在 gate 处挂起（在飞）。
        let voiceActors = try vas("a")
        await gate.arm()
        async let loadTask: Void = service.load(workID: 1, circleId: 10, vas: voiceActors, excludeWorkID: 1)
        do {
            try await waitForCondition { await gate.entered >= 1 }
            XCTAssertTrue(service.isLoading(1), "加载中应为 loading")

            // 取消：递增 generation，loading 回退 idle（无曾成功）。
            service.cancel(workID: 1)
            XCTAssertFalse(service.isLoading(1), "cancel 后应脱离 loading")
            let stAfterCancel = service.state(for: 1)
            XCTAssertNotEqual(stAfterCancel.state, .loading)

            // 释放 gate，让被取消的请求完成；其结果应被 generation 丢弃，不覆盖状态。
            await gate.releaseAll()
            await loadTask

            let st = service.state(for: 1)
            XCTAssertEqual(st.state, stAfterCancel.state, "迟到响应不应覆盖 cancel 后的状态")
            XCTAssertTrue(st.vaMerged.isEmpty, "迟到响应不应写入合并结果")
            XCTAssertTrue(st.circle.works.isEmpty, "迟到响应不应写入社团作品")
        } catch {
            // 超时清理：释放门闩并等待在飞任务，避免挂起后再抛出。
            await gate.releaseAll()
            await loadTask
            throw error
        }
    }

    func testReloadingAfterCancelCommitsFreshResponse() async throws {
        let gate = Gate()
        let stub = SourceStub(gate: gate)
        await stub.setCirclePage(10, page: 1, works: try works(101))
        let service = makeService(stub: stub)

        await gate.arm()
        async let first: Void = service.load(workID: 1, circleId: 10, vas: [], excludeWorkID: 1)
        do {
            try await waitForCondition { await gate.entered >= 1 }
            service.cancel(workID: 1)
            await gate.releaseAll()
            await first
        } catch {
            await gate.releaseAll()
            await first
            throw error
        }

        // 取消后复用同一服务，新一轮结果仍须正常提交。
        await stub.setCirclePage(10, page: 1, works: try works(202))
        await service.load(workID: 1, circleId: 10, vas: [], excludeWorkID: 1)
        let st = service.state(for: 1)
        XCTAssertEqual(st.state, .loaded)
        XCTAssertEqual(st.circle.works.map(\.id), [202])
    }

    // MARK: - 并发上限

    func testConcurrencyCapHoldsAtThree() async throws {
        let gate = Gate()
        let stub = SourceStub(gate: gate)
        await stub.setCirclePage(10, page: 1, works: try works(101))
        await stub.setVaPage("a", page: 1, works: try works(201))
        await stub.setVaPage("b", page: 1, works: try works(202))
        await stub.setVaPage("c", page: 1, works: try works(203))
        await stub.setVaPage("d", page: 1, works: try works(204))
        let service = makeService(stub: stub)

        // 5 源（1 社团 + 4 VA），并发上限 3。
        let voiceActors = try vas("a", "b", "c", "d")
        await gate.arm()
        async let loadTask: Void = service.load(workID: 1, circleId: 10,
                                                vas: voiceActors, excludeWorkID: 1)
        do {
            // 等到恰好 3 个源进入 gate；第 4、5 个应被并发上限挡在 limiter，未进入 gate。
            try await waitForCondition { await gate.entered >= 3 }
            let enteredPeak = await gate.entered
            XCTAssertEqual(enteredPeak, 3, "并发上限应阻止第 4 个源进入 gate")
            let maxBefore = await stub.maxConcurrent
            XCTAssertEqual(maxBefore, 3, "在飞并发不应超过 3")

            await gate.releaseAll()
            await loadTask

            let maxAfter = await stub.maxConcurrent
            XCTAssertEqual(maxAfter, 3, "全程在飞并发不应超过 3")

            let st = service.state(for: 1)
            XCTAssertEqual(st.state, .loaded)
            let circleCalls = await stub.circleCallCount
            XCTAssertEqual(circleCalls, 1)
            let vaCalls = await stub.vaCallCount
            XCTAssertEqual(vaCalls["a"], 1)
            XCTAssertEqual(vaCalls["b"], 1)
            XCTAssertEqual(vaCalls["c"], 1)
            XCTAssertEqual(vaCalls["d"], 1)
        } catch {
            await gate.releaseAll()
            await loadTask
            throw error
        }
    }

    func testNoSourcesResultsInLoadedEmpty() async throws {
        let stub = SourceStub(gate: nil)
        let service = makeService(stub: stub)
        // 无社团、无 VA：直接 loaded 空态，不发起请求。
        await service.load(workID: 1, circleId: nil, vas: [], excludeWorkID: 1)
        let st = service.state(for: 1)
        XCTAssertEqual(st.state, .loaded)
        XCTAssertTrue(st.circle.works.isEmpty)
        XCTAssertTrue(st.vaMerged.isEmpty)
        let circleCalls = await stub.circleCallCount
        XCTAssertEqual(circleCalls, 0)
    }

    // MARK: - 社团标准分页

    func testCompleteCircleCatalogAccumulatesPagesWithoutChangingListPage() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setCirclePage(77, page: 1, works: try works(701, 702), totalCount: 4, pageSize: 2)
        await stub.setCirclePage(77, page: 2, works: try works(702, 703), totalCount: 4, pageSize: 2)
        await stub.markStrictCirclePagination(77)
        let service = makeService(stub: stub)

        let catalog = await service.loadCompleteCircleCatalog(circleID: 77)
        XCTAssertTrue(catalog.isComplete)
        XCTAssertEqual(catalog.totalCount, 4)
        XCTAssertEqual(catalog.works.map(\.id), [701, 702, 703])
        XCTAssertEqual(catalog.nextPage, 2)
        XCTAssertEqual(service.state(for: 999).circle.works, [], "catalog must not mutate the per-detail list state")
        let calls = await stub.circleRequestedSizes[77]
        XCTAssertEqual(calls, [40, 2], "后续页应遵循服务端返回的 pageSize")

        let cached = await service.loadCompleteCircleCatalog(circleID: 77)
        XCTAssertTrue(cached.isComplete)
        let callsAfterCache = await stub.circleRequestedSizes[77]
        XCTAssertEqual(callsAfterCache, [40, 2], "completed catalog must be cached by circle ID")
    }

    func testCompleteCircleCatalogRetainsPartialResultsAndRetriesFailedPage() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setCirclePage(78, page: 1, works: try works(801), totalCount: 3, pageSize: 1)
        await stub.setCirclePage(78, page: 2, works: try works(802), totalCount: 3, pageSize: 1)
        await stub.setCirclePage(78, page: 3, works: try works(803), totalCount: 3, pageSize: 1)
        await stub.markStrictCirclePagination(78)
        await stub.setCircleErrorPage(78, 2, transportError())
        let service = makeService(stub: stub)

        let partial = await service.loadCompleteCircleCatalog(circleID: 78)
        XCTAssertFalse(partial.isComplete)
        XCTAssertNotNil(partial.error)
        XCTAssertEqual(partial.works.map(\.id), [801])
        XCTAssertEqual(partial.nextPage, 2)

        await stub.clearCircleErrorPage(78, 2)
        let recovered = await service.loadCompleteCircleCatalog(circleID: 78)
        XCTAssertTrue(recovered.isComplete)
        XCTAssertEqual(recovered.works.map(\.id), [801, 802, 803])
    }

    func testGoToCirclePageReplacesCurrentPage() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setCirclePage(10, page: 1, works: try works(101, 102), totalCount: 4, pageSize: 2)
        await stub.setCirclePage(10, page: 2, works: try works(103, 104), totalCount: 4, pageSize: 2)
        let service = makeService(stub: stub)

        await service.load(workID: 1, circleId: 10, vas: [], excludeWorkID: 1)
        var st = service.state(for: 1)
        XCTAssertEqual(st.circle.works.map(\.id), [101, 102])
        XCTAssertEqual(st.circle.currentPage, 1)

        await service.goToCirclePage(workID: 1, circleId: 10, page: 2, excludeWorkID: 1)
        st = service.state(for: 1)
        XCTAssertEqual(st.state, .loaded)
        XCTAssertEqual(st.circle.works.map(\.id), [103, 104], "翻页应替换当前页作品")
        XCTAssertEqual(st.circle.currentPage, 2)
        XCTAssertNil(st.circle.error)
    }

    func testGoToCirclePageFailureRollsBackPageAndKeepsOldWorks() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setCirclePage(10, page: 1, works: try works(101, 102), totalCount: 4, pageSize: 2)
        await stub.setCircleErrorPage(10, 2, transportError())
        let service = makeService(stub: stub)

        await service.load(workID: 1, circleId: 10, vas: [], excludeWorkID: 1)
        await service.goToCirclePage(workID: 1, circleId: 10, page: 2, excludeWorkID: 1)

        let st = service.state(for: 1)
        if case .error = st.state {
            // 翻页失败应整体 error（旧列表 + 错误 banner）。
        } else {
            XCTFail("社团翻页失败应整体 .error，实际 \(st.state)")
        }
        XCTAssertEqual(st.circle.currentPage, 1, "失败应回滚页码到先前值")
        XCTAssertEqual(st.circle.works.map(\.id), [101, 102], "失败应保留旧页作品")
        XCTAssertNotNil(st.circle.error, "失败 error 应可见")
    }

    func testChangeCirclePageSizeReloadsFromFirstPage() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setCirclePage(10, page: 1, works: try works(101, 102), totalCount: 4, pageSize: 2)
        let service = makeService(stub: stub)

        await service.load(workID: 1, circleId: 10, vas: [], excludeWorkID: 1)
        var st = service.state(for: 1)
        XCTAssertEqual(st.circle.works.map(\.id), [101, 102])
        XCTAssertEqual(st.circle.pageSize, 2)

        await stub.setCirclePage(10, page: 1, works: try works(101, 102, 103, 104), totalCount: 4, pageSize: 4)
        await service.changeCirclePageSize(workID: 1, circleId: 10, pageSize: 4, excludeWorkID: 1)
        st = service.state(for: 1)
        XCTAssertEqual(st.state, .loaded)
        XCTAssertEqual(st.circle.currentPage, 1, "pageSize 变化应回第 1 页")
        XCTAssertEqual(st.circle.pageSize, 4)
        XCTAssertEqual(st.circle.works.map(\.id), [101, 102, 103, 104], "应以新 pageSize 重载第 1 页")
        let requestedSizes = await stub.circleRequestedSizes
        XCTAssertEqual(requestedSizes[10], [20, 4])
    }

    func testChangeCirclePageSizeFailureRollsBackPagePageSizeWorks() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setCirclePage(10, page: 1, works: try works(101, 102), totalCount: 4, pageSize: 2)
        let service = makeService(stub: stub)

        await service.load(workID: 1, circleId: 10, vas: [], excludeWorkID: 1)
        var st = service.state(for: 1)
        XCTAssertEqual(st.circle.works.map(\.id), [101, 102])
        XCTAssertEqual(st.circle.pageSize, 2)

        // 初始 load 完成后，设置 page1 抛错，使 changeCirclePageSize 的第二次 page1 fetch 失败。
        await stub.setCircleErrorPage(10, 1, transportError())

        await service.changeCirclePageSize(workID: 1, circleId: 10, pageSize: 4, excludeWorkID: 1)

        st = service.state(for: 1)
        if case .error = st.state {
        } else {
            XCTFail("changeCirclePageSize 失败应整体 .error，实际 \(st.state)")
        }
        XCTAssertEqual(st.circle.pageSize, 2, "失败应原子回滚 pageSize 到操作前旧值（不出现旧数据配新 size）")
        XCTAssertEqual(st.circle.currentPage, 1, "失败应原子回滚 currentPage 到操作前旧值")
        XCTAssertEqual(st.circle.works.map(\.id), [101, 102], "失败应原子回滚 works 到操作前旧页")
        XCTAssertNotNil(st.circle.error, "失败 error 应可见")
    }

    func testChangeCirclePageSizeNoOpDuringLoading() async throws {
        let gate = Gate()
        let stub = SourceStub(gate: gate)
        await stub.setCirclePage(10, page: 1, works: try works(101, 102), totalCount: 4, pageSize: 2)
        let service = makeService(stub: stub)

        // arm 后启动初始 load，请求在 gate 处挂起（loading 中）。
        await gate.arm()
        async let loadTask: Void = service.load(workID: 1, circleId: 10, vas: [], excludeWorkID: 1)
        do {
            try await waitForCondition { await gate.entered >= 1 }
            XCTAssertTrue(service.isLoading(1), "初始加载应为 loading")

            // loading 中调用 changeCirclePageSize 应 no-op：不递增 generation、不发起请求、不改状态。
            await service.changeCirclePageSize(workID: 1, circleId: 10, pageSize: 4, excludeWorkID: 1)
            XCTAssertTrue(service.isLoading(1), "loading 中 changePageSize 应 no-op，仍 loading")

            await gate.releaseAll()
            await loadTask

            // 初始 load 正常完成，pageSize 仍为 2（changePageSize 被 no-op 跳过）。
            let st = service.state(for: 1)
            XCTAssertEqual(st.state, .loaded)
            XCTAssertEqual(st.circle.pageSize, 2, "changePageSize no-op 不应改变 pageSize")
            XCTAssertEqual(st.circle.works.map(\.id), [101, 102])
            let circleCalls = await stub.circleCallCount
            XCTAssertEqual(circleCalls, 1, "changePageSize no-op 不应额外发起社团请求")
        } catch {
            await gate.releaseAll()
            await loadTask
            throw error
        }
    }

    // MARK: - 声优真实服务端分页

    func testVoiceActorDirectJumpOnlyRequestsSelectedSourceAndPreservesPreview() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setVaPage("a", page: 1, works: try works(201, 202), totalCount: 8, pageSize: 2)
        await stub.setVaPage("a", page: 4, works: try works(207, 208), totalCount: 8, pageSize: 2)
        await stub.setVaPage("b", page: 1, works: try works(201, 301), totalCount: 10, pageSize: 2)
        let service = makeService(stub: stub)
        await service.load(workID: 1, circleId: nil, vas: try vas("a", "b"), excludeWorkID: 1)
        let preview = service.state(for: 1).vaMerged

        await service.goToVoiceActorPage(workID: 1, vaId: "a", page: 4, excludeWorkID: 1)

        let st = service.state(for: 1)
        XCTAssertEqual(st.voiceActors["a"]?.works.map(\.id), [207, 208])
        XCTAssertEqual(st.voiceActors["a"]?.currentPage, 4)
        XCTAssertEqual(st.voiceActors["a"]?.totalPages, 4)
        XCTAssertEqual(st.voiceActors["b"]?.currentPage, 1)
        XCTAssertEqual(st.vaMerged, preview, "详情保留首次多声优去重预览")
        let calls = await stub.vaCallCount
        XCTAssertEqual(calls["a"], 2, "跳转末页只请求目标页，不预加载中间页")
        XCTAssertEqual(calls["b"], 1, "未选中声优不应额外请求")
        XCTAssertTrue(service.hasMoreVoiceActorWorks(1))
    }

    func testVoiceActorPageDeduplicatesAndRetainsServerTotalWhenExcludedPageIsEmpty() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setVaPage("a", page: 1, works: try works(1, 1), totalCount: 6, pageSize: 2)
        await stub.setVaPage("a", page: 2, works: try works(202, 202), totalCount: 6, pageSize: 2)
        let service = makeService(stub: stub)
        await service.load(workID: 1, circleId: nil, vas: try vas("a"), excludeWorkID: 1)
        XCTAssertTrue(service.state(for: 1).voiceActors["a"]!.works.isEmpty)
        XCTAssertEqual(service.state(for: 1).voiceActors["a"]?.totalPages, 3)
        await service.goToVoiceActorPage(workID: 1, vaId: "a", page: 2, excludeWorkID: 1)
        XCTAssertEqual(service.state(for: 1).voiceActors["a"]?.works.map(\.id), [202])
        XCTAssertEqual(service.state(for: 1).voiceActors["a"]?.totalCount, 6)
    }

    func testVoiceActorFailureRetainsPageSizeWorksAndRetryCanRecover() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setVaPage("a", page: 1, works: try works(201, 202), totalCount: 8, pageSize: 2)
        await stub.setVaPage("a", page: 2, works: try works(203, 204), totalCount: 8, pageSize: 2)
        let service = makeService(stub: stub)
        await service.load(workID: 1, circleId: nil, vas: try vas("a"), excludeWorkID: 1)
        await service.goToVoiceActorPage(workID: 1, vaId: "a", page: 2, excludeWorkID: 1)
        await stub.setVaErrorPage("a", 1, transportError())
        await service.changeVoiceActorPageSize(workID: 1, vaId: "a", pageSize: 40, excludeWorkID: 1)
        let failed = service.state(for: 1).voiceActors["a"]!
        XCTAssertEqual(failed.currentPage, 2)
        XCTAssertEqual(failed.pageSize, 2)
        XCTAssertEqual(failed.works.map(\.id), [203, 204])
        XCTAssertNotNil(failed.error)
        await service.goToVoiceActorPage(workID: 1, vaId: "a", page: 2, excludeWorkID: 1)
        XCTAssertNil(service.state(for: 1).voiceActors["a"]?.error)
        XCTAssertEqual(service.state(for: 1).state, .loaded)
    }

    func testVoiceActorCancelDiscardsLatePageAndKeepsCommittedPagination() async throws {
        let gate = Gate()
        let stub = SourceStub(gate: gate)
        await stub.setVaPage("a", page: 1, works: try works(201, 202), totalCount: 6, pageSize: 2)
        await stub.setVaPage("a", page: 2, works: try works(203, 204), totalCount: 6, pageSize: 2)
        let service = makeService(stub: stub)
        await service.load(workID: 1, circleId: nil, vas: try vas("a"), excludeWorkID: 1)
        await gate.arm()
        async let paging: Void = service.goToVoiceActorPage(workID: 1, vaId: "a", page: 2, excludeWorkID: 1)
        do {
            try await waitForCondition { await gate.entered >= 1 }
            service.cancel(workID: 1)
            XCTAssertEqual(service.state(for: 1).voiceActors["a"]?.currentPage, 1)
            await gate.releaseAll()
            await paging
            XCTAssertEqual(service.state(for: 1).voiceActors["a"]?.works.map(\.id), [201, 202])
            XCTAssertEqual(service.state(for: 1).state, .loaded)
        } catch {
            await gate.releaseAll()
            await paging
            throw error
        }
    }

    func testVoiceActorFirstPageRetryAddsRecoveredSourceToDerivedPreview() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setVaPage("a", page: 1, works: try works(201, 202), totalCount: 2, pageSize: 20)
        await stub.setVaPage("b", page: 1, works: try works(301, 201, 1), totalCount: 3, pageSize: 20)
        await stub.setVaErrorPage("b", 1, transportError())
        let service = makeService(stub: stub)
        await service.load(workID: 1, circleId: nil, vas: try vas("a", "b"), excludeWorkID: 1)
        XCTAssertEqual(service.state(for: 1).vaMerged.map(\.id), [201, 202])
        XCTAssertNotNil(service.state(for: 1).voiceActors["b"]?.error)

        await stub.clearVaErrorPage("b", 1)
        await service.goToVoiceActorPage(workID: 1, vaId: "b", page: 1, excludeWorkID: 1)

        let st = service.state(for: 1)
        XCTAssertNil(st.voiceActors["b"]?.error)
        XCTAssertEqual(st.voiceActors["b"]?.firstPageWorks.map(\.id), [301, 201])
        XCTAssertEqual(st.vaMerged.map(\.id), [201, 301, 202], "恢复的第一页应参与原序交错去重预览")
        let requestedSizes = await stub.vaRequestedSizes
        XCTAssertEqual(requestedSizes["a"], [20])
        XCTAssertEqual(requestedSizes["b"], [20, 20])
    }

    func testVoiceActorRefreshFailureAfterPageFourRetainsFirstPagePreview() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setVaPage("a", page: 1, works: try works(201, 202), totalCount: 8, pageSize: 2)
        await stub.setVaPage("a", page: 4, works: try works(207, 208), totalCount: 8, pageSize: 2)
        await stub.setVaPage("b", page: 1, works: try works(301, 302), totalCount: 2, pageSize: 20)
        let service = makeService(stub: stub)
        await service.load(workID: 1, circleId: nil, vas: try vas("a", "b"), excludeWorkID: 1)
        await service.goToVoiceActorPage(workID: 1, vaId: "a", page: 4, excludeWorkID: 1)
        await stub.setVaErrorPage("a", 1, transportError())
        await stub.setVaPage("b", page: 1, works: try works(303, 201), totalCount: 2, pageSize: 20)

        await service.load(workID: 1, circleId: nil, vas: try vas("a", "b"), excludeWorkID: 1)

        let st = service.state(for: 1)
        XCTAssertEqual(st.voiceActors["a"]?.currentPage, 4)
        XCTAssertEqual(st.voiceActors["a"]?.works.map(\.id), [207, 208])
        XCTAssertEqual(st.voiceActors["a"]?.firstPageWorks.map(\.id), [201, 202])
        XCTAssertNotNil(st.voiceActors["a"]?.error)
        XCTAssertEqual(st.vaMerged.map(\.id), [201, 303, 202], "失败来源保留第一页，成功来源更新；不得混入第4页")
        let requestedSizes = await stub.vaRequestedSizes
        XCTAssertEqual(requestedSizes["a"], [20, 2, 20])
        XCTAssertEqual(requestedSizes["b"], [20, 20])
    }

    func testVoiceActorPageSizeChangeCommitsServerSizeAndResetsPage() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setVaPage("a", page: 1, works: try works(201), totalCount: 40, pageSize: 20)
        let service = makeService(stub: stub)
        await service.load(workID: 1, circleId: nil, vas: try vas("a"), excludeWorkID: 1)
        await stub.setVaPage("a", page: 1, works: try works(201, 202), totalCount: 40, pageSize: 40)
        await service.changeVoiceActorPageSize(workID: 1, vaId: "a", pageSize: 40, excludeWorkID: 1)
        XCTAssertEqual(service.state(for: 1).voiceActors["a"]?.pageSize, 40)
        XCTAssertEqual(service.state(for: 1).voiceActors["a"]?.totalPages, 1)
        XCTAssertEqual(service.state(for: 1).voiceActors["a"]?.currentPage, 1)
        let requestedSizes = await stub.vaRequestedSizes
        XCTAssertEqual(requestedSizes["a"], [20, 40], "条数必须透传到请求边界")
    }

    func testSimilarPageSizeFailurePreservesOldPageAndResults() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setCirclePage(1, page: 1, works: try works(201), totalCount: 6, pageSize: 2)
        await stub.setCirclePage(1, page: 2, works: try works(202), totalCount: 6, pageSize: 2)
        let service = SimilarWorksService(fetchWorks: { id, page, size in try await stub.fetchCircle(id, page: page, pageSize: size) }, coverURL: { _ in nil })
        await service.loadFirst(workID: 1, excludeWorkID: 1)
        await service.goToPage(workID: 1, page: 2, excludeWorkID: 1)
        await stub.setCircleErrorPage(1, 1, transportError())
        await service.changePageSize(workID: 1, size: 40, excludeWorkID: 1)
        let st = service.state(for: 1)
        XCTAssertEqual(st.currentPage, 2)
        XCTAssertEqual(st.pageSize, 2)
        XCTAssertEqual(st.works.map(\.id), [202])
        guard case .error = st.state else { return XCTFail("失败必须对用户可见") }
        let requestedSizes = await stub.circleRequestedSizes
        XCTAssertEqual(requestedSizes[1], [20, 2, 40], "失败请求也必须使用用户指定的新条数")
    }

    func testSimilarCancellationDiscardsLatePageAndKeepsOldSize() async throws {
        let gate = Gate()
        let stub = SourceStub(gate: gate)
        await stub.setCirclePage(1, page: 1, works: try works(201), totalCount: 6, pageSize: 2)
        let service = SimilarWorksService(fetchWorks: { id, page, size in try await stub.fetchCircle(id, page: page, pageSize: size) }, coverURL: { _ in nil })
        await service.loadFirst(workID: 1, excludeWorkID: 1)
        await stub.setCirclePage(1, page: 1, works: try works(202, 203), totalCount: 6, pageSize: 40)
        await gate.arm()
        async let paging: Void = service.changePageSize(workID: 1, size: 40, excludeWorkID: 1)
        do {
            try await waitForCondition { await gate.entered >= 1 }
            service.cancel(workID: 1)
            await gate.releaseAll()
            await paging
            XCTAssertEqual(service.state(for: 1).pageSize, 2)
            XCTAssertEqual(service.state(for: 1).works.map(\.id), [201])
            XCTAssertEqual(service.state(for: 1).state, .loaded)
        } catch {
            await gate.releaseAll()
            await paging
            throw error
        }
    }

    // MARK: - 服务端排序与字幕筛选

    func testApplyCircleFilterForwardsFilterResetsPagePreservesAcrossPagingAndKeepsFirstPageWorks() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setCirclePage(10, page: 1, works: try works(101, 102), totalCount: 4, pageSize: 2)
        await stub.setCirclePage(10, page: 2, works: try works(103, 104), totalCount: 4, pageSize: 2)
        let service = makeFilteredService(stub: stub)

        await service.load(workID: 1, circleId: 10, vas: [], excludeWorkID: 1)
        await service.goToCirclePage(workID: 1, circleId: 10, page: 2, excludeWorkID: 1)
        XCTAssertEqual(service.state(for: 1).circle.currentPage, 2)
        XCTAssertEqual(service.state(for: 1).circle.firstPageWorks.map(\.id), [101, 102])

        let customFilter = CreatorWorksService.Filter(order: .dlCount, sort: .asc, subtitle: true)
        await stub.setCirclePage(10, page: 1, works: try works(105, 106), totalCount: 4, pageSize: 2)
        await stub.setCirclePage(10, page: 2, works: try works(107, 108), totalCount: 4, pageSize: 2)
        await service.applyCircleFilter(workID: 1, circleId: 10, filter: customFilter, excludeWorkID: 1)

        var st = service.state(for: 1)
        XCTAssertEqual(st.state, .loaded)
        XCTAssertEqual(st.circle.currentPage, 1)
        XCTAssertEqual(st.circle.filter, customFilter)
        XCTAssertEqual(st.circle.works.map(\.id), [105, 106])
        XCTAssertEqual(st.circle.firstPageWorks.map(\.id), [101, 102], "非默认筛选不得覆盖详情预览第一页")

        await service.goToCirclePage(workID: 1, circleId: 10, page: 2, excludeWorkID: 1)
        st = service.state(for: 1)
        XCTAssertEqual(st.circle.currentPage, 2)
        XCTAssertEqual(st.circle.filter, customFilter)
        XCTAssertEqual(st.circle.works.map(\.id), [107, 108])
        XCTAssertEqual(st.circle.firstPageWorks.map(\.id), [101, 102])

        _ = await service.loadNextCircleCatalogPage(circleID: 10)
        let requestedFilters = await stub.circleRequestedFilters[10]
        let defaultFilter = CreatorWorksService.Filter()
        XCTAssertEqual(requestedFilters, [defaultFilter, defaultFilter, customFilter, customFilter, defaultFilter])
    }

    func testApplyCircleFilterFailureKeepsPreviousFilterAndWorks() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setCirclePage(10, page: 1, works: try works(101, 102), totalCount: 4, pageSize: 2)
        let service = makeFilteredService(stub: stub)

        await service.load(workID: 1, circleId: 10, vas: [], excludeWorkID: 1)
        await stub.setCircleErrorPage(10, 1, transportError())
        let attempted = CreatorWorksService.Filter(order: .rating, sort: .desc, subtitle: true)
        await service.applyCircleFilter(workID: 1, circleId: 10, filter: attempted, excludeWorkID: 1)

        let st = service.state(for: 1)
        guard case .error = st.state else { return XCTFail("筛选失败应暴露错误状态") }
        XCTAssertEqual(st.circle.filter, CreatorWorksService.Filter())
        XCTAssertEqual(st.circle.works.map(\.id), [101, 102])
        XCTAssertEqual(st.circle.currentPage, 1)
        XCTAssertNotNil(st.circle.error)
    }

    func testApplyVoiceActorFilterForwardsFilterResetsPagePreservesAcrossPagingAndKeepsPreview() async throws {
        let stub = SourceStub(gate: nil)
        await stub.setVaPage("a", page: 1, works: try works(201, 202), totalCount: 4, pageSize: 2)
        await stub.setVaPage("a", page: 2, works: try works(203, 204), totalCount: 4, pageSize: 2)
        await stub.setVaPage("b", page: 1, works: try works(301, 302), totalCount: 2, pageSize: 2)
        let service = makeFilteredService(stub: stub)

        await service.load(workID: 1, circleId: nil, vas: try vas("a", "b"), excludeWorkID: 1)
        let initialPreview = service.state(for: 1).vaMerged
        await service.goToVoiceActorPage(workID: 1, vaId: "a", page: 2, excludeWorkID: 1)
        XCTAssertEqual(service.state(for: 1).voiceActors["a"]?.currentPage, 2)

        let customFilter = CreatorWorksService.Filter(order: .price, sort: .asc, subtitle: true)
        await stub.setVaPage("a", page: 1, works: try works(205, 206), totalCount: 4, pageSize: 2)
        await stub.setVaPage("a", page: 2, works: try works(207, 208), totalCount: 4, pageSize: 2)
        await service.applyVoiceActorFilter(workID: 1, vaId: "a", filter: customFilter, excludeWorkID: 1)

        var st = service.state(for: 1)
        XCTAssertEqual(st.state, .loaded)
        XCTAssertEqual(st.voiceActors["a"]?.currentPage, 1)
        XCTAssertEqual(st.voiceActors["a"]?.filter, customFilter)
        XCTAssertEqual(st.voiceActors["a"]?.works.map(\.id), [205, 206])
        XCTAssertEqual(st.voiceActors["a"]?.firstPageWorks.map(\.id), [201, 202], "非默认筛选不得覆盖声优第一页预览")
        XCTAssertEqual(st.vaMerged, initialPreview)
        XCTAssertEqual(st.voiceActors["b"]?.filter, CreatorWorksService.Filter())

        await service.goToVoiceActorPage(workID: 1, vaId: "a", page: 2, excludeWorkID: 1)
        st = service.state(for: 1)
        XCTAssertEqual(st.voiceActors["a"]?.currentPage, 2)
        XCTAssertEqual(st.voiceActors["a"]?.filter, customFilter)
        XCTAssertEqual(st.voiceActors["a"]?.works.map(\.id), [207, 208])
        XCTAssertEqual(st.voiceActors["a"]?.firstPageWorks.map(\.id), [201, 202])

        await stub.setVaErrorPage("a", 1, transportError())
        let failedFilter = CreatorWorksService.Filter(order: .reviewCount, sort: .desc, subtitle: false)
        await service.applyVoiceActorFilter(workID: 1, vaId: "a", filter: failedFilter, excludeWorkID: 1)
        st = service.state(for: 1)
        guard case .error = st.state else { return XCTFail("声优筛选失败应暴露错误状态") }
        XCTAssertEqual(st.voiceActors["a"]?.filter, customFilter)
        XCTAssertEqual(st.voiceActors["a"]?.currentPage, 2)
        XCTAssertEqual(st.voiceActors["a"]?.works.map(\.id), [207, 208])
        XCTAssertNotNil(st.voiceActors["a"]?.error)

        let requestedFilters = await stub.vaRequestedFilters["a"]
        let defaultFilter = CreatorWorksService.Filter()
        XCTAssertEqual(requestedFilters, [defaultFilter, defaultFilter, customFilter, customFilter, failedFilter])
    }

    // MARK: - 测试辅助

    private func makeService(stub: SourceStub) -> CreatorWorksService {
        CreatorWorksService(
            fetchCircle: { id, page, size in try await stub.fetchCircle(id, page: page, pageSize: size) },
            fetchVoiceActor: { id, page, size in try await stub.fetchVoiceActor(id, page: page, pageSize: size) }
        )
    }

    private func makeFilteredService(stub: SourceStub) -> CreatorWorksService {
        CreatorWorksService(
            fetchCircle: { id, page, size, filter in
                try await stub.fetchCircle(id, page: page, pageSize: size, filter: filter)
            },
            fetchVoiceActor: { id, page, size, filter in
                try await stub.fetchVoiceActor(id, page: page, pageSize: size, filter: filter)
            }
        )
    }

    private func transportError() -> Error {
        AsmrAPIError.transport(NSError(domain: "test", code: -1))
    }

    /// 等待条件，超时报告失败并抛错；调用方须在 catch 中释放门闩并等待在飞任务。
    private func waitForCondition(timeout: TimeInterval = 2.0,
                                  _ condition: @escaping @Sendable () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() >= deadline {
                XCTFail("waitForCondition 超时（\(timeout)s）")
                throw WaitForConditionError.timeout
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

/// 超时抛错以触发调用方清理，避免测试挂起。
private enum WaitForConditionError: Error {
    case timeout
}


private func work(_ id: Int, title: String = "w") throws -> Work {
    try JSONDecoder().decode(Work.self, from: Data("{\"id\":\(id),\"title\":\"\(title)\"}".utf8))
}

private func va(_ id: String, name: String = "n") throws -> Va {
    try JSONDecoder().decode(Va.self, from: Data("{\"id\":\"\(id)\",\"name\":\"\(name)\"}".utf8))
}

private func works(_ ids: Int...) throws -> [Work] {
    try ids.map { try work($0) }
}

private func vas(_ ids: String...) throws -> [Va] {
    try ids.map { try va($0) }
}

// MARK: - 测试桩

/// 可控并发门，默认不拦截但仍计数；arm 清零计数并挂起后续请求，releaseAll 解除拦截。
private actor Gate {
    private var armed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var entered = 0

    func wait() async {
        entered += 1
        if !armed { return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            waiters.append(c)
        }
    }

    func arm() {
        armed = true
        entered = 0
    }

    func releaseAll() {
        armed = false
        for w in waiters { w.resume() }
        waiters.removeAll()
    }
}

/// 源拉取桩：按 (id, page) 返回预设响应或抛错；可选 gate 挂起模拟并发；
/// 记录最大在飞并发与调用计数供断言。
private actor SourceStub {
    private var circleResponses: [Int: [Int: WorksResponse]] = [:]
    private var vaResponses: [String: [Int: WorksResponse]] = [:]
    /// 全局社团错误（任何 page）。
    private var circleGlobalError: Error?
    /// 全局 VA 错误（任何 page）。
    private var vaGlobalErrors: [String: Error] = [:]
    /// 按 page 的错误（精确控制某页失败）。
    private var circlePageErrors: [Int: Set<Int>] = [:]
    private var vaPageErrors: [String: Set<Int>] = [:]
    private let gate: Gate?
    private var strictCirclePages = Set<Int>()

    private(set) var maxConcurrent = 0
    private var current = 0
    private(set) var circleCallCount = 0
    private(set) var vaCallCount: [String: Int] = [:]
    private(set) var circleRequestedSizes: [Int: [Int]] = [:]
    private(set) var vaRequestedSizes: [String: [Int]] = [:]
    private(set) var circleRequestedFilters: [Int: [CreatorWorksService.Filter]] = [:]
    private(set) var vaRequestedFilters: [String: [CreatorWorksService.Filter]] = [:]

    init(gate: Gate?) {
        self.gate = gate
    }


    func setCirclePage(_ id: Int, page: Int, works: [Work], totalCount: Int? = nil, pageSize: Int = 20) {
        let tc = totalCount ?? works.count
        circleResponses[id, default: [:]][page] = WorksResponse(
            works: works,
            pagination: Pagination(currentPage: page, pageSize: pageSize, totalCount: tc))
    }

    func setVaPage(_ id: String, page: Int, works: [Work], totalCount: Int? = nil, pageSize: Int = 20) {
        let tc = totalCount ?? works.count
        vaResponses[id, default: [:]][page] = WorksResponse(
            works: works,
            pagination: Pagination(currentPage: page, pageSize: pageSize, totalCount: tc))
    }

    func markStrictCirclePagination(_ id: Int) {
        strictCirclePages.insert(id)
    }

    func setCircleError(_ error: Error) {
        circleGlobalError = error
    }

    func setVaError(_ id: String, _ error: Error) {
        vaGlobalErrors[id] = error
    }

    func setCircleErrorPage(_ id: Int, _ page: Int, _ error: Error) {
        circlePageErrors[id, default: []].insert(page)
    }

    func clearCircleErrorPage(_ id: Int, _ page: Int) {
        circlePageErrors[id]?.remove(page)
    }

    func setVaErrorPage(_ id: String, _ page: Int, _ error: Error) {
        vaPageErrors[id, default: []].insert(page)
    }

    func clearVaErrorPage(_ id: String, _ page: Int) {
        vaPageErrors[id]?.remove(page)
    }


    func fetchCircle(_ id: Int, page: Int, pageSize: Int,
                     filter: CreatorWorksService.Filter) async throws -> WorksResponse {
        circleRequestedFilters[id, default: []].append(filter)
        return try await fetchCircle(id, page: page, pageSize: pageSize)
    }

    func fetchVoiceActor(_ id: String, page: Int, pageSize: Int,
                         filter: CreatorWorksService.Filter) async throws -> WorksResponse {
        vaRequestedFilters[id, default: []].append(filter)
        return try await fetchVoiceActor(id, page: page, pageSize: pageSize)
    }

    func fetchCircle(_ id: Int, page: Int, pageSize: Int) async throws -> WorksResponse {
        enter()
        if let gate { await gate.wait() }
        leave()
        circleCallCount += 1
        circleRequestedSizes[id, default: []].append(pageSize)
        if let error = circleGlobalError { throw error }
        if circlePageErrors[id]?.contains(page) == true { throw Self.stubError }
        if strictCirclePages.contains(id) { return circleResponses[id]?[page] ?? Self.emptyResponse }
        return circleResponses[id]?[page] ?? circleResponses[id]?[1] ?? Self.emptyResponse
    }

    func fetchVoiceActor(_ id: String, page: Int, pageSize: Int) async throws -> WorksResponse {
        enter()
        if let gate { await gate.wait() }
        leave()
        vaCallCount[id, default: 0] += 1
        vaRequestedSizes[id, default: []].append(pageSize)
        if let error = vaGlobalErrors[id] { throw error }
        if vaPageErrors[id]?.contains(page) == true { throw Self.stubError }
        return vaResponses[id]?[page] ?? vaResponses[id]?[1] ?? Self.emptyResponse
    }

    private func enter() {
        current += 1
        if current > maxConcurrent { maxConcurrent = current }
    }

    private func leave() {
        current -= 1
    }

    static let stubError = AsmrAPIError.transport(NSError(domain: "test", code: -1))
    static let emptyResponse = WorksResponse(works: [],
                                             pagination: Pagination(currentPage: 1, pageSize: 20, totalCount: 0))
}
