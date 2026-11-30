import XCTest
@testable import Neiro

/// 直接验证关联作品状态、封面地址、加载决策及设置门控的纯函数输出。
final class RelatedWorksIntegrationTests: XCTestCase {

    // MARK: - 状态映射（相似）

    func testSimilarSectionStateMapping() {
        XCTAssertEqual(RelatedWorksPresenter.similarSectionState(.idle), .idle)
        XCTAssertEqual(RelatedWorksPresenter.similarSectionState(.loading), .loading)
        XCTAssertEqual(RelatedWorksPresenter.similarSectionState(.loaded), .loaded)
        XCTAssertEqual(RelatedWorksPresenter.similarSectionState(.error("x")), .error("x"))
    }

    func testSimilarListStateMapping() {
        XCTAssertEqual(RelatedWorksPresenter.similarListState(.idle), .idle)
        XCTAssertEqual(RelatedWorksPresenter.similarListState(.loading), .loading)
        XCTAssertEqual(RelatedWorksPresenter.similarListState(.loaded), .loaded)
        XCTAssertEqual(RelatedWorksPresenter.similarListState(.error("x")), .error("x"))
    }

    // MARK: - 状态映射（circle 隔离）

    func testCircleSectionStateIdleLoading() {
        let circle = CreatorWorksService.SourceState()
        XCTAssertEqual(RelatedWorksPresenter.circleSectionState(overall: .idle, circle: circle), .idle)
        XCTAssertEqual(RelatedWorksPresenter.circleSectionState(overall: .loading, circle: circle), .loading)
    }

    func testCircleSectionStateLoadedNoError() {
        var circle = CreatorWorksService.SourceState()
        circle.hasLoadedOnce = true
        XCTAssertEqual(RelatedWorksPresenter.circleSectionState(overall: .loaded, circle: circle), .loaded)
    }

    func testCircleSectionStateLoadedWithSourceError() {
        // 源级失败但整体 loaded（VA 成功）→ circle 显示自身 error
        var circle = CreatorWorksService.SourceState()
        circle.hasLoadedOnce = false
        circle.error = "circle 失败"
        XCTAssertEqual(
            RelatedWorksPresenter.circleSectionState(overall: .loaded, circle: circle),
            .error("circle 失败")
        )
    }

    func testCircleSectionStatePageFailKeepsError() {
        // 已加载过 + 翻页失败 → error（旧 works 由 section 保留）
        var circle = CreatorWorksService.SourceState()
        circle.hasLoadedOnce = true
        circle.error = "翻页失败"
        XCTAssertEqual(
            RelatedWorksPresenter.circleSectionState(overall: .loaded, circle: circle),
            .error("翻页失败")
        )
    }

    func testCircleSectionStateAllFailed() {
        var circle = CreatorWorksService.SourceState()
        circle.error = "全部失败"
        XCTAssertEqual(
            RelatedWorksPresenter.circleSectionState(overall: .error("全部失败"), circle: circle),
            .error("全部失败")
        )
    }

    func testCircleListStateMapping() {
        var loaded = CreatorWorksService.SourceState()
        loaded.hasLoadedOnce = true
        var errored = CreatorWorksService.SourceState()
        errored.error = "e"
        var allFailed = CreatorWorksService.SourceState()
        allFailed.error = "m"
        XCTAssertEqual(RelatedWorksPresenter.circleListState(overall: .idle, circle: CreatorWorksService.SourceState()), .idle)
        XCTAssertEqual(RelatedWorksPresenter.circleListState(overall: .loaded, circle: loaded), .loaded)
        XCTAssertEqual(RelatedWorksPresenter.circleListState(overall: .loaded, circle: errored), .error("e"))
        XCTAssertEqual(RelatedWorksPresenter.circleListState(overall: .error("m"), circle: allFailed), .error("m"))
    }

    func testCircleSectionStateNotRequestedOverallErrorHides() {
        // circle 未请求（无 circleId/设置关，hasLoadedOnce=false 且 error=nil）+ 整体 error（VA 全失败）
        // → circle 区不污染 VA 错误，隐藏（.loaded → EmptyView）。
        let circle = CreatorWorksService.SourceState()
        XCTAssertEqual(
            RelatedWorksPresenter.circleSectionState(overall: .error("VA 全失败"), circle: circle),
            .loaded
        )
    }

    func testCircleListStateNotRequestedOverallErrorHides() {
        let circle = CreatorWorksService.SourceState()
        XCTAssertEqual(
            RelatedWorksPresenter.circleListState(overall: .error("VA 全失败"), circle: circle),
            .loaded
        )
    }

    func testCircleSectionStatePaginationShowsLoading() {
        // 已加载 + 整体 loading（社团翻页/pageSize 变更）→ loading（spinner 覆盖旧 works；
        // Sheet 分页栏经 isLoadingState 禁用防重复点击）。
        var circle = CreatorWorksService.SourceState()
        circle.hasLoadedOnce = true
        XCTAssertEqual(
            RelatedWorksPresenter.circleSectionState(overall: .loading, circle: circle),
            .loading
        )
    }

    func testCircleListStatePaginationShowsLoading() {
        var circle = CreatorWorksService.SourceState()
        circle.hasLoadedOnce = true
        XCTAssertEqual(
            RelatedWorksPresenter.circleListState(overall: .loading, circle: circle),
            .loading
        )
    }

    // MARK: - 状态映射（VA 隔离 + 汇总错误）

    func testVoiceActorSectionStateEmptyVaOrderHides() {
        // 无 VA 源（vaOrder 空）：无论整体状态如何，VA 区均隐藏（.loaded → EmptyView），
        // 不渲染永久 skeleton，不以社团错误污染。
        XCTAssertEqual(
            RelatedWorksPresenter.voiceActorSectionState(overall: .idle, vaOrder: [], voiceActors: [:]),
            .loaded
        )
        XCTAssertEqual(
            RelatedWorksPresenter.voiceActorSectionState(overall: .loading, vaOrder: [], voiceActors: [:]),
            .loaded
        )
        XCTAssertEqual(
            RelatedWorksPresenter.voiceActorSectionState(overall: .loaded, vaOrder: [], voiceActors: [:]),
            .loaded
        )
        XCTAssertEqual(
            RelatedWorksPresenter.voiceActorSectionState(overall: .error("社团失败"), vaOrder: [], voiceActors: [:]),
            .loaded
        )
    }

    func testVoiceActorListStateEmptyVaOrderHides() {
        XCTAssertEqual(
            RelatedWorksPresenter.voiceActorListState(overall: .idle, vaOrder: [], voiceActors: [:]),
            .loaded
        )
        XCTAssertEqual(
            RelatedWorksPresenter.voiceActorListState(overall: .error("社团失败"), vaOrder: [], voiceActors: [:]),
            .loaded
        )
    }

    func testVoiceActorSectionStateIdleLoading() {
        XCTAssertEqual(
            RelatedWorksPresenter.voiceActorSectionState(overall: .idle, vaOrder: ["a"], voiceActors: [:]),
            .idle
        )
        XCTAssertEqual(
            RelatedWorksPresenter.voiceActorSectionState(overall: .loading, vaOrder: ["a"], voiceActors: [:]),
            .loading
        )
    }

    func testVoiceActorSectionStateAllLoaded() {
        var vs = CreatorWorksService.SourceState()
        vs.hasLoadedOnce = true
        let voiceActors = ["a": vs, "b": vs]
        XCTAssertEqual(
            RelatedWorksPresenter.voiceActorSectionState(overall: .loaded, vaOrder: ["a", "b"], voiceActors: voiceActors),
            .loaded
        )
    }

    func testVoiceActorSectionStateAggregatesSourceError() {
        // circle 成功（整体 loaded）但 VA "b" 失败 → VA 区汇总显示 "b" 错误（旧 vaMerged 保留）
        var ok = CreatorWorksService.SourceState()
        ok.hasLoadedOnce = true
        var failed = CreatorWorksService.SourceState()
        failed.hasLoadedOnce = false
        failed.error = "VA b 失败"
        let voiceActors = ["a": ok, "b": failed]
        XCTAssertEqual(
            RelatedWorksPresenter.voiceActorSectionState(overall: .loaded, vaOrder: ["a", "b"], voiceActors: voiceActors),
            .error("VA b 失败")
        )
    }

    func testVoiceActorSectionStateLoadMoreFailKeepsError() {
        // VA 已加载 + loadMore 失败 → 仍 error（旧 vaMerged 保留）
        var vs = CreatorWorksService.SourceState()
        vs.hasLoadedOnce = true
        vs.error = "loadMore 失败"
        let voiceActors = ["a": vs]
        XCTAssertEqual(
            RelatedWorksPresenter.voiceActorSectionState(overall: .loaded, vaOrder: ["a"], voiceActors: voiceActors),
            .error("loadMore 失败")
        )
    }

    func testVoiceActorSectionStateAllVAFailed() {
        var failed = CreatorWorksService.SourceState()
        failed.hasLoadedOnce = false
        failed.error = "失败"
        let voiceActors = ["a": failed, "b": failed]
        XCTAssertEqual(
            RelatedWorksPresenter.voiceActorSectionState(overall: .error("全部失败"), vaOrder: ["a", "b"], voiceActors: voiceActors),
            .error("失败")
        )
    }

    func testVoiceActorListStateMapping() {
        var ok = CreatorWorksService.SourceState()
        ok.hasLoadedOnce = true
        var failed = CreatorWorksService.SourceState()
        failed.error = "e"
        XCTAssertEqual(RelatedWorksPresenter.voiceActorListState(overall: .idle, vaOrder: ["a"], voiceActors: [:]), .idle)
        XCTAssertEqual(RelatedWorksPresenter.voiceActorListState(overall: .loaded, vaOrder: ["a"], voiceActors: ["a": ok]), .loaded)
        XCTAssertEqual(RelatedWorksPresenter.voiceActorListState(overall: .loaded, vaOrder: ["a"], voiceActors: ["a": failed]), .error("e"))
    }

    // MARK: - VA 汇总错误顺序

    func testVoiceActorAggregatedErrorFirstInVaOrder() {
        // 按 vaOrder 原序取第一个非 nil error（跳过成功的 "a"）
        var ok = CreatorWorksService.SourceState()
        ok.hasLoadedOnce = true
        var failedB = CreatorWorksService.SourceState()
        failedB.error = "b 失败"
        var failedC = CreatorWorksService.SourceState()
        failedC.error = "c 失败"
        let voiceActors = ["a": ok, "b": failedB, "c": failedC]
        XCTAssertEqual(
            RelatedWorksPresenter.voiceActorAggregatedError(vaOrder: ["a", "b", "c"], voiceActors: voiceActors),
            "b 失败"
        )
    }

    func testVoiceActorAggregatedErrorNone() {
        var ok = CreatorWorksService.SourceState()
        ok.hasLoadedOnce = true
        XCTAssertNil(RelatedWorksPresenter.voiceActorAggregatedError(vaOrder: ["a"], voiceActors: ["a": ok]))
    }

    func testVoiceActorAggregatedErrorEmptyVaOrder() {
        XCTAssertNil(RelatedWorksPresenter.voiceActorAggregatedError(vaOrder: [], voiceActors: ["a": CreatorWorksService.SourceState()]))
    }

    func testVoiceActorAggregatedErrorVaNotInVoiceActors() {
        // vaOrder 含某 VA 但 voiceActors 无记录（未加载）→ 跳过取下一个有 error 的
        var failed = CreatorWorksService.SourceState()
        failed.error = "b 失败"
        XCTAssertEqual(
            RelatedWorksPresenter.voiceActorAggregatedError(vaOrder: ["a", "b"], voiceActors: ["b": failed]),
            "b 失败"
        )
    }

    // MARK: - 分区隔离（circle 与 VA 互不污染）

    func testPartitionCircleSuccessVAFailure() {
        // circle 成功 + VA "b" 失败：circle 区 loaded（不被 VA 失败污染），VA 区 error(汇总)。
        var circle = CreatorWorksService.SourceState()
        circle.hasLoadedOnce = true
        var ok = CreatorWorksService.SourceState()
        ok.hasLoadedOnce = true
        var failed = CreatorWorksService.SourceState()
        failed.error = "VA b 失败"
        let voiceActors = ["a": ok, "b": failed]
        let overall = CreatorWorksService.LoadState.loaded
        XCTAssertEqual(RelatedWorksPresenter.circleSectionState(overall: overall, circle: circle), .loaded)
        XCTAssertEqual(
            RelatedWorksPresenter.voiceActorSectionState(overall: overall, vaOrder: ["a", "b"], voiceActors: voiceActors),
            .error("VA b 失败")
        )
    }

    func testPartitionCircleFailureVASuccess() {
        // circle 失败 + VA 成功：circle 区 error（circle 自身错误），VA 区 loaded（不被 circle 失败污染）。
        var circle = CreatorWorksService.SourceState()
        circle.error = "circle 失败"
        var ok = CreatorWorksService.SourceState()
        ok.hasLoadedOnce = true
        let voiceActors = ["a": ok]
        let overall = CreatorWorksService.LoadState.loaded
        XCTAssertEqual(
            RelatedWorksPresenter.circleSectionState(overall: overall, circle: circle),
            .error("circle 失败")
        )
        XCTAssertEqual(
            RelatedWorksPresenter.voiceActorSectionState(overall: overall, vaOrder: ["a"], voiceActors: voiceActors),
            .loaded
        )
    }

    // MARK: - VA hasMore

    func testVaHasMoreByCount() {
        XCTAssertTrue(RelatedWorksPresenter.vaHasMore(mergedCount: 9, canLoadMore: false))
        XCTAssertFalse(RelatedWorksPresenter.vaHasMore(mergedCount: 8, canLoadMore: false))
    }

    func testVaHasMoreByCanLoadMore() {
        XCTAssertTrue(RelatedWorksPresenter.vaHasMore(mergedCount: 3, canLoadMore: true))
    }

    func testVaHasMoreEmpty() {
        XCTAssertFalse(RelatedWorksPresenter.vaHasMore(mergedCount: 0, canLoadMore: false))
    }

    func testVaHasMoreCustomPreviewCount() {
        XCTAssertTrue(RelatedWorksPresenter.vaHasMore(mergedCount: 5, canLoadMore: false, previewCount: 4))
        XCTAssertFalse(RelatedWorksPresenter.vaHasMore(mergedCount: 4, canLoadMore: false, previewCount: 4))
    }

    // MARK: - coverURLs 派生

    func testCoverURLsDerivesPerWorkId() throws {
        let works = try [work(1), work(2), work(3)]
        var calls: [Int] = []
        let dict = RelatedWorksPresenter.coverURLs(for: works) { id in
            calls.append(id)
            return URL(string: "https://ex/\(id)")
        }
        XCTAssertEqual(dict.count, 3)
        XCTAssertEqual(dict[1], URL(string: "https://ex/1"))
        XCTAssertEqual(dict[2], URL(string: "https://ex/2"))
        XCTAssertEqual(dict[3], URL(string: "https://ex/3"))
        XCTAssertEqual(calls.sorted(), [1, 2, 3], "每个 work 派生一次")
    }

    func testCoverURLsDedupByWorkId() throws {
        let works = try [work(1), work(1), work(2)]
        var callCount = 0
        let dict = RelatedWorksPresenter.coverURLs(for: works) { id in
            callCount += 1
            return URL(string: "https://ex/\(id)")
        }
        XCTAssertEqual(dict.count, 2)
        XCTAssertEqual(callCount, 2, "重复 id 不重复派生")
    }

    func testCoverURLsNilCoverSkipped() throws {
        let works = try [work(1), work(2)]
        let dict = RelatedWorksPresenter.coverURLs(for: works) { id in
            id == 2 ? nil : URL(string: "https://ex/\(id)")
        }
        XCTAssertEqual(dict.count, 1)
        XCTAssertNotNil(dict[1])
        XCTAssertNil(dict[2])
    }

    func testCoverURLsEmpty() {
        let dict = RelatedWorksPresenter.coverURLs(for: []) { _ in URL(string: "https://ex") }
        XCTAssertTrue(dict.isEmpty)
    }

    // MARK: - 设置门控

    func testShouldRenderGate() {
        XCTAssertTrue(RelatedWorksPresenter.shouldRender(showSetting: true))
        XCTAssertFalse(RelatedWorksPresenter.shouldRender(showSetting: false))
    }

    // MARK: - creatorNeedsLoad

    func testCreatorNeedsLoadIdleState() throws {
        let st = CreatorWorksService.WorkState()
        XCTAssertTrue(RelatedWorksPresenter.creatorNeedsLoad(
            st, circleId: 1, vas: [try va("a")], showCircle: true, showVA: true
        ))
    }

    func testCreatorNeedsLoadAlreadyLoadedNoReload() throws {
        var st = CreatorWorksService.WorkState()
        st.state = .loaded
        st.circle.hasLoadedOnce = true
        var vs = CreatorWorksService.SourceState()
        vs.hasLoadedOnce = true
        st.voiceActors["a"] = vs
        XCTAssertFalse(RelatedWorksPresenter.creatorNeedsLoad(
            st, circleId: 1, vas: [try va("a")], showCircle: true, showVA: true
        ))
    }

    func testCreatorNeedsLoadCircleNewlyEnabled() throws {
        // VA 已加载（circle 曾关），circle 现开启且从未请求 → 需加载
        var st = CreatorWorksService.WorkState()
        st.state = .loaded
        st.circle.hasLoadedOnce = false
        st.circle.error = nil
        var vs = CreatorWorksService.SourceState()
        vs.hasLoadedOnce = true
        st.voiceActors["a"] = vs
        XCTAssertTrue(RelatedWorksPresenter.creatorNeedsLoad(
            st, circleId: 1, vas: [try va("a")], showCircle: true, showVA: true
        ))
    }

    func testCreatorNeedsLoadCircleFailedNoAutoRetry() throws {
        // circle 失败（error 记）→ 不自动重试（由 onRetry 显式触发）
        var st = CreatorWorksService.WorkState()
        st.state = .loaded
        st.circle.hasLoadedOnce = false
        st.circle.error = "失败"
        var vs = CreatorWorksService.SourceState()
        vs.hasLoadedOnce = true
        st.voiceActors["a"] = vs
        XCTAssertFalse(RelatedWorksPresenter.creatorNeedsLoad(
            st, circleId: 1, vas: [try va("a")], showCircle: true, showVA: true
        ))
    }

    func testCreatorNeedsLoadVANewlyEnabled() throws {
        // circle 已加载（VA 曾关），VA 现开启且从未请求 → 需加载
        var st = CreatorWorksService.WorkState()
        st.state = .loaded
        st.circle.hasLoadedOnce = true
        XCTAssertFalse(st.voiceActors.keys.contains("a"))
        XCTAssertTrue(RelatedWorksPresenter.creatorNeedsLoad(
            st, circleId: 1, vas: [try va("a")], showCircle: true, showVA: true
        ))
    }

    func testCreatorNeedsLoadVAFailedNoAutoRetry() throws {
        // VA 失败（voiceActors 有记录但 hasLoadedOnce=false 且 error 记）→ 不自动重试
        var st = CreatorWorksService.WorkState()
        st.state = .loaded
        st.circle.hasLoadedOnce = true
        var vs = CreatorWorksService.SourceState()
        vs.hasLoadedOnce = false
        vs.error = "失败"
        st.voiceActors["a"] = vs
        XCTAssertFalse(RelatedWorksPresenter.creatorNeedsLoad(
            st, circleId: 1, vas: [try va("a")], showCircle: true, showVA: true
        ))
    }

    func testCreatorNeedsLoadBothOffLoadedNoReload() throws {
        var st = CreatorWorksService.WorkState()
        st.state = .loaded
        XCTAssertFalse(RelatedWorksPresenter.creatorNeedsLoad(
            st, circleId: 1, vas: [try va("a")], showCircle: false, showVA: false
        ))
    }

    func testCreatorNeedsLoadCircleIdNilIgnored() {
        // 未提供 circleId 时，即使开启显示也不触发社团加载。
        var st = CreatorWorksService.WorkState()
        st.state = .loaded
        XCTAssertFalse(RelatedWorksPresenter.creatorNeedsLoad(
            st, circleId: nil, vas: [], showCircle: true, showVA: false
        ))
    }

    func testCreatorNeedsLoadCircleIdZeroIgnored() {
        // circleId=0 不是可加载的社团来源。
        var st = CreatorWorksService.WorkState()
        st.state = .loaded
        XCTAssertFalse(RelatedWorksPresenter.creatorNeedsLoad(
            st, circleId: 0, vas: [], showCircle: true, showVA: false
        ))
    }

    func testCreatorNeedsLoadVAEmptyVas() {
        // showVA 但 vas 空（无 VA 可加载）且 circle 已加载 → 不需加载
        var st = CreatorWorksService.WorkState()
        st.state = .loaded
        st.circle.hasLoadedOnce = true
        XCTAssertFalse(RelatedWorksPresenter.creatorNeedsLoad(
            st, circleId: 1, vas: [], showCircle: true, showVA: true
        ))
    }

    func testCreatorNeedsLoadVADedup() throws {
        // 重复 vaId 去重后仍判定该 VA 缺 → 需加载
        var st = CreatorWorksService.WorkState()
        st.state = .loaded
        st.circle.hasLoadedOnce = true
        XCTAssertTrue(RelatedWorksPresenter.creatorNeedsLoad(
            st, circleId: 1, vas: [try va("a"), try va("a")], showCircle: true, showVA: true
        ))
    }

    // MARK: - creatorTaskKey（规范化元数据键）

    func testCreatorTaskKeyMetadataMissingToCompleteChanges() throws {
        // 列表简略 work（circleId nil / vas nil）→ vm.load 完整（circleId 123 / vas [a,b]）：键必须变化
        let brief = RelatedWorksPresenter.creatorTaskKey(
            workID: 1, showCircle: true, showVA: true, circleId: nil, vas: nil
        )
        let complete = RelatedWorksPresenter.creatorTaskKey(
            workID: 1, showCircle: true, showVA: true, circleId: 123, vas: [try va("a"), try va("b")]
        )
        XCTAssertNotEqual(brief, complete)
        XCTAssertEqual(brief, "1|creator|1|1|0|")
        XCTAssertEqual(complete, "1|creator|1|1|123|a,b")
    }

    func testCreatorTaskKeyCircleIdNilAndZeroUnified() {
        // nil 与 0 统一为 "0"，键相同（不因 nil→0 抖动）
        let nilKey = RelatedWorksPresenter.creatorTaskKey(
            workID: 1, showCircle: true, showVA: false, circleId: nil, vas: nil
        )
        let zeroKey = RelatedWorksPresenter.creatorTaskKey(
            workID: 1, showCircle: true, showVA: false, circleId: 0, vas: nil
        )
        XCTAssertEqual(nilKey, zeroKey)
        XCTAssertEqual(nilKey, "1|creator|1|0|0|")
    }

    func testCreatorTaskKeyDuplicateVANormalized() throws {
        // 重复 VA IDs 去重后与单次出现键相同
        let dup = RelatedWorksPresenter.creatorTaskKey(
            workID: 1, showCircle: false, showVA: true, circleId: nil, vas: [try va("a"), try va("a"), try va("b")]
        )
        let dedup = RelatedWorksPresenter.creatorTaskKey(
            workID: 1, showCircle: false, showVA: true, circleId: nil, vas: [try va("a"), try va("b")]
        )
        XCTAssertEqual(dup, dedup)
        XCTAssertEqual(dedup, "1|creator|0|1|0|a,b")
    }

    func testCreatorTaskKeyVAEmptyStringFiltered() throws {
        // 空 VA ID 过滤；全空 → 空串（与 nil vas 等价）
        let emptyIDs = RelatedWorksPresenter.creatorTaskKey(
            workID: 1, showCircle: false, showVA: true, circleId: nil, vas: [try va(""), try va("")]
        )
        let nilVAS = RelatedWorksPresenter.creatorTaskKey(
            workID: 1, showCircle: false, showVA: true, circleId: nil, vas: nil
        )
        XCTAssertEqual(emptyIDs, nilVAS, "全空 VA ID 与 nil vas 键应相同")
        XCTAssertEqual(emptyIDs, "1|creator|0|1|0|")
    }

    func testCreatorTaskKeySameInputStable() throws {
        // 相同输入键稳定不变（不抖动）
        let vas = try [va("a"), va("b")]
        let k1 = RelatedWorksPresenter.creatorTaskKey(
            workID: 7, showCircle: true, showVA: true, circleId: 5, vas: vas
        )
        let k2 = RelatedWorksPresenter.creatorTaskKey(
            workID: 7, showCircle: true, showVA: true, circleId: 5, vas: vas
        )
        XCTAssertEqual(k1, k2)
        XCTAssertEqual(k1, "7|creator|1|1|5|a,b")
    }

    func testCreatorTaskKeySwitchChangeChangesKey() throws {
        // 开关变化键变化（showCircle off→on，circleId 开始入键）
        let off = RelatedWorksPresenter.creatorTaskKey(
            workID: 1, showCircle: false, showVA: true, circleId: 123, vas: [try va("a")]
        )
        let on = RelatedWorksPresenter.creatorTaskKey(
            workID: 1, showCircle: true, showVA: true, circleId: 123, vas: [try va("a")]
        )
        XCTAssertNotEqual(off, on)
        XCTAssertEqual(off, "1|creator|0|1|0|a")
        XCTAssertEqual(on, "1|creator|1|1|123|a")
    }

    func testCreatorTaskKeyDisabledSourceIgnoresMetadata() throws {
        // 关闭源时其元数据不入键（hydrate 不抖动）；两者都关时 brief 与 hydrated 键相同
        let circleOffBrief = RelatedWorksPresenter.creatorTaskKey(
            workID: 1, showCircle: false, showVA: false, circleId: nil, vas: nil
        )
        let circleOffHydrated = RelatedWorksPresenter.creatorTaskKey(
            workID: 1, showCircle: false, showVA: false, circleId: 123, vas: [try va("a")]
        )
        XCTAssertEqual(circleOffBrief, circleOffHydrated, "关闭源时元数据 hydrate 不应改变键（不抖动）")
    }

    func testCreatorTaskKeyVAOrderPreserved() throws {
        // VA IDs 按 vas 原序 join，顺序不同键不同
        let ab = RelatedWorksPresenter.creatorTaskKey(
            workID: 1, showCircle: false, showVA: true, circleId: nil, vas: [try va("a"), try va("b")]
        )
        let ba = RelatedWorksPresenter.creatorTaskKey(
            workID: 1, showCircle: false, showVA: true, circleId: nil, vas: [try va("b"), try va("a")]
        )
        XCTAssertNotEqual(ab, ba, "VA 顺序不同键应不同（原序保留）")
    }

    // MARK: - 测试夹具

    /// 通过 JSON 解码构造真实 Work 值。
    private func work(_ id: Int, title: String = "w") throws -> Work {
        try JSONDecoder().decode(Work.self, from: Data("{\"id\":\(id),\"title\":\"\(title)\"}".utf8))
    }

    private func va(_ id: String, name: String = "n") throws -> Va {
        try JSONDecoder().decode(Va.self, from: Data("{\"id\":\"\(id)\",\"name\":\"\(name)\"}".utf8))
    }
}
