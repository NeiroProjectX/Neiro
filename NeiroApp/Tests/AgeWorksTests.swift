import XCTest
@testable import Neiro

/// 年龄分级与搜索表达式、分页及筛选回滚测试；仅构造 ViewModel，不发起网络请求。
@MainActor
final class AgeWorksTests: XCTestCase {

    // MARK: - Group rawValue 与显示标签

    func testGroupRawValues() {
        XCTAssertEqual(AgeWorksViewModel.Group.general.rawValue, "general")
        XCTAssertEqual(AgeWorksViewModel.Group.r15.rawValue, "r15")
        XCTAssertEqual(AgeWorksViewModel.Group.adult.rawValue, "adult")
    }

    func testGroupDisplayLabels() {
        XCTAssertEqual(AgeWorksViewModel.Group.general.displayLabel, "全年龄")
        XCTAssertEqual(AgeWorksViewModel.Group.r15.displayLabel, "R15")
        XCTAssertEqual(AgeWorksViewModel.Group.adult.displayLabel, "R18")
    }

    func testCaseIterableOrder() {
        // 顺序固定为 general/r15/adult（与 SearchNamespace.age.fixedCandidates 一致）。
        XCTAssertEqual(
            AgeWorksViewModel.Group.allCases,
            [.general, .r15, .adult]
        )
    }

    // MARK: - Group.init(from:) 映射

    func testGroupFromAdultVariants() {
        XCTAssertEqual(AgeWorksViewModel.Group(from: "adult"), .adult)
        XCTAssertEqual(AgeWorksViewModel.Group(from: "r18"), .adult)
        XCTAssertEqual(AgeWorksViewModel.Group(from: "R18"), .adult)
        XCTAssertEqual(AgeWorksViewModel.Group(from: "ADULT"), .adult)
    }

    func testGroupFromR15() {
        XCTAssertEqual(AgeWorksViewModel.Group(from: "r15"), .r15)
        XCTAssertEqual(AgeWorksViewModel.Group(from: "R15"), .r15)
    }

    func testGroupFromGeneralVariants() {
        XCTAssertEqual(AgeWorksViewModel.Group(from: "general"), .general)
        XCTAssertEqual(AgeWorksViewModel.Group(from: "all"), .general)
        XCTAssertEqual(AgeWorksViewModel.Group(from: "ALL"), .general)
        XCTAssertEqual(AgeWorksViewModel.Group(from: "General"), .general)
    }

    func testGroupFromUnknownReturnsNil() {
        XCTAssertNil(AgeWorksViewModel.Group(from: nil))
        XCTAssertNil(AgeWorksViewModel.Group(from: ""))
        XCTAssertNil(AgeWorksViewModel.Group(from: "unknown"))
        XCTAssertNil(AgeWorksViewModel.Group(from: "teen"))
    }

    // MARK: - 表达式生成

    func testExpressionGeneral() {
        let vm = AgeWorksViewModel(group: .general, api: AsmrAPI())
        XCTAssertEqual(vm.expression, "$age:general$")
    }

    func testExpressionR15() {
        let vm = AgeWorksViewModel(group: .r15, api: AsmrAPI())
        XCTAssertEqual(vm.expression, "$age:r15$")
    }

    func testExpressionAdult() {
        let vm = AgeWorksViewModel(group: .adult, api: AsmrAPI())
        XCTAssertEqual(vm.expression, "$age:adult$")
    }

    /// 表达式经 SearchExpressionParser round-trip 稳定（parser↔serializer 闭环）。
    func testExpressionRoundTripStable() {
        for group in AgeWorksViewModel.Group.allCases {
            let vm = AgeWorksViewModel(group: group, api: AsmrAPI())
            let expr = vm.expression
            let reparsed = SearchExpressionParser.parse(expr)
            XCTAssertEqual(reparsed,
                           [.structured(namespace: .age, value: group.rawValue, negated: false)],
                           "age 表达式 round-trip 失败：\(expr)")
        }
    }

    /// 表达式 value 与 SearchNamespace.age 固定候选完全一致（单一来源约束）。
    func testExpressionValueMatchesAgeCandidates() {
        let candidates = SearchNamespace.age.fixedCandidates
        let rawValues = AgeWorksViewModel.Group.allCases.map(\.rawValue)
        XCTAssertEqual(Set(candidates), Set(rawValues),
                       "Group.rawValue 须与 SearchNamespace.age.fixedCandidates 完全一致")
    }

    // MARK: - 默认分页与筛选初值

    func testDefaultPagination() {
        let vm = AgeWorksViewModel(group: .adult, api: AsmrAPI())
        XCTAssertEqual(vm.currentPage, 1)
        XCTAssertEqual(vm.pageSize, 20)
        XCTAssertEqual(vm.totalCount, 0)
        // 无数据时 totalPages 至少 1，避免分页栏除零/显示 0。
        XCTAssertEqual(vm.totalPages, 1)
        XCTAssertTrue(vm.works.isEmpty)
        XCTAssertFalse(vm.isLoading)
        XCTAssertNil(vm.error)
    }

    func testDefaultFilters() {
        let vm = AgeWorksViewModel(group: .adult, api: AsmrAPI())
        XCTAssertEqual(vm.order, .release)
        XCTAssertEqual(vm.sort, .desc)
        XCTAssertFalse(vm.subtitle)
    }

    /// totalPages 按 pageSize 向上取整（至少 1）。
    func testTotalPagesCalculation() {
        let vm = AgeWorksViewModel(group: .adult, api: AsmrAPI())
        vm.totalCount = 0
        XCTAssertEqual(vm.totalPages, 1)
        vm.totalCount = 20
        XCTAssertEqual(vm.totalPages, 1)
        vm.totalCount = 21
        XCTAssertEqual(vm.totalPages, 2)
        vm.totalCount = 45
        vm.pageSize = 20
        XCTAssertEqual(vm.totalPages, 3)
    }

    // MARK: - 分页失败回滚纯决策

    /// 场景：用户改页码（binding 先改写 currentPage），goToPage 失败。
    /// 期望：恢复到成功基线 (page=2, pageSize=20)，不留在被改写的 page=5。
    func testRollbackAfterPageRewrittenThenFailure() {
        let baseline = PaginationSuccessBaseline(page: 2, pageSize: 20)
        let outcome = baseline.resolve(
            requestedPage: 5,
            requestedPageSize: 20,
            succeeded: false,
            generationMatches: true
        )
        XCTAssertNotNil(outcome)
        XCTAssertEqual(outcome?.displayPage, 2, "失败应回滚 page 到成功基线 2，而非停留被改写的 5")
        XCTAssertEqual(outcome?.displayPageSize, 20)
        XCTAssertEqual(outcome?.newBaseline, baseline, "失败不更新基线")
    }

    /// 场景：用户改 pageSize（binding 同时改写 pageSize=40 与 page=1），goToPage 失败。
    /// 期望：恢复到成功基线 (page=3, pageSize=20)，不出现「旧 20 条 + UI 40/页」错配。
    func testRollbackAfterPageSizeRewrittenThenFailure() {
        let baseline = PaginationSuccessBaseline(page: 3, pageSize: 20)
        let outcome = baseline.resolve(
            requestedPage: 1,
            requestedPageSize: 40,
            succeeded: false,
            generationMatches: true
        )
        XCTAssertNotNil(outcome)
        XCTAssertEqual(outcome?.displayPage, 3, "失败应回滚 page 到成功基线 3")
        XCTAssertEqual(outcome?.displayPageSize, 20, "失败应回滚 pageSize 到成功基线 20，而非停留被改写的 40")
        XCTAssertEqual(outcome?.newBaseline, baseline, "失败不更新基线")
    }

    /// 场景：加载成功。期望：显示本次请求参数，基线更新为本次请求参数。
    func testSuccessUpdatesBaseline() {
        let baseline = PaginationSuccessBaseline(page: 1, pageSize: 20)
        let outcome = baseline.resolve(
            requestedPage: 3,
            requestedPageSize: 40,
            succeeded: true,
            generationMatches: true
        )
        let expectedNew = PaginationSuccessBaseline(page: 3, pageSize: 40)
        XCTAssertNotNil(outcome)
        XCTAssertEqual(outcome?.displayPage, 3)
        XCTAssertEqual(outcome?.displayPageSize, 40)
        XCTAssertEqual(outcome?.newBaseline, expectedNew, "成功应把基线更新为本次请求 (3, 40)")
    }

    /// 场景：迟到响应（代次不匹配）。期望：返回 nil，调用方不应改动任何状态。
    /// 覆盖成功迟到与失败迟到两种情况，均不得应用。
    func testStaleResponseNotApplied() {
        let baseline = PaginationSuccessBaseline(page: 2, pageSize: 20)
        // 迟到的成功响应：不得更新 works/基线。
        let staleSuccess = baseline.resolve(
            requestedPage: 9,
            requestedPageSize: 100,
            succeeded: true,
            generationMatches: false
        )
        XCTAssertNil(staleSuccess, "迟到的成功响应不应应用")
        // 迟到的失败响应：不得写错误或回滚。
        let staleFailure = baseline.resolve(
            requestedPage: 9,
            requestedPageSize: 100,
            succeeded: false,
            generationMatches: false
        )
        XCTAssertNil(staleFailure, "迟到的失败响应不应应用")
    }

    /// 默认基线与默认分页一致 (1, 20)，首屏加载失败回滚到默认基线不漂移。
    func testDefaultBaselineMatchesDefaultPagination() {
        let vm = AgeWorksViewModel(group: .adult, api: AsmrAPI())
        XCTAssertEqual(vm.currentPage, 1)
        XCTAssertEqual(vm.pageSize, 20)
        let baseline = PaginationSuccessBaseline(page: 1, pageSize: 20)
        let outcome = baseline.resolve(
            requestedPage: 1,
            requestedPageSize: 20,
            succeeded: false,
            generationMatches: true
        )
        XCTAssertEqual(outcome?.displayPage, 1)
        XCTAssertEqual(outcome?.displayPageSize, 20)
    }

    // MARK: - 筛选失败回滚完整查询状态

    /// 场景：用户改 order（binding 先改写），applyFilters→loadFirst 失败。
    /// 期望：order 恢复到成功基线 .rating，不停留被改写的 .createdAt（不出现「旧作品 + 新筛选」）。
    func testRollbackAfterOrderRewrittenThenFailure() {
        let baseline = PaginationSuccessBaseline(page: 1, pageSize: 20, order: .rating)
        let outcome = baseline.resolve(
            requestedPage: 1,
            requestedPageSize: 20,
            succeeded: false,
            generationMatches: true,
            requestedOrder: .createdAt
        )
        XCTAssertNotNil(outcome)
        XCTAssertEqual(outcome?.displayOrder, .rating, "失败应回滚 order 到成功基线 .rating")
        XCTAssertEqual(outcome?.displayPage, 1)
        XCTAssertEqual(outcome?.newBaseline, baseline, "失败不更新基线")
    }

    /// 场景：用户改 sort（binding 先改写），applyFilters 失败。
    /// 期望：sort 恢复到成功基线 .asc，不停留被改写的 .desc。
    func testRollbackAfterSortRewrittenThenFailure() {
        let baseline = PaginationSuccessBaseline(page: 1, pageSize: 20, sort: .asc)
        let outcome = baseline.resolve(
            requestedPage: 1,
            requestedPageSize: 20,
            succeeded: false,
            generationMatches: true,
            requestedSort: .desc
        )
        XCTAssertNotNil(outcome)
        XCTAssertEqual(outcome?.displaySort, .asc, "失败应回滚 sort 到成功基线 .asc")
        XCTAssertEqual(outcome?.newBaseline, baseline, "失败不更新基线")
    }

    /// 场景：用户改 subtitle（binding 先改写），applyFilters 失败。
    /// 期望：subtitle 恢复到成功基线 true，不停留被改写的 false。
    func testRollbackAfterSubtitleRewrittenThenFailure() {
        let baseline = PaginationSuccessBaseline(page: 1, pageSize: 20, subtitle: true)
        let outcome = baseline.resolve(
            requestedPage: 1,
            requestedPageSize: 20,
            succeeded: false,
            generationMatches: true,
            requestedSubtitle: false
        )
        XCTAssertNotNil(outcome)
        XCTAssertEqual(outcome?.displaySubtitle, true, "失败应回滚 subtitle 到成功基线 true")
        XCTAssertEqual(outcome?.newBaseline, baseline, "失败不更新基线")
    }

    /// 场景：加载成功且 order/sort/subtitle 均变更。期望：完整基线更新为本次请求的五项。
    func testSuccessUpdatesFullBaseline() {
        let baseline = PaginationSuccessBaseline(page: 1, pageSize: 20)
        let outcome = baseline.resolve(
            requestedPage: 2,
            requestedPageSize: 40,
            succeeded: true,
            generationMatches: true,
            requestedOrder: .rating,
            requestedSort: .asc,
            requestedSubtitle: true
        )
        let expectedNew = PaginationSuccessBaseline(
            page: 2, pageSize: 40, order: .rating, sort: .asc, subtitle: true
        )
        XCTAssertNotNil(outcome)
        XCTAssertEqual(outcome?.displayPage, 2)
        XCTAssertEqual(outcome?.displayPageSize, 40)
        XCTAssertEqual(outcome?.displayOrder, .rating)
        XCTAssertEqual(outcome?.displaySort, .asc)
        XCTAssertEqual(outcome?.displaySubtitle, true)
        XCTAssertEqual(outcome?.newBaseline, expectedNew, "成功应把基线更新为本次请求完整状态 (2,40,.rating,.asc,true)")
    }
}
