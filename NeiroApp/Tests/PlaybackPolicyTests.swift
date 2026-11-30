import XCTest
@testable import Neiro

/// 继续收听资格策略测试（边界：position 5s、remaining 10s、completed、空 hash）。
final class ResumeEligibilityPolicyTests: XCTestCase {
    private let policy = ResumeEligibilityPolicy()

    func testCompletedIsIneligible() {
        let r = policy.evaluate(position: 100, duration: 300, trackHash: "1/f1", isCompleted: true)
        XCTAssertEqual(r, .ineligible(reason: .completed))
    }

    func testMissingTrackHashIsIneligible() {
        let rNil = policy.evaluate(position: 100, duration: 300, trackHash: nil, isCompleted: false)
        XCTAssertEqual(rNil, .ineligible(reason: .missingTrackHash))
        let rEmpty = policy.evaluate(position: 100, duration: 300, trackHash: "", isCompleted: false)
        XCTAssertEqual(rEmpty, .ineligible(reason: .missingTrackHash))
    }

    /// position < 5s 太短。
    func testPositionTooShortIsIneligible() {
        let r = policy.evaluate(position: 4, duration: 300, trackHash: "1/f1", isCompleted: false)
        XCTAssertEqual(r, .ineligible(reason: .positionTooShort))
    }

    /// position == 5s 为 eligible（边界包含）。
    func testPositionBoundary5sIsEligible() {
        let r = policy.evaluate(position: 5, duration: 300, trackHash: "1/f1", isCompleted: false)
        XCTAssertEqual(r, .eligible)
    }

    /// remaining < 10s 接近结尾。
    func testNearEndIsIneligible() {
        let r = policy.evaluate(position: 295, duration: 300, trackHash: "1/f1", isCompleted: false)
        XCTAssertEqual(r, .ineligible(reason: .nearEnd))
    }

    /// remaining == 10s 为 eligible（边界包含）。
    func testNearEndBoundary10sIsEligible() {
        let r = policy.evaluate(position: 290, duration: 300, trackHash: "1/f1", isCompleted: false)
        XCTAssertEqual(r, .eligible)
    }

    /// duration 未知（<=0）时跳过 nearEnd 判定。
    func testUnknownDurationSkipsNearEnd() {
        let r = policy.evaluate(position: 100, duration: 0, trackHash: "1/f1", isCompleted: false)
        XCTAssertEqual(r, .eligible)
    }

    /// 全条件满足时 eligible。
    func testAllConditionsMetIsEligible() {
        let r = policy.evaluate(position: 50, duration: 300, trackHash: "1/f1", isCompleted: false)
        XCTAssertEqual(r, .eligible)
    }

    /// 优先级：completed 高于 missingHash。
    func testPriorityCompletedOverMissingHash() {
        let r = policy.evaluate(position: 50, duration: 300, trackHash: nil, isCompleted: true)
        XCTAssertEqual(r, .ineligible(reason: .completed))
    }
}

/// 统计日策略测试（可注入 dayBoundaryHour，测试 0 点与 5 点边界）。
final class StatisticsDayPolicyTests: XCTestCase {
    /// 注入固定 Calendar（UTC），dayBoundaryHour=0（自然日）。
    func testStatisticsDayStartOfDayBoundary0() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let policy = StatisticsDayPolicy(calendar: cal, dayBoundaryHour: 0)
        // 2024-01-15 13:45:30 UTC
        let date = Date(timeIntervalSince1970: 1_705_326_330)
        let day = policy.statisticsDay(for: date)
        // 0 点边界：startOfDay = 2024-01-15 00:00:00 UTC
        let expected = Date(timeIntervalSince1970: 1_705_276_800)
        XCTAssertEqual(day, expected)
    }

    /// dayBoundaryHour=5：凌晨 3 点属于前一日的统计日。
    func testStatisticsDayBoundary5EarlyMorningBelongsPrevDay() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let policy = StatisticsDayPolicy(calendar: cal, dayBoundaryHour: 5)
        // 2024-01-15 03:00:00 UTC（早于 5 点，统计日为 2024-01-14 05:00:00）
        let date = Date(timeIntervalSince1970: 1_705_287_600)
        let day = policy.statisticsDay(for: date)
        // 2024-01-14 05:00:00 UTC
        let expected = Date(timeIntervalSince1970: 1_705_208_400)
        XCTAssertEqual(day, expected)
    }

    /// dayBoundaryHour=5：上午 10 点属于当日的统计日。
    func testStatisticsDayBoundary5LateMorningBelongsSameDay() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let policy = StatisticsDayPolicy(calendar: cal, dayBoundaryHour: 5)
        // 2024-01-15 10:00:00 UTC（>= 5 点，统计日为 2024-01-15 05:00:00）
        let date = Date(timeIntervalSince1970: 1_705_312_800)
        let day = policy.statisticsDay(for: date)
        // 2024-01-15 05:00:00 UTC
        let expected = Date(timeIntervalSince1970: 1_705_294_800)
        XCTAssertEqual(day, expected)
    }

    /// dayBoundaryHour=5：恰好 5:00:00 属于当日统计日（边界包含，>= 阈值）。
    func testStatisticsDayBoundary5ExactlyAtBoundary() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let policy = StatisticsDayPolicy(calendar: cal, dayBoundaryHour: 5)
        // 2024-01-15 05:00:00 UTC
        let date = Date(timeIntervalSince1970: 1_705_294_800)
        let day = policy.statisticsDay(for: date)
        XCTAssertEqual(day, date, "5:00:00 恰好属于当日统计日起点")
    }

    /// 同一统计日不同时刻归一化到同一统计日。
    func testSameStatisticsDayDifferentTimeNormalizes() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let policy = StatisticsDayPolicy(calendar: cal, dayBoundaryHour: 5)
        // 2024-01-15 06:00 与 2024-01-15 23:00 都属于 2024-01-15 05:00 统计日
        let morning = Date(timeIntervalSince1970: 1_705_298_400)
        let evening = Date(timeIntervalSince1970: 1_705_359_600)
        XCTAssertEqual(policy.statisticsDay(for: morning),
                       policy.statisticsDay(for: evening))
        XCTAssertTrue(policy.isSameStatisticsDay(morning, evening))
    }

    /// 跨统计日归一化不同。
    func testDifferentStatisticsDaysNormalizeDifferently() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let policy = StatisticsDayPolicy(calendar: cal, dayBoundaryHour: 5)
        // 2024-01-15 03:00（属 2024-01-14 05:00）与 2024-01-15 06:00（属 2024-01-15 05:00）
        let early = Date(timeIntervalSince1970: 1_705_287_600)
        let late = Date(timeIntervalSince1970: 1_705_298_400)
        XCTAssertNotEqual(policy.statisticsDay(for: early), policy.statisticsDay(for: late))
        XCTAssertFalse(policy.isSameStatisticsDay(early, late))
    }

    /// byAddingDays 使用 Calendar.date(byAdding:) 处理月/闰年边界。
    func testStatisticsDayByAddingDays() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let policy = StatisticsDayPolicy(calendar: cal, dayBoundaryHour: 0)
        // 2024-02-28（闰年）+ 1 天 = 2024-02-29
        let base = Date(timeIntervalSince1970: 1_709_078_400)     // 2024-02-28 00:00 UTC
        let next = policy.statisticsDay(byAddingDays: 1, to: base)
        XCTAssertNotNil(next)
        let expected = Date(timeIntervalSince1970: 1_709_164_800)  // 2024-02-29 00:00 UTC
        XCTAssertEqual(next, expected)
    }

    /// 越界 dayBoundaryHour 回退到 0（不崩溃）。
    func testInvalidDayBoundaryHourFallsBackTo0() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let policyTooHigh = StatisticsDayPolicy(calendar: cal, dayBoundaryHour: 24)
        XCTAssertEqual(policyTooHigh.dayBoundaryHour, 0)
        let policyNeg = StatisticsDayPolicy(calendar: cal, dayBoundaryHour: -1)
        XCTAssertEqual(policyNeg.dayBoundaryHour, 0)
    }
}

/// 会话切分策略测试（默认 1800 + 多维输入）。
final class SessionSplitPolicyTests: XCTestCase {
    /// 默认阈值为 1800 秒（30 分钟）。
    func testDefaultSplitInterval1800() {
        XCTAssertEqual(SessionSplitPolicy().splitInterval, 1800)
    }

    /// 无上次事件时必须开始新会话。
    func testNoLastEventShouldSplit() {
        let policy = SessionSplitPolicy(splitInterval: 1800)
        XCTAssertTrue(policy.shouldSplit(previousWorkID: nil,
                                         currentWorkID: 1,
                                         previousStatisticalDay: nil,
                                         currentStatisticalDay: "2024-01-15",
                                         lastEventAt: nil,
                                         currentAt: Date(timeIntervalSince1970: 100)))
    }

    /// 切作品触发切分。
    func testSwitchWorkShouldSplit() {
        let policy = SessionSplitPolicy(splitInterval: 1800)
        XCTAssertTrue(policy.shouldSplit(previousWorkID: 1,
                                         currentWorkID: 2,
                                         previousStatisticalDay: "2024-01-15",
                                         currentStatisticalDay: "2024-01-15",
                                         lastEventAt: Date(timeIntervalSince1970: 100),
                                         currentAt: Date(timeIntervalSince1970: 110)))
    }

    /// 跨统计日触发切分。
    func testCrossStatisticalDayShouldSplit() {
        let policy = SessionSplitPolicy(splitInterval: 1800)
        XCTAssertTrue(policy.shouldSplit(previousWorkID: 1,
                                         currentWorkID: 1,
                                         previousStatisticalDay: "2024-01-15",
                                         currentStatisticalDay: "2024-01-16",
                                         lastEventAt: Date(timeIntervalSince1970: 100),
                                         currentAt: Date(timeIntervalSince1970: 110)))
    }

    /// 静默 > 1800 触发切分。
    func testSilenceExceeds1800ShouldSplit() {
        let policy = SessionSplitPolicy(splitInterval: 1800)
        XCTAssertTrue(policy.shouldSplit(previousWorkID: 1,
                                         currentWorkID: 1,
                                         previousStatisticalDay: "2024-01-15",
                                         currentStatisticalDay: "2024-01-15",
                                         lastEventAt: Date(timeIntervalSince1970: 0),
                                         currentAt: Date(timeIntervalSince1970: 1801)))
    }

    /// 静默 == 1800 不切分（> 严格）。
    func testSilenceEquals1800NoSplit() {
        let policy = SessionSplitPolicy(splitInterval: 1800)
        XCTAssertFalse(policy.shouldSplit(previousWorkID: 1,
                                          currentWorkID: 1,
                                          previousStatisticalDay: "2024-01-15",
                                          currentStatisticalDay: "2024-01-15",
                                          lastEventAt: Date(timeIntervalSince1970: 0),
                                          currentAt: Date(timeIntervalSince1970: 1800)))
    }

    /// 同作品同统计日静默 < 1800 不切分。
    func testSameWorkSameDayShortSilenceNoSplit() {
        let policy = SessionSplitPolicy(splitInterval: 1800)
        XCTAssertFalse(policy.shouldSplit(previousWorkID: 1,
                                          currentWorkID: 1,
                                          previousStatisticalDay: "2024-01-15",
                                          currentStatisticalDay: "2024-01-15",
                                          lastEventAt: Date(timeIntervalSince1970: 0),
                                          currentAt: Date(timeIntervalSince1970: 300)))
    }

    /// 统计日为空字符串视为未知不切分（保守）。
    func testEmptyStatisticalDayNoSplit() {
        let policy = SessionSplitPolicy(splitInterval: 1800)
        XCTAssertFalse(policy.shouldSplit(previousWorkID: 1,
                                          currentWorkID: 1,
                                          previousStatisticalDay: "",
                                          currentStatisticalDay: "",
                                          lastEventAt: Date(timeIntervalSince1970: 0),
                                          currentAt: Date(timeIntervalSince1970: 300)))
    }

    /// 简化入口：间隔超过阈值切分。
    func testSimpleEntryIntervalExceedsThreshold() {
        let policy = SessionSplitPolicy(splitInterval: 1800)
        XCTAssertTrue(policy.shouldSplit(lastEventAt: Date(timeIntervalSince1970: 0),
                                         currentAt: Date(timeIntervalSince1970: 1801)))
    }

    /// 简化入口：无上次事件切分。
    func testSimpleEntryNoLastEvent() {
        let policy = SessionSplitPolicy(splitInterval: 1800)
        XCTAssertTrue(policy.shouldSplit(lastEventAt: nil, currentAt: Date(timeIntervalSince1970: 100)))
    }
}
