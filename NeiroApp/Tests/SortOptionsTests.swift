import XCTest
@testable import Neiro

/// 验证排序展示项的固定顺序、标签唯一性、评分别名兼容及 API 映射。
final class SortOptionsTests: XCTestCase {

    // MARK: - displayCases 数量与顺序

    func testDisplayCasesCount() {
        XCTAssertEqual(WorkOrder.displayCases.count, 10, "展示排序应包含个人评价及年龄分级")
    }

    func testDisplayCasesExactOrder() {
        let expected: [WorkOrder] = [
            .id, .random, .rating, .dlCount, .price, .reviewCount, .nsfw, .userRating, .release, .createdAt
        ]
        XCTAssertEqual(
            WorkOrder.displayCases, expected,
            "个人评价与作品公开评分应各有独立入口"
        )
    }

    func testMenuLabelsDoNotChangeCurrentSortDirectionDescriptions() {
        XCTAssertEqual(WorkOrder.displayCases.map(\.menuLabel),
                       ["ID", "随机", "评分", "销量", "价格", "评论数", "年龄分级", "我的评价", "发布日期", "添加日期"])
        XCTAssertEqual(WorkOrder.nsfw.displayLabel(sort: .asc), "全年龄")
        XCTAssertEqual(WorkOrder.nsfw.displayLabel(sort: .desc), "成人向")
    }

    @MainActor
    func testSharedFilterOnlyOffersOrdersItsPublicReadPathSupports() {
        XCTAssertEqual(WorksFilterBar.supportedOrders,
                       [.id, .random, .rating, .dlCount, .price, .reviewCount, .nsfw, .release, .createdAt])
        XCTAssertFalse(WorksFilterBar.supportedOrders.contains(.userRating))
        XCTAssertEqual(WorksFilterBar.supportedOrders.map(\.menuLabel),
                       WorkOrder.displayCases.filter { !$0.requiresAccount }.map(\.menuLabel))
    }

    // MARK: - 双评分消除

    func testDisplayCasesExcludesRateAverage2dp() {
        // rateAverage2dp 仅作兼容 case（API decode），不得进入 UI 展示
        XCTAssertFalse(
            WorkOrder.displayCases.contains(.rateAverage2dp),
            "rateAverage2dp 不应出现在 displayCases"
        )
    }

    func testDisplayCasesContainsRatingOnce() {
        // 评分只保留 rating 一项
        XCTAssertEqual(
            WorkOrder.displayCases.filter { $0 == .rating }.count, 1,
            "displayCases 中评分应仅出现一次（rating）"
        )
    }

    func testDisplayCasesLabelsUnique() {
        let labels = WorkOrder.displayCases.map(\.label)
        XCTAssertEqual(
            Set(labels).count, labels.count,
            "displayCases 的 label 须唯一，避免重复评分项"
        )
    }

    // MARK: - API 值映射

    func testApiValueMapping() {
        XCTAssertEqual(WorkOrder.rating.apiValue, "rate_average_2dp")
        XCTAssertEqual(WorkOrder.userRating.apiValue, "rating")
        XCTAssertEqual(WorkOrder.nsfw.apiValue, "nsfw")
        XCTAssertEqual(WorkOrder.rateAverage2dp.apiValue, "rate_average_2dp")
        XCTAssertEqual(WorkOrder.dlCount.apiValue, "dl_count")
        XCTAssertEqual(WorkOrder.reviewCount.apiValue, "review_count")
        XCTAssertEqual(WorkOrder.createdAt.apiValue, "create_date")
        // 与 rawValue 一致的字段
        XCTAssertEqual(WorkOrder.release.apiValue, "release")
        XCTAssertEqual(WorkOrder.price.apiValue, "price")
        XCTAssertEqual(WorkOrder.id.apiValue, "id")
        XCTAssertEqual(WorkOrder.random.apiValue, "random")
    }

    func testRatingAndRateAverage2dpShareApiValue() {
        // 兼容 case 与展示 case 的 API 值一致，确保 UI 用 rating 不改变请求
        XCTAssertEqual(WorkOrder.rating.apiValue, WorkOrder.rateAverage2dp.apiValue)
    }

    // MARK: - 默认语义

    func testWorkSortLabels() {
        XCTAssertEqual(WorkSort.asc.label, "升序")
        XCTAssertEqual(WorkSort.desc.label, "降序")
    }

    func testWorkSortAllCases() {
        XCTAssertEqual(WorkSort.allCases, [.asc, .desc])
    }

    func testRandomIgnoresDirectionAndPersonalRatingRequiresAccount() {
        XCTAssertFalse(WorkOrder.random.supportsDirection)
        XCTAssertEqual(WorkOrder.random.normalizedSort(.asc), .desc)
        for order in WorkOrder.displayCases where order != .random {
            XCTAssertTrue(order.supportsDirection)
            XCTAssertEqual(order.normalizedSort(.asc), .asc)
            XCTAssertEqual(order.normalizedSort(.desc), .desc)
        }
        XCTAssertTrue(WorkOrder.userRating.requiresAccount)
        XCTAssertFalse(WorkOrder.rating.requiresAccount)
    }

    func testAgeSortStartsWithGeneralWorksAndExplainsReverseDirection() {
        XCTAssertEqual(WorkOrder.nsfw.sortOnSelection(from: .desc), .asc)
        XCTAssertEqual(WorkOrder.nsfw.displayLabel(sort: .asc), "全年龄")
        XCTAssertEqual(WorkOrder.nsfw.displayLabel(sort: .desc), "成人向")
    }

    func testRandomSeedsStayInRangeAndNeverRepeatImmediately() {
        for previous in [WorkRandomSeed.range.lowerBound, 21, WorkRandomSeed.range.upperBound] {
            let next = WorkRandomSeed.next(after: previous)
            XCTAssertTrue(WorkRandomSeed.range.contains(next))
            XCTAssertNotEqual(next, previous)
        }
    }
}
