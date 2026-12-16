import XCTest

@testable import Neiro

/// 玉玦罗盘与华夫饼图的纯计算约束。
///
/// 这些是视图层的静态算法（不涉及 SwiftUI 渲染），因此可以脱离 UI 直接断言。
final class TasteRadarLayoutTests: XCTestCase {

    // MARK: - 玉玦相对峰值阶梯

    /// 第 1 名恒为满环，其余维度严格低于它。
    func testLadderLeaderIsFullRing() {
        XCTAssertEqual(TasteRadarView.ladderFraction(0.30, topIntensity: 0.30, rank: 1), 1.0, accuracy: 1e-9)
        XCTAssertLessThan(TasteRadarView.ladderFraction(0.30, topIntensity: 0.30, rank: 2), 1.0)
    }

    /// Top1 与 Top2 强度接近时（0.30 vs 0.29）必须拉开可辨差距，
    /// 否则雷达上仍表现为「多个维度同时顶死满圈」。
    func testLadderSeparatesNearTie() {
        let leader = TasteRadarView.ladderFraction(0.30, topIntensity: 0.30, rank: 1)
        let runnerUp = TasteRadarView.ladderFraction(0.29, topIntensity: 0.30, rank: 2)
        XCTAssertGreaterThan(leader - runnerUp, 0.15)
    }

    /// 阶梯随名次单调不增；且中后段不得塌成同一长度（无平台）。
    func testLadderIsMonotonicAndHasNoPlateau() {
        let intensities: [Double] = [0.30, 0.29, 0.22, 0.20, 0.14, 0.09, 0.05, 0.01]
        var fractions: [Double] = []
        var previous = Double.greatestFiniteMagnitude
        for (index, intensity) in intensities.enumerated() {
            let fraction = TasteRadarView.ladderFraction(intensity, topIntensity: 0.30, rank: index + 1)
            XCTAssertLessThanOrEqual(fraction, previous + 1e-9, "第 \(index + 1) 名弧长超过前一名")
            previous = fraction
            fractions.append(fraction)
        }
        // 相邻名次之间必须存在可辨差异（约 14% 几何衰减），不允许出现连续等长。
        for index in 1..<fractions.count {
            XCTAssertGreaterThan(fractions[index - 1] - fractions[index], 0.004,
                                 "第 \(index) 与第 \(index + 1) 名弧长几乎相同")
        }
        XCTAssertEqual(Set(fractions.map { Int($0 * 1000) }).count, fractions.count, "存在等长弧")
    }

    /// 等权 18 维（真实极端分布）下不得出现大面积等长。
    func testLadderWithEqualWeightsHasNoCollapse() {
        let equal = 1.0 / 18.0
        let fractions = (1...18).map { rank in
            TasteRadarView.ladderFraction(equal, topIntensity: equal, rank: rank)
        }
        XCTAssertEqual(fractions[0], 1.0, accuracy: 1e-9)
        XCTAssertEqual(Set(fractions.map { Int($0 * 1000) }).count, 18, "等权分布下出现等长弧")
    }

    /// 所有维度都保有一段起始弧长（含无记录维度），峰值缺失时同样退回下限。
    func testLadderClampsToVisibleFloor() {
        XCTAssertEqual(TasteRadarView.ladderFraction(0, topIntensity: 0.3, rank: 5), 0.06, accuracy: 1e-9)
        XCTAssertEqual(TasteRadarView.ladderFraction(0.2, topIntensity: 0, rank: 3), 0.06, accuracy: 1e-9)
        XCTAssertEqual(TasteRadarView.ladderFraction(-1, topIntensity: 0.3, rank: 2), 0.06, accuracy: 1e-9)
        // 极小强度也被下限托住，不会退化成 0
        XCTAssertEqual(TasteRadarView.ladderFraction(1e-9, topIntensity: 0.3, rank: 18), 0.06, accuracy: 1e-9)
    }

    // MARK: - 华夫饼分配

    /// 任何输入下格子总数必须恰好等于 400（20×20），且每维至少 1 格。
    func testWaffleAllocationAlwaysFillsGrid() {
        let distributions: [[Double]] = [
            [500],
            [10_000, 1],
            Array(repeating: 100, count: 18),
            [100_000] + Array(repeating: 0.5, count: 17),
            [0.30, 0.22, 0.14, 0.09, 0.06, 0.045, 0.035, 0.028, 0.022,
             0.018, 0.014, 0.011, 0.009, 0.007, 0.006, 0.005, 0.004, 0.003],
            Array(repeating: 1000, count: 10) + Array(repeating: 0, count: 8)
        ]
        for weights in distributions {
            let positiveCount = weights.filter { $0 > 0 }.count
            let allocation = TasteRadarView.waffleAllocation(weights: weights)
            XCTAssertEqual(allocation.count, positiveCount, "项数应等于正权重个数")
            XCTAssertEqual(allocation.reduce(0, +), 400, "格子总数必须为 400")
            XCTAssertTrue(allocation.allSatisfy { $0 >= 1 }, "每个维度至少 1 格")
        }
    }

    /// 权重越大格数不减（单调），且压缩后比例显著小于原始比例。
    func testWaffleAllocationIsMonotonicAndCompressed() {
        let allocation = TasteRadarView.waffleAllocation(weights: [1, 2, 4, 8, 16])
        XCTAssertEqual(allocation, allocation.sorted(), "权重升序应得到不减的格数")
        // 原始比例 16:1，压缩（指数 0.45）后应落在 2.8:1 附近
        let ratio = Double(allocation.last ?? 1) / Double(allocation.first ?? 1)
        XCTAssertLessThan(ratio, 4.0, "压缩不足，头名仍过度垄断")
        XCTAssertGreaterThan(ratio, 1.5, "压缩过度，头名优势消失")
    }

    /// 空输入或零容量返回空数组；容量小于正权重数时每项保底 1 格，不产生越界或负格数。
    func testWaffleAllocationHandlesDegenerateInput() {
        XCTAssertTrue(TasteRadarView.waffleAllocation(weights: []).isEmpty)
        XCTAssertTrue(TasteRadarView.waffleAllocation(weights: [0, 0]).isEmpty)
        XCTAssertTrue(TasteRadarView.waffleAllocation(weights: [1, 1, 1, 1, 1], totalBlocks: 0).isEmpty)
        XCTAssertEqual(TasteRadarView.waffleAllocation(weights: [1, 1, 1, 1, 1], totalBlocks: 3), [1, 1, 1, 1, 1])
    }

    // MARK: - 入口卡 Top 3 进度条留白比例

    /// 低占比（如 18%）与高占比均需留出合理未填满空隙，禁止被拉伸成 100% 满条，并保持降序与下限边界。
    func testEntryBarFractionNeverFillsTrackAndPreservesOrdering() {
        let top18 = TasteDimension.entryBarFraction(0.18, topIntensity: 0.18)
        let second14 = TasteDimension.entryBarFraction(0.14, topIntensity: 0.18)
        let third11 = TasteDimension.entryBarFraction(0.11, topIntensity: 0.18)
        XCTAssertLessThan(top18, 0.70, "18% 不得占满进度条")
        XCTAssertGreaterThan(top18, second14)
        XCTAssertGreaterThan(second14, third11)
        XCTAssertGreaterThan(third11, 0.08)

        let dominant55 = TasteDimension.entryBarFraction(0.55, topIntensity: 0.55)
        XCTAssertLessThan(dominant55, 0.85, "主维度同样保留尾部留白")
        XCTAssertEqual(TasteDimension.entryBarFraction(0, topIntensity: 0.18), 0, accuracy: 1e-9)
        XCTAssertEqual(TasteDimension.entryBarFraction(.nan, topIntensity: 0.18), 0, accuracy: 1e-9)
    }

    // MARK: - 雷达子弹窗已删/未达门槛作品隔离

    func testDetailSheetFilterExcludesWorksWithoutPositiveWeight() {
        let now = Date()
        let activeMeta = WorkTasteMetadata(
            workID: 101,
            title: "保留作品",
            circleID: 1,
            circleName: "社团A",
            tags: [WorkTagItem(id: 7, name: "耳舐め")],
            vas: [WorkVaItem(id: "v1", name: "声优A")],
            updatedAt: now
        )
        let deletedMeta = WorkTasteMetadata(
            workID: 202,
            title: "已删除记录作品",
            circleID: 1,
            circleName: "社团A",
            tags: [WorkTagItem(id: 7, name: "耳舐め")],
            vas: [WorkVaItem(id: "v1", name: "声优A")],
            updatedAt: now
        )

        let filtered = TasteRadarDetailSheetsFilter.qualifiedWorks(
            in: [activeMeta, deletedMeta],
            weightedSeconds: [101: 420]
        ) { record in
            record.vas.contains { $0.id == "v1" }
        }
        XCTAssertEqual(filtered.map(\.workID), [101], "权重已归零或未达 5 分钟门槛的作品不得出现在雷达明细列表")
    }

    // MARK: - 随心漫游严格高契合门槛

    @MainActor
    func testBlindBoxStrictlyEnforces75PercentThresholdWhenProfileExists() throws {
        let low = TasteMatchScore(percent: 48, matchedTagIDs: [], matchedVaIDs: [], isConfident: false, circleStrength: 0)
        let mid = TasteMatchScore(percent: 74, matchedTagIDs: [1], matchedVaIDs: [], isConfident: true, circleStrength: 0)
        let exact = TasteMatchScore(percent: 75, matchedTagIDs: [1], matchedVaIDs: [], isConfident: true, circleStrength: 0.5)
        let high = TasteMatchScore(percent: 91, matchedTagIDs: [1, 2], matchedVaIDs: ["v1"], isConfident: true, circleStrength: 1.0)

        XCTAssertFalse(BlindBoxFloatingCard.qualifiesForBlindBox(low, hasMatchableProfile: true))
        XCTAssertFalse(BlindBoxFloatingCard.qualifiesForBlindBox(mid, hasMatchableProfile: true))
        XCTAssertTrue(BlindBoxFloatingCard.qualifiesForBlindBox(exact, hasMatchableProfile: true))
        XCTAssertTrue(BlindBoxFloatingCard.qualifiesForBlindBox(high, hasMatchableProfile: true))
        XCTAssertTrue(BlindBoxFloatingCard.qualifiesForBlindBox(low, hasMatchableProfile: false), "冷启动无画像时应放行")

        let w1 = try Work(id: 1, title: "74分")
        let w2 = try Work(id: 2, title: "75分")
        let w3 = try Work(id: 3, title: "91分")
        let ranked = BlindBoxFloatingCard.rankAndFilterCandidates(
            [(w1, mid), (w2, exact), (w3, high)],
            hasMatchableProfile: true
        )
        XCTAssertEqual(ranked.map(\.work.id), [3, 2], "严格剔除低于 75% 的作品并按契合度降序排列")
    }
}
