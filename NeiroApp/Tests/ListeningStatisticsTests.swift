import XCTest
@testable import Neiro

/// 收听统计聚合、会话合并、四粒度汇总、趋势及日历边界测试。
/// 固定 UTC Calendar、周起始与日期；验证无效输入及所有投影一致的 120 秒门槛。
final class ListeningStatisticsTests: XCTestCase {

    // MARK: - 测试辅助

    private var utcCal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        c.firstWeekday = 1  // Sunday，显式确定
        return c
    }

    private func utcDate(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0, _ s: Int = 0) -> Date {
        var c = DateComponents()
        c.year = y
        c.month = m
        c.day = d
        c.hour = h
        c.minute = mi
        c.second = s
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal.date(from: c)!
    }

    private func rec(workID: Int,
                     startedAt: Date,
                     endedAt: Date? = nil,
                     listenSeconds: Double = 0,
                     trackCount: Int = 0,
                     isClosed: Bool = false,
                     statisticalDay: String = "",
                     trackTitle: String = "",
                     workTitle: String = "",
                     completed: Bool = false) -> ListeningSessionRecord {
        ListeningSessionRecord(
            workID: workID,
            startedAt: startedAt,
            endedAt: endedAt,
            listenSeconds: listenSeconds,
            isClosed: isClosed,
            trackCount: trackCount,
            statisticalDay: statisticalDay,
            trackTitle: trackTitle,
            workTitle: workTitle,
            completed: completed
        )
    }

    // MARK: - aggregate

    func testAggregateActiveAndClosedBothIncluded() {
        let active = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 12), listenSeconds: 120, isClosed: false, statisticalDay: "2026-01-01")
        let closed = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 13), listenSeconds: 200, isClosed: true, statisticalDay: "2026-01-01")
        let stats = ListeningStatistics.aggregate([active, closed], calendar: utcCal)
        XCTAssertEqual(stats.count, 1)
        XCTAssertEqual(stats[0].statisticalDay, "2026-01-01")
        XCTAssertEqual(stats[0].durationSeconds, 320)
        XCTAssertEqual(stats[0].trackCount, 0)
        XCTAssertEqual(stats[0].sessionCount, 2)
    }

    func testAggregateIgnoresEmptyStatisticalDay() {
        let s = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: 120, statisticalDay: "")
        XCTAssertEqual(ListeningStatistics.aggregate([s], calendar: utcCal), [])
    }

    /// 门槛后：非 finite（NaN/inf）与负时长 session 直接被投影门槛排除，不进 aggregate；
    /// 仅 >=120 的有效 session 计入 duration/sessionCount。
    func testAggregateInvalidDurationExcludedByThreshold() {
        let nan = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: .nan, statisticalDay: "2026-01-01")
        let neg = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: -50, statisticalDay: "2026-01-01")
        let inf = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: .infinity, statisticalDay: "2026-01-01")
        let valid = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: 120, statisticalDay: "2026-01-01")
        let stats = ListeningStatistics.aggregate([nan, neg, inf, valid], calendar: utcCal)
        XCTAssertEqual(stats.count, 1)
        XCTAssertEqual(stats[0].durationSeconds, 120)
        XCTAssertEqual(stats[0].sessionCount, 1, "非 finite/负时长被门槛排除，不计入 sessionCount")
    }

    /// 门槛后：某统计日全部为无效/不足门槛时长 → 该日整体不进投影，不返回。
    func testAggregateDayWithOnlyBelowThresholdNotReturned() {
        let nan = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: .nan, statisticalDay: "2026-01-01")
        let neg = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: -50, statisticalDay: "2026-01-01")
        let short = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: 119, statisticalDay: "2026-01-01")
        let stats = ListeningStatistics.aggregate([nan, neg, short], calendar: utcCal)
        XCTAssertEqual(stats, [], "全 <120/无效 → 该日不进投影")
    }

    func testAggregateMultipleDaysSortedAscending() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 2), listenSeconds: 120, statisticalDay: "2026-01-02")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: 130, statisticalDay: "2026-01-01")
        let stats = ListeningStatistics.aggregate([s1, s2], calendar: utcCal)
        XCTAssertEqual(stats.map(\.statisticalDay), ["2026-01-01", "2026-01-02"])
    }

    func testAggregateTrackCountAccumulates() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: 120, trackCount: 3, statisticalDay: "2026-01-01")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: 130, trackCount: 5, statisticalDay: "2026-01-01")
        XCTAssertEqual(ListeningStatistics.aggregate([s1, s2], calendar: utcCal)[0].trackCount, 8)
    }

    func testAggregateEmptyInput() {
        XCTAssertEqual(ListeningStatistics.aggregate([], calendar: utcCal), [])
    }

    /// aggregate 严格忽略格式非法/滚动 statisticalDay（与 summary/availableYears 一致）。
    func testAggregateIgnoresInvalidAndRolledStatisticalDay() {
        let valid = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: 120, statisticalDay: "2026-01-01")
        let invalid = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: 120, statisticalDay: "bad")
        let rolled = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: 120, statisticalDay: "2026-02-30")
        let empty = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: 120, statisticalDay: "")
        let stats = ListeningStatistics.aggregate([valid, invalid, rolled, empty], calendar: utcCal)
        XCTAssertEqual(stats.count, 1)
        XCTAssertEqual(stats[0].statisticalDay, "2026-01-01")
        XCTAssertEqual(stats[0].sessionCount, 1)
    }

    /// Int.max + 正数不崩溃且饱和 Int.max；负 trackCount 按 0。
    func testAggregateTrackCountOverflowSaturates() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: 120, trackCount: Int.max, statisticalDay: "2026-01-01")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: 120, trackCount: 5, statisticalDay: "2026-01-01")
        let stats = ListeningStatistics.aggregate([s1, s2], calendar: utcCal)
        XCTAssertEqual(stats.count, 1)
        XCTAssertEqual(stats[0].trackCount, Int.max)
        XCTAssertEqual(stats[0].sessionCount, 2)
    }

    /// 负 trackCount 输入按 0 累加。
    func testAggregateNegativeTrackCountTreatedAsZero() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: 120, trackCount: -100, statisticalDay: "2026-01-01")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 1), listenSeconds: 120, trackCount: 5, statisticalDay: "2026-01-01")
        let stats = ListeningStatistics.aggregate([s1, s2], calendar: utcCal)
        XCTAssertEqual(stats[0].trackCount, 5)
    }

    // MARK: - levelFor（8+ 强度边界）

    func testLevelZero() {
        XCTAssertEqual(ListeningStatistics.levelFor(durationSeconds: 0), 0)
    }

    func testLevelNegative() {
        XCTAssertEqual(ListeningStatistics.levelFor(durationSeconds: -1), 0)
    }

    func testLevelNaN() {
        XCTAssertEqual(ListeningStatistics.levelFor(durationSeconds: .nan), 0)
    }

    func testLevelInfinity() {
        XCTAssertEqual(ListeningStatistics.levelFor(durationSeconds: .infinity), 0)
    }

    func testLevelSmallPositive() {
        XCTAssertEqual(ListeningStatistics.levelFor(durationSeconds: 1), 1)
    }

    func testLevelJustUnder10Min() {
        XCTAssertEqual(ListeningStatistics.levelFor(durationSeconds: 600 - 0.001), 1)
    }

    func testLevelExactly10Min() {
        XCTAssertEqual(ListeningStatistics.levelFor(durationSeconds: 600), 2)
    }

    func testLevelJustUnder60Min() {
        XCTAssertEqual(ListeningStatistics.levelFor(durationSeconds: 3600 - 0.001), 2)
    }

    func testLevelExactly60Min() {
        XCTAssertEqual(ListeningStatistics.levelFor(durationSeconds: 3600), 3)
    }

    func testLevelExactly120Min() {
        XCTAssertEqual(ListeningStatistics.levelFor(durationSeconds: 7200), 3)
    }

    func testLevelJustOver120Min() {
        XCTAssertEqual(ListeningStatistics.levelFor(durationSeconds: 7200 + 0.001), 4)
    }

    // MARK: - mergeAdjacentSessions

    func testMergeAdjacentSameWork() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 0), endedAt: utcDate(2026, 1, 1, 10, 5), listenSeconds: 300, trackCount: 3, isClosed: true, statisticalDay: "2026-01-01")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 8), endedAt: utcDate(2026, 1, 1, 10, 12), listenSeconds: 240, trackCount: 2, isClosed: true, statisticalDay: "2026-01-01")
        let merged = ListeningStatistics.mergeAdjacentSessions([s1, s2], maxGap: 300)
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].sessionCount, 2)
        XCTAssertEqual(merged[0].listenSeconds, 540)
        XCTAssertEqual(merged[0].trackCount, 5)
        XCTAssertEqual(merged[0].startedAt, utcDate(2026, 1, 1, 10, 0))
        XCTAssertEqual(merged[0].endedAt, utcDate(2026, 1, 1, 10, 12))
        XCTAssertEqual(merged[0].isClosed, true)
    }

    func testMergeNonAdjacentNotMerged() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 0), endedAt: utcDate(2026, 1, 1, 10, 5), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-01")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 15), endedAt: utcDate(2026, 1, 1, 10, 20), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-01")
        let merged = ListeningStatistics.mergeAdjacentSessions([s1, s2], maxGap: 300)
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].sessionCount, 1)
        XCTAssertEqual(merged[1].sessionCount, 1)
    }

    func testMergeDifferentWorkNotMerged() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 0), endedAt: utcDate(2026, 1, 1, 10, 5), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-01")
        let s2 = rec(workID: 2, startedAt: utcDate(2026, 1, 1, 10, 6), endedAt: utcDate(2026, 1, 1, 10, 10), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-01")
        let merged = ListeningStatistics.mergeAdjacentSessions([s1, s2], maxGap: 300)
        XCTAssertEqual(merged.count, 2)
    }

    func testMergePureProjectionDoesNotMutateInput() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 0), endedAt: utcDate(2026, 1, 1, 10, 5), listenSeconds: 300, trackCount: 3, isClosed: true, statisticalDay: "2026-01-01")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 8), endedAt: utcDate(2026, 1, 1, 10, 12), listenSeconds: 240, trackCount: 2, isClosed: true, statisticalDay: "2026-01-01")
        let input = [s1, s2]
        _ = ListeningStatistics.mergeAdjacentSessions(input, maxGap: 300)
        XCTAssertEqual(input, [s1, s2])
    }

    func testMergeThreeChainedSameWork() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 0), endedAt: utcDate(2026, 1, 1, 10, 5), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-01")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 8), endedAt: utcDate(2026, 1, 1, 10, 13), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-01")
        let s3 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 16), endedAt: utcDate(2026, 1, 1, 10, 21), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-01")
        let merged = ListeningStatistics.mergeAdjacentSessions([s1, s2, s3], maxGap: 300)
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].sessionCount, 3)
        XCTAssertEqual(merged[0].listenSeconds, 900)
        XCTAssertEqual(merged[0].endedAt, utcDate(2026, 1, 1, 10, 21))
    }

    func testMergeUnsortedInputSortedByStartedAt() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 8), endedAt: utcDate(2026, 1, 1, 10, 12), listenSeconds: 240, isClosed: true, statisticalDay: "2026-01-01")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 0), endedAt: utcDate(2026, 1, 1, 10, 5), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-01")
        let merged = ListeningStatistics.mergeAdjacentSessions([s1, s2], maxGap: 300)
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].startedAt, utcDate(2026, 1, 1, 10, 0))
        XCTAssertEqual(merged[0].endedAt, utcDate(2026, 1, 1, 10, 12))
    }

    func testMergeGapExactlyMaxGap() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 0), endedAt: utcDate(2026, 1, 1, 10, 5), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-01")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 10), endedAt: utcDate(2026, 1, 1, 10, 15), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-01")
        let merged = ListeningStatistics.mergeAdjacentSessions([s1, s2], maxGap: 300)
        XCTAssertEqual(merged.count, 1)
    }

    func testMergeOverlapDoesNotMerge() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 0), endedAt: utcDate(2026, 1, 1, 10, 30), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-01")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 10), endedAt: utcDate(2026, 1, 1, 10, 20), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-01")
        let merged = ListeningStatistics.mergeAdjacentSessions([s1, s2], maxGap: 300)
        XCTAssertEqual(merged.count, 2)
    }

    /// 合并时展示字段取时间较新的 session。
    func testMergeMetadataTakesNewerSession() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 0), endedAt: utcDate(2026, 1, 1, 10, 5), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-01", trackTitle: "track1", workTitle: "old", completed: false)
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 8), endedAt: utcDate(2026, 1, 1, 10, 12), listenSeconds: 240, isClosed: true, statisticalDay: "2026-01-01", trackTitle: "track2", workTitle: "new", completed: true)
        let merged = ListeningStatistics.mergeAdjacentSessions([s1, s2], maxGap: 300)
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].workTitle, "new")
        XCTAssertEqual(merged[0].lastTrackTitle, "track2")
        XCTAssertEqual(merged[0].completed, true)
        XCTAssertEqual(merged[0].statisticalDay, "2026-01-01")
    }

    /// 跨统计日不合并。
    func testMergeDifferentStatisticalDayNotMerged() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 0), endedAt: utcDate(2026, 1, 1, 10, 5), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-01")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 8), endedAt: utcDate(2026, 1, 1, 10, 12), listenSeconds: 240, isClosed: true, statisticalDay: "2026-01-02")
        let merged = ListeningStatistics.mergeAdjacentSessions([s1, s2], maxGap: 300)
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].statisticalDay, "2026-01-01")
        XCTAssertEqual(merged[1].statisticalDay, "2026-01-02")
    }

    /// active session（isClosed=false）不与后续合并。
    func testMergeActiveSessionNotMergedWithFollowing() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 0), endedAt: nil, listenSeconds: 300, isClosed: false, statisticalDay: "2026-01-01")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 1), endedAt: utcDate(2026, 1, 1, 10, 6), listenSeconds: 240, isClosed: true, statisticalDay: "2026-01-01")
        let merged = ListeningStatistics.mergeAdjacentSessions([s1, s2], maxGap: 300)
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].isClosed, false)
        XCTAssertEqual(merged[1].isClosed, true)
    }

    /// isClosed=true 但 endedAt=nil 不与后续合并，投影 isClosed=false。
    func testMergeIsClosedTrueButEndedAtNilNotMerged() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 0), endedAt: nil, listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-01")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 8), endedAt: utcDate(2026, 1, 1, 10, 12), listenSeconds: 240, isClosed: true, statisticalDay: "2026-01-01")
        let merged = ListeningStatistics.mergeAdjacentSessions([s1, s2], maxGap: 300)
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].isClosed, false)  // endedAt=nil 归一化为 active
        XCTAssertEqual(merged[0].endedAt, nil)
        XCTAssertEqual(merged[1].isClosed, true)
    }

    /// maxGap NaN/负/infinity 不合并。
    func testMergeInvalidMaxGapNoMerge() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 0), endedAt: utcDate(2026, 1, 1, 10, 5), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-01")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 8), endedAt: utcDate(2026, 1, 1, 10, 12), listenSeconds: 240, isClosed: true, statisticalDay: "2026-01-01")
        XCTAssertEqual(ListeningStatistics.mergeAdjacentSessions([s1, s2], maxGap: .nan).count, 2)
        XCTAssertEqual(ListeningStatistics.mergeAdjacentSessions([s1, s2], maxGap: -1).count, 2)
        XCTAssertEqual(ListeningStatistics.mergeAdjacentSessions([s1, s2], maxGap: .infinity).count, 2)
    }

    // MARK: - summary 四粒度

    func testSummaryDay() {
        let s = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 12), listenSeconds: 600, trackCount: 5, isClosed: true, statisticalDay: "2026-01-01")
        let summary = ListeningStatistics.summary([s], granularity: .day, calendar: utcCal, referenceDate: utcDate(2026, 1, 1, 15))
        XCTAssertEqual(summary.durationSeconds, 600)
        XCTAssertEqual(summary.trackCount, 5)
        XCTAssertEqual(summary.activeDayCount, 1)
    }

    func testSummaryDayExcludesOtherDay() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 12), listenSeconds: 600, isClosed: true, statisticalDay: "2026-01-01")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 2, 12), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-02")
        let summary = ListeningStatistics.summary([s1, s2], granularity: .day, calendar: utcCal, referenceDate: utcDate(2026, 1, 1, 15))
        XCTAssertEqual(summary.durationSeconds, 600)
        XCTAssertEqual(summary.activeDayCount, 1)
    }

    func testSummaryWeek() {
        // 2026-01-05 周一、01-08 周四；Sunday-first 本周（含 01-07 周三）= 01-04..01-10
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 5, 12), listenSeconds: 600, isClosed: true, statisticalDay: "2026-01-05")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 8, 12), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-08")
        let summary = ListeningStatistics.summary([s1, s2], granularity: .week, calendar: utcCal, referenceDate: utcDate(2026, 1, 7))
        XCTAssertEqual(summary.durationSeconds, 900)
        XCTAssertEqual(summary.activeDayCount, 2)
    }

    func testSummaryMonth() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 15, 12), listenSeconds: 600, isClosed: true, statisticalDay: "2026-01-15")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 2, 10, 12), listenSeconds: 300, isClosed: true, statisticalDay: "2026-02-10")
        let summary = ListeningStatistics.summary([s1, s2], granularity: .month, calendar: utcCal, referenceDate: utcDate(2026, 1, 20))
        XCTAssertEqual(summary.durationSeconds, 600)
        XCTAssertEqual(summary.activeDayCount, 1)
    }

    func testSummaryYear() {
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 6, 15, 12), listenSeconds: 600, isClosed: true, statisticalDay: "2026-06-15")
        let s2 = rec(workID: 1, startedAt: utcDate(2027, 1, 10, 12), listenSeconds: 300, isClosed: true, statisticalDay: "2027-01-10")
        let summary = ListeningStatistics.summary([s1, s2], granularity: .year, calendar: utcCal, referenceDate: utcDate(2026, 7, 1))
        XCTAssertEqual(summary.durationSeconds, 600)
        XCTAssertEqual(summary.activeDayCount, 1)
    }

    /// 按 statisticalDay 归属，不按 startedAt。
    /// startedAt 2024-01-02 03:00 但 statisticalDay=2024-01-01（5:00 边界前归前日）。
    func testSummaryUsesStatisticalDayNotStartedAt() {
        let s = rec(workID: 1, startedAt: utcDate(2024, 1, 2, 3, 0), listenSeconds: 600, isClosed: true, statisticalDay: "2024-01-01")
        let summaryJan1 = ListeningStatistics.summary([s], granularity: .day, calendar: utcCal, referenceDate: utcDate(2024, 1, 1, 12))
        XCTAssertEqual(summaryJan1.durationSeconds, 600)
        let summaryJan2 = ListeningStatistics.summary([s], granularity: .day, calendar: utcCal, referenceDate: utcDate(2024, 1, 2, 12))
        XCTAssertEqual(summaryJan2.durationSeconds, 0)
    }

    /// 非法 statisticalDay 字符串忽略。
    func testSummaryIgnoresInvalidStatisticalDayString() {
        let s = rec(workID: 1, startedAt: utcDate(2024, 1, 2, 3, 0), listenSeconds: 600, isClosed: true, statisticalDay: "invalid")
        let summary = ListeningStatistics.summary([s], granularity: .day, calendar: utcCal, referenceDate: utcDate(2024, 1, 1, 12))
        XCTAssertEqual(summary.durationSeconds, 0)
        XCTAssertEqual(summary.activeDayCount, 0)
    }

    /// 滚动日期（如 2/30→3/1）视为非法忽略。
    func testSummaryIgnoresRolledDate() {
        let s = rec(workID: 1, startedAt: utcDate(2024, 1, 2, 3, 0), listenSeconds: 600, isClosed: true, statisticalDay: "2024-02-30")
        let summary = ListeningStatistics.summary([s], granularity: .day, calendar: utcCal, referenceDate: utcDate(2024, 3, 1, 12))
        XCTAssertEqual(summary.durationSeconds, 0)
    }

    /// 周归属按 statisticalDay。2023-12-31 周日，Sunday-first 本周含之。
    func testSummaryWeekUsesStatisticalDay() {
        let cal = utcCal
        let s = rec(workID: 1, startedAt: utcDate(2024, 1, 2, 3, 0), listenSeconds: 600, isClosed: true, statisticalDay: "2023-12-31")
        let summary = ListeningStatistics.summary([s], granularity: .week, calendar: cal, referenceDate: utcDate(2024, 1, 1))
        XCTAssertEqual(summary.durationSeconds, 600)
    }

    /// Monday-first 下 2023-12-31 周日属上一周，不计入本周。
    func testSummaryWeekMondayExcludesSundayStatisticalDay() {
        var cal = utcCal
        cal.firstWeekday = 2  // Monday
        let s = rec(workID: 1, startedAt: utcDate(2024, 1, 2, 3, 0), listenSeconds: 600, isClosed: true, statisticalDay: "2023-12-31")
        let summary = ListeningStatistics.summary([s], granularity: .week, calendar: cal, referenceDate: utcDate(2024, 1, 1))
        XCTAssertEqual(summary.durationSeconds, 0)
    }

    // MARK: - 周起始（firstWeekday 注入）

    func testWeekStartRespectsFirstWeekdayMonday() {
        var cal = utcCal
        cal.firstWeekday = 2  // Monday：本周 = 01-05(周一)..01-11(周日)
        let sunday = rec(workID: 1, startedAt: utcDate(2026, 1, 4, 12), listenSeconds: 120, isClosed: true, statisticalDay: "2026-01-04")
        let monday = rec(workID: 1, startedAt: utcDate(2026, 1, 5, 12), listenSeconds: 200, isClosed: true, statisticalDay: "2026-01-05")
        let summary = ListeningStatistics.summary([sunday, monday], granularity: .week, calendar: cal, referenceDate: utcDate(2026, 1, 5))
        XCTAssertEqual(summary.durationSeconds, 200)  // 周日属上一周，不计入
    }

    func testWeekStartRespectsFirstWeekdaySunday() {
        var cal = utcCal
        cal.firstWeekday = 1  // Sunday：本周 = 01-04(周日)..01-10(周六)
        let sunday = rec(workID: 1, startedAt: utcDate(2026, 1, 4, 12), listenSeconds: 120, isClosed: true, statisticalDay: "2026-01-04")
        let monday = rec(workID: 1, startedAt: utcDate(2026, 1, 5, 12), listenSeconds: 200, isClosed: true, statisticalDay: "2026-01-05")
        let summary = ListeningStatistics.summary([sunday, monday], granularity: .week, calendar: cal, referenceDate: utcDate(2026, 1, 5))
        XCTAssertEqual(summary.durationSeconds, 320)  // 周日+周一都属本周（120+200）
    }

    // MARK: - compare

    func testCompareDayTrendUp() {
        let prev = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 12), listenSeconds: 300, trackCount: 2, isClosed: true, statisticalDay: "2026-01-01")
        let curr = rec(workID: 1, startedAt: utcDate(2026, 1, 2, 12), listenSeconds: 600, trackCount: 5, isClosed: true, statisticalDay: "2026-01-02")
        let comp = ListeningStatistics.compare([prev, curr], granularity: .day, calendar: utcCal, referenceDate: utcDate(2026, 1, 2, 15))
        XCTAssertEqual(comp.granularity, .day)
        XCTAssertEqual(comp.current.durationSeconds, 600)
        XCTAssertEqual(comp.previous.durationSeconds, 300)
        XCTAssertEqual(comp.durationDelta, 300)
        XCTAssertEqual(comp.trackCountDelta, 3)
        XCTAssertEqual(comp.trend, .up)
    }

    func testCompareDayTrendFlat() {
        let prev = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 12), listenSeconds: 600, isClosed: true, statisticalDay: "2026-01-01")
        let curr = rec(workID: 1, startedAt: utcDate(2026, 1, 2, 12), listenSeconds: 600, isClosed: true, statisticalDay: "2026-01-02")
        let comp = ListeningStatistics.compare([prev, curr], granularity: .day, calendar: utcCal, referenceDate: utcDate(2026, 1, 2, 15))
        XCTAssertEqual(comp.trend, .flat)
        XCTAssertEqual(comp.durationDelta, 0)
    }

    func testCompareDayTrendDown() {
        let prev = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 12), listenSeconds: 600, isClosed: true, statisticalDay: "2026-01-01")
        let curr = rec(workID: 1, startedAt: utcDate(2026, 1, 2, 12), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-02")
        let comp = ListeningStatistics.compare([prev, curr], granularity: .day, calendar: utcCal, referenceDate: utcDate(2026, 1, 2, 15))
        XCTAssertEqual(comp.trend, .down)
        XCTAssertEqual(comp.durationDelta, -300)
    }

    func testCompareWeek() {
        var cal = utcCal
        cal.firstWeekday = 2  // Monday
        let prev = rec(workID: 1, startedAt: utcDate(2026, 1, 5, 12), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-05")
        let curr = rec(workID: 1, startedAt: utcDate(2026, 1, 12, 12), listenSeconds: 600, isClosed: true, statisticalDay: "2026-01-12")
        let comp = ListeningStatistics.compare([prev, curr], granularity: .week, calendar: cal, referenceDate: utcDate(2026, 1, 13))
        XCTAssertEqual(comp.current.durationSeconds, 600)
        XCTAssertEqual(comp.previous.durationSeconds, 300)
        XCTAssertEqual(comp.trend, .up)
    }

    /// compare 按 statisticalDay 归属。
    func testCompareUsesStatisticalDay() {
        // startedAt 2024-01-02 03:00 但 statisticalDay=2024-01-01
        let s = rec(workID: 1, startedAt: utcDate(2024, 1, 2, 3, 0), listenSeconds: 600, isClosed: true, statisticalDay: "2024-01-01")
        let comp = ListeningStatistics.compare([s], granularity: .day, calendar: utcCal, referenceDate: utcDate(2024, 1, 1, 12))
        XCTAssertEqual(comp.current.durationSeconds, 600)
        XCTAssertEqual(comp.previous.durationSeconds, 0)
        XCTAssertEqual(comp.trend, .up)
    }

    // MARK: - availableYears（含当前年降序）

    /// 历史 2025/2026/2027 且 reference 2026 返回降序含当前年。
    func testAvailableYearsDescendingWithCurrentYear() {
        let s1 = rec(workID: 1, startedAt: utcDate(2027, 6, 1), listenSeconds: 120, isClosed: true, statisticalDay: "2027-06-01")
        let s2 = rec(workID: 1, startedAt: utcDate(2025, 6, 1), listenSeconds: 120, isClosed: true, statisticalDay: "2025-06-01")
        let s3 = rec(workID: 1, startedAt: utcDate(2026, 6, 1), listenSeconds: 120, isClosed: true, statisticalDay: "2026-06-01")
        let s4 = rec(workID: 1, startedAt: utcDate(2026, 3, 1), listenSeconds: 120, isClosed: true, statisticalDay: "2026-03-01")
        XCTAssertEqual(ListeningStatistics.availableYears([s1, s2, s3, s4], calendar: utcCal, referenceDate: utcDate(2026, 7, 1)), [2027, 2026, 2025])
    }

    /// 无 session 仍返回当前年。
    func testAvailableYearsEmptyReturnsCurrentYear() {
        XCTAssertEqual(ListeningStatistics.availableYears([], calendar: utcCal, referenceDate: utcDate(2026, 7, 1)), [2026])
    }

    /// 跨年凌晨归前一年。startedAt 2024-01-02 03:00 但 statisticalDay=2023-12-31。
    func testAvailableYearsUsesStatisticalDayForCrossYear() {
        let s = rec(workID: 1, startedAt: utcDate(2024, 1, 2, 3, 0), listenSeconds: 600, isClosed: true, statisticalDay: "2023-12-31")
        XCTAssertEqual(ListeningStatistics.availableYears([s], calendar: utcCal, referenceDate: utcDate(2024, 6, 1)), [2024, 2023])
    }

    /// 非法 statisticalDay 不增加额外年份，但当前年保留。
    func testAvailableYearsIgnoresInvalidDayButKeepsCurrentYear() {
        let s = rec(workID: 1, startedAt: utcDate(2024, 1, 2), listenSeconds: 600, isClosed: true, statisticalDay: "bad")
        XCTAssertEqual(ListeningStatistics.availableYears([s], calendar: utcCal, referenceDate: utcDate(2026, 7, 1)), [2026])
    }

    // MARK: - dateRangeForYear（闰年/平年/边界）

    func testDateRangeForYearLeap() {
        let range = ListeningStatistics.dateRangeForYear(2020, calendar: utcCal)
        let days = utcCal.dateComponents([.day], from: range.lowerBound, to: range.upperBound).day
        XCTAssertEqual(days, 366)  // 2020 闰年
    }

    func testDateRangeForYearCommon() {
        let range = ListeningStatistics.dateRangeForYear(2026, calendar: utcCal)
        let days = utcCal.dateComponents([.day], from: range.lowerBound, to: range.upperBound).day
        XCTAssertEqual(days, 365)
    }

    func testDateRangeForYearBounds() {
        let range = ListeningStatistics.dateRangeForYear(2026, calendar: utcCal)
        XCTAssertEqual(range.lowerBound, utcDate(2026, 1, 1))
        XCTAssertEqual(range.upperBound, utcDate(2027, 1, 1))
        XCTAssertTrue(range.contains(utcDate(2026, 12, 31, 23, 59, 59)))
        XCTAssertFalse(range.contains(utcDate(2027, 1, 1)))
    }

    // MARK: - 无效输入

    func testSummaryEmptySessions() {
        let summary = ListeningStatistics.summary([], granularity: .month, calendar: utcCal, referenceDate: utcDate(2026, 1, 15))
        XCTAssertEqual(summary, ListeningSummary(durationSeconds: 0, trackCount: 0, activeDayCount: 0))
    }

    func testCompareEmptySessions() {
        let comp = ListeningStatistics.compare([], granularity: .day, calendar: utcCal, referenceDate: utcDate(2026, 1, 15))
        XCTAssertEqual(comp.current, ListeningSummary(durationSeconds: 0, trackCount: 0, activeDayCount: 0))
        XCTAssertEqual(comp.previous, ListeningSummary(durationSeconds: 0, trackCount: 0, activeDayCount: 0))
        XCTAssertEqual(comp.trend, .flat)
        XCTAssertEqual(comp.durationDelta, 0)
    }

    func testMergeEmptyInput() {
        XCTAssertEqual(ListeningStatistics.mergeAdjacentSessions([], maxGap: 300), [])
    }

    // MARK: - 统一投影门槛（120 秒；active/closed 一视同仁）

    /// 谓词：119 秒排除、120 整秒纳入（不看 active/closed）。
    func testIncludeInProjection119Excluded120Included() {
        let end = utcDate(2026, 1, 1, 12)
        let closed119 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10), endedAt: end,
                            listenSeconds: 119, isClosed: true, statisticalDay: "2026-01-01")
        let closed120 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10), endedAt: end,
                            listenSeconds: 120, isClosed: true, statisticalDay: "2026-01-01")
        XCTAssertFalse(ListeningStatistics.includeInProjection(closed119), "119 秒排除")
        XCTAssertTrue(ListeningStatistics.includeInProjection(closed120), "120 整秒纳入")
    }

    /// active session 也适用 120 秒投影门槛；底层可继续累计。
    func testIncludeInProjectionActiveNotExemptBelowThreshold() {
        let active10 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10), endedAt: nil,
                           listenSeconds: 10, isClosed: false, statisticalDay: "2026-01-01")
        let active119 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10), endedAt: nil,
                            listenSeconds: 119, isClosed: false, statisticalDay: "2026-01-01")
        let active120 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10), endedAt: nil,
                            listenSeconds: 120, isClosed: false, statisticalDay: "2026-01-01")
        XCTAssertFalse(ListeningStatistics.includeInProjection(active10), "active 10 秒排除（不豁免）")
        XCTAssertFalse(ListeningStatistics.includeInProjection(active119), "active 119 秒排除")
        XCTAssertTrue(ListeningStatistics.includeInProjection(active120), "active 达 120 秒后纳入")
    }

    /// 谓词：非 finite 时长（NaN/inf/负）排除。
    func testIncludeInProjectionNonFiniteExcluded() {
        let end = utcDate(2026, 1, 1, 12)
        let nan = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10), endedAt: end,
                      listenSeconds: .nan, isClosed: true, statisticalDay: "2026-01-01")
        let inf = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10), endedAt: end,
                      listenSeconds: .infinity, isClosed: true, statisticalDay: "2026-01-01")
        let neg = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10), endedAt: end,
                      listenSeconds: -5, isClosed: true, statisticalDay: "2026-01-01")
        XCTAssertFalse(ListeningStatistics.includeInProjection(nan))
        XCTAssertFalse(ListeningStatistics.includeInProjection(inf))
        XCTAssertFalse(ListeningStatistics.includeInProjection(neg))
    }

    /// aggregate 排除 <120 session（热力图口径），active 也不豁免。
    func testAggregateExcludesBelowThreshold() {
        let end = utcDate(2026, 1, 1, 12)
        let closed119 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10), endedAt: end,
                            listenSeconds: 119, isClosed: true, statisticalDay: "2026-01-01")
        let closed200 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 11), endedAt: end,
                            listenSeconds: 200, isClosed: true, statisticalDay: "2026-01-01")
        let active50 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 11, 30), endedAt: nil,
                           listenSeconds: 50, isClosed: false, statisticalDay: "2026-01-01")
        let stats = ListeningStatistics.aggregate([closed119, closed200, active50], calendar: utcCal)
        XCTAssertEqual(stats.count, 1)
        // 119 与 active 50 均排除；仅 200 纳入
        XCTAssertEqual(stats[0].durationSeconds, 200)
        XCTAssertEqual(stats[0].sessionCount, 1)
    }

    /// summary 排除 <120 session（汇总口径），active 也不豁免。
    func testSummaryExcludesBelowThreshold() {
        let end = utcDate(2026, 1, 1, 12)
        let closed119 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10), endedAt: end,
                            listenSeconds: 119, isClosed: true, statisticalDay: "2026-01-01")
        let closed120 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 11), endedAt: end,
                            listenSeconds: 120, isClosed: true, statisticalDay: "2026-01-01")
        let active30 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 11, 30), endedAt: nil,
                           listenSeconds: 30, isClosed: false, statisticalDay: "2026-01-01")
        let summary = ListeningStatistics.summary([closed119, closed120, active30],
                                                  granularity: .day, calendar: utcCal,
                                                  referenceDate: utcDate(2026, 1, 1, 15))
        // 119 与 active 30 排除；仅 120 纳入
        XCTAssertEqual(summary.durationSeconds, 120)
        XCTAssertEqual(summary.activeDayCount, 1)
    }

    /// summary：某统计日全部 session <120 → 该日不产生 activeDay（不进投影）。
    func testSummaryDayAllBelowThresholdProducesNoActiveDay() {
        let end = utcDate(2026, 1, 1, 12)
        let closed10 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10), endedAt: end,
                           listenSeconds: 10, isClosed: true, statisticalDay: "2026-01-01")
        let active5 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 11), endedAt: nil,
                          listenSeconds: 5, isClosed: false, statisticalDay: "2026-01-01")
        let summary = ListeningStatistics.summary([closed10, active5], granularity: .day,
                                                  calendar: utcCal, referenceDate: utcDate(2026, 1, 1, 15))
        XCTAssertEqual(summary.durationSeconds, 0)
        XCTAssertEqual(summary.activeDayCount, 0, "全 <120 秒 → 该日不进投影")
    }

    /// compare 排除 <120 session（同比口径），前后窗口一致。
    func testCompareExcludesBelowThreshold() {
        let prevEnd = utcDate(2026, 1, 1, 12)
        let currEnd = utcDate(2026, 1, 2, 12)
        let prev119 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10), endedAt: prevEnd,
                          listenSeconds: 119, isClosed: true, statisticalDay: "2026-01-01")
        let curr300 = rec(workID: 1, startedAt: utcDate(2026, 1, 2, 10), endedAt: currEnd,
                          listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-02")
        let comp = ListeningStatistics.compare([prev119, curr300], granularity: .day,
                                               calendar: utcCal, referenceDate: utcDate(2026, 1, 2, 15))
        XCTAssertEqual(comp.previous.durationSeconds, 0, "prev 119 秒排除")
        XCTAssertEqual(comp.current.durationSeconds, 300)
        XCTAssertEqual(comp.trend, .up)
    }

    /// mergeAdjacentSessions 排除 <120 session（时间轴口径）。
    func testMergeExcludesBelowThreshold() {
        let end = utcDate(2026, 1, 1, 12)
        let closed119 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 0), endedAt: end,
                            listenSeconds: 119, isClosed: true, statisticalDay: "2026-01-01")
        let closed200 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10, 30), endedAt: end,
                            listenSeconds: 200, isClosed: true, statisticalDay: "2026-01-01")
        let merged = ListeningStatistics.mergeAdjacentSessions([closed119, closed200], maxGap: 300)
        XCTAssertEqual(merged.count, 1, "仅 200 秒纳入，119 排除")
        XCTAssertEqual(merged[0].listenSeconds, 200)
    }

    /// availableYears：仅含 <120 session 的历史年份被排除。
    func testAvailableYearsExcludesBelowThresholdYear() {
        let end2024 = utcDate(2024, 6, 1, 12)
        // 2024 年仅一条 119 → 排除，不贡献 2024
        let closed119 = rec(workID: 1, startedAt: utcDate(2024, 6, 1, 10), endedAt: end2024,
                            listenSeconds: 119, isClosed: true, statisticalDay: "2024-06-01")
        // 2023 年一条 200 → 纳入，贡献 2023
        let closed200 = rec(workID: 1, startedAt: utcDate(2023, 6, 1, 10), endedAt: utcDate(2023, 6, 1, 12),
                            listenSeconds: 200, isClosed: true, statisticalDay: "2023-06-01")
        let years = ListeningStatistics.availableYears([closed119, closed200], calendar: utcCal,
                                                       referenceDate: utcDate(2026, 7, 1))
        XCTAssertEqual(years, [2026, 2023], "2024（仅 119）排除；2023（200）保留 + 当前年")
    }

    /// projected 辅助：过滤等价于 includeInProjection 逐条判定（不看 active/closed）。
    func testProjectedFiltersConsistently() {
        let end = utcDate(2026, 1, 1, 12)
        let closed119 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10), endedAt: end,
                            listenSeconds: 119, isClosed: true, statisticalDay: "2026-01-01")
        let closed120 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10), endedAt: end,
                            listenSeconds: 120, isClosed: true, statisticalDay: "2026-01-01")
        let active1 = rec(workID: 1, startedAt: utcDate(2026, 1, 1, 10), endedAt: nil,
                          listenSeconds: 1, isClosed: false, statisticalDay: "2026-01-01")
        let result = ListeningStatistics.projected([closed119, closed120, active1])
        XCTAssertEqual(result.count, 1, "仅 120 保留；119 与 active 1 秒均排除")
        XCTAssertTrue(result.contains(closed120))
        XCTAssertFalse(result.contains(closed119))
        XCTAssertFalse(result.contains(active1))
    }
}

// MARK: - 测试专用便利构造器

/// 测试专用构造器，避免默认 UUID 的随机性进入生产统计 API。
private extension ListeningSessionRecord {
    init(workID: Int,
         startedAt: Date,
         endedAt: Date? = nil,
         listenSeconds: Double = 0,
         isClosed: Bool = false,
         trackCount: Int = 0,
         statisticalDay: String = "",
         trackTitle: String = "",
         workTitle: String = "",
         completed: Bool = false) {
        self.init(from: ListeningSession(
            sessionID: UUID().uuidString,
            workID: workID,
            trackHash: nil,
            trackTitle: trackTitle,
            startedAt: startedAt,
            endedAt: endedAt,
            listenSeconds: listenSeconds,
            isClosed: isClosed,
            revision: 0,
            createdAt: startedAt,
            updatedAt: startedAt,
            workTitle: workTitle,
            circleName: "",
            sourceID: "",
            lastActiveAt: startedAt,
            trackCount: trackCount,
            completed: completed,
            statisticalDay: statisticalDay,
            artworkURL: ""
        ))
    }
}
