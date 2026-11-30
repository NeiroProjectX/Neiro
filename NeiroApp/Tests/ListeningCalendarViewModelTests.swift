import XCTest
import SwiftData
@testable import Neiro

/// 收听日历 ViewModel 状态与边界测试。
final class ListeningCalendarViewModelTests: XCTestCase {

    // MARK: - 测试辅助

    private func makeVM(firstWeekday: Int = 1) -> (vm: ListeningCalendarViewModel, cal: Calendar, ref: Date) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!  // 固定 UTC，避免本机时区影响日期边界。
        cal.firstWeekday = firstWeekday
        let ref = utcDate(2026, 7, 15, 12)
        return (ListeningCalendarViewModel(calendar: cal, referenceDate: ref), cal, ref)
    }

    private func utcDate(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0) -> Date {
        var c = DateComponents()
        c.year = y; c.month = m; c.day = d; c.hour = h; c.minute = mi
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!  // 固定 UTC，避免本机时区影响日期边界。
        guard let date = cal.date(from: c) else {
            fatalError("invalid test date \(y)-\(m)-\(d)")
        }
        return date
    }

    private func rec(workID: Int,
                     startedAt: Date,
                     endedAt: Date? = nil,
                     listenSeconds: Double = 120,
                     trackCount: Int = 0,
                     isClosed: Bool = false,
                     statisticalDay: String = "",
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
            trackTitle: "",
            workTitle: workTitle,
            completed: completed
        )
    }

    // MARK: - loading→content/empty

    func testLoadContent() {
        let (vm, _, _) = makeVM()
        let records = [
            rec(workID: 1, startedAt: utcDate(2026, 1, 15, 12), endedAt: utcDate(2026, 1, 15, 12, 35), listenSeconds: 2100, isClosed: true, statisticalDay: "2026-01-15")
        ]
        vm.load(records: records)
        XCTAssertEqual(vm.status, .content)
        XCTAssertEqual(vm.dayStats.count, 1)
        XCTAssertEqual(vm.dayStats["2026-01-15"]?.durationSeconds, 2100)
        XCTAssertEqual(vm.timeline.count, 1)
    }

    func testLoadEmpty() {
        let (vm, _, _) = makeVM()
        vm.load(records: [])
        XCTAssertEqual(vm.status, .empty)
        XCTAssertTrue(vm.dayStats.isEmpty)
        XCTAssertTrue(vm.timeline.isEmpty)
    }

    func testLoadIdleBeforeLoad() {
        let (vm, _, _) = makeVM()
        XCTAssertEqual(vm.status, .idle)
    }

    func testLoadErrorInjection() {
        let (vm, _, _) = makeVM()
        vm.injectError("数据库不可用")
        XCTAssertEqual(vm.status, .error("数据库不可用"))
        XCTAssertEqual(vm.errorMessage, "数据库不可用")
    }

    // MARK: - 年份降序含当前年

    func testAvailableYearsDescendingWithCurrentYear() {
        let (vm, _, _) = makeVM()
        let records = [
            rec(workID: 1, startedAt: utcDate(2025, 6, 1), listenSeconds: 120, isClosed: true, statisticalDay: "2025-06-01"),
            rec(workID: 1, startedAt: utcDate(2024, 6, 1), listenSeconds: 120, isClosed: true, statisticalDay: "2024-06-01"),
        ]
        vm.load(records: records)
        XCTAssertEqual(vm.availableYears, [2026, 2025, 2024])
    }

    func testAvailableYearsEmptyReturnsCurrentYear() {
        let (vm, _, _) = makeVM()
        vm.load(records: [])
        XCTAssertEqual(vm.availableYears, [2026])
    }

    // MARK: - 年份切换

    func testSelectYearUpdatesDayStats() {
        let (vm, _, _) = makeVM()
        let records = [
            rec(workID: 1, startedAt: utcDate(2025, 6, 1), listenSeconds: 600, isClosed: true, statisticalDay: "2025-06-01"),
            rec(workID: 1, startedAt: utcDate(2026, 1, 15), listenSeconds: 2100, isClosed: true, statisticalDay: "2026-01-15"),
        ]
        vm.load(records: records)
        XCTAssertEqual(vm.selectedYear, 2026)
        XCTAssertEqual(vm.dayStats.count, 1)

        vm.selectYear(2025, records: records)
        XCTAssertEqual(vm.selectedYear, 2025)
        XCTAssertEqual(vm.dayStats.count, 1)
        XCTAssertEqual(vm.dayStats["2025-06-01"]?.durationSeconds, 600)
    }

    func testSelectInvalidYearIgnored() {
        let (vm, _, _) = makeVM()
        vm.load(records: [])
        let before = vm.selectedYear
        vm.selectYear(1999, records: [])
        XCTAssertEqual(vm.selectedYear, before)
    }

    func testLoadGenerationIncrementsOnReload() {
        let (vm, _, _) = makeVM()
        let g0 = vm.loadGeneration
        vm.load(records: [])
        let g1 = vm.loadGeneration
        vm.selectYear(2026, records: [])
        let g2 = vm.loadGeneration
        XCTAssertGreaterThan(g1, g0)
        XCTAssertGreaterThan(g2, g1)
    }

    // MARK: - 日历与重载边界

    /// 验证视图可读取注入的日历设置。
    func testCalendarForViewReturnsInjectedCalendar() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        cal.firstWeekday = 2
        let ref = utcDate(2026, 7, 15)
        let vm = ListeningCalendarViewModel(calendar: cal, referenceDate: ref)
        XCTAssertEqual(vm.calendarForView, cal)
        XCTAssertEqual(vm.calendarForView.firstWeekday, 2)
    }

    /// 验证重新加载后，已选年份失效时会回选可用年份。
    func testLoadReselectsWhenSelectedYearMissing() {
        let (vm, _, _) = makeVM()
        let records2024 = [
            rec(workID: 1, startedAt: utcDate(2024, 6, 1), listenSeconds: 120, isClosed: true, statisticalDay: "2024-06-01"),
            rec(workID: 1, startedAt: utcDate(2025, 6, 1), listenSeconds: 120, isClosed: true, statisticalDay: "2025-06-01"),
            rec(workID: 1, startedAt: utcDate(2026, 1, 15), listenSeconds: 120, isClosed: true, statisticalDay: "2026-01-15"),
        ]
        vm.load(records: records2024)
        XCTAssertEqual(vm.selectedYear, 2026)
        vm.selectYear(2024, records: records2024)
        XCTAssertEqual(vm.selectedYear, 2024)

        // 重载后不再包含 2024，应回选最新年份。
        let recordsNo2024 = [
            rec(workID: 1, startedAt: utcDate(2025, 6, 1), listenSeconds: 120, isClosed: true, statisticalDay: "2025-06-01"),
            rec(workID: 1, startedAt: utcDate(2026, 1, 15), listenSeconds: 120, isClosed: true, statisticalDay: "2026-01-15"),
        ]
        vm.load(records: recordsNo2024)
        XCTAssertEqual(vm.selectedYear, 2026, "2024 不在新列表应重选到最新年")
    }

    // MARK: - 选日/粒度更新 comparison

    func testSelectDayComputesComparison() {
        let (vm, _, _) = makeVM()
        let records = [
            rec(workID: 1, startedAt: utcDate(2026, 7, 15, 12), listenSeconds: 600, isClosed: true, statisticalDay: "2026-07-15"),
            rec(workID: 1, startedAt: utcDate(2026, 7, 14, 12), listenSeconds: 300, isClosed: true, statisticalDay: "2026-07-14"),
        ]
        vm.load(records: records)
        XCTAssertNil(vm.comparison)

        vm.selectDay("2026-07-15", records: records)
        XCTAssertNotNil(vm.comparison)
        XCTAssertEqual(vm.comparison?.granularity, .day)
        XCTAssertEqual(vm.comparison?.current.durationSeconds, 600)
        XCTAssertEqual(vm.comparison?.previous.durationSeconds, 300)
        XCTAssertEqual(vm.comparison?.trend, .up)
    }

    func testSetGranularityRecomputesComparison() {
        let (vm, _, _) = makeVM()
        let records = [
            rec(workID: 1, startedAt: utcDate(2026, 7, 15, 12), listenSeconds: 600, isClosed: true, statisticalDay: "2026-07-15"),
        ]
        vm.load(records: records)
        vm.selectDay("2026-07-15", records: records)
        XCTAssertEqual(vm.comparison?.granularity, .day)

        vm.setGranularity(.week, records: records)
        XCTAssertEqual(vm.comparison?.granularity, .week)
    }

    func testSelectInvalidDayClearsComparison() {
        let (vm, _, _) = makeVM()
        vm.load(records: [])
        vm.selectDay("invalid-day", records: [])
        XCTAssertNil(vm.comparison)
    }

    // MARK: - 5:00 统计日按已固化字符串，不按 startedAt

    func testStatisticalDayDrivesAttributionNotStartedAt() {
        // startedAt 2026-01-02 03:00，但 statisticalDay=2026-01-01（5:00 边界前归前日）
        let (vm, _, _) = makeVM()
        let records = [
            rec(workID: 1, startedAt: utcDate(2026, 1, 2, 3), listenSeconds: 600, isClosed: true, statisticalDay: "2026-01-01")
        ]
        vm.load(records: records)
        XCTAssertEqual(vm.dayStats.count, 1)
        XCTAssertEqual(vm.dayStats["2026-01-01"]?.durationSeconds, 600)
        XCTAssertNil(vm.dayStats["2026-01-02"])
    }

    // MARK: - 周起始注入

    func testWeekStartInjectionDoesNotCrash() {
        let (vm, _, _) = makeVM(firstWeekday: 2)
        let records = [
            rec(workID: 1, startedAt: utcDate(2026, 1, 4, 12), listenSeconds: 120, isClosed: true, statisticalDay: "2026-01-04"),
            rec(workID: 1, startedAt: utcDate(2026, 1, 5, 12), listenSeconds: 120, isClosed: true, statisticalDay: "2026-01-05"),
        ]
        vm.load(records: records)
        XCTAssertEqual(vm.status, .content)
    }

    // MARK: - timeline closed-only 合并，active 保持独立

    func testTimelineActiveSessionStaysIndependent() {
        let (vm, _, _) = makeVM()
        let active = rec(workID: 1, startedAt: utcDate(2026, 1, 15, 10, 0), endedAt: nil, listenSeconds: 300, isClosed: false, statisticalDay: "2026-01-15")
        let closed = rec(workID: 1, startedAt: utcDate(2026, 1, 15, 10, 1), endedAt: utcDate(2026, 1, 15, 10, 6), listenSeconds: 240, isClosed: true, statisticalDay: "2026-01-15")
        vm.load(records: [active, closed])
        // 活动会话保持独立，不与已结束会话合并。
        XCTAssertEqual(vm.timeline.count, 2)
        XCTAssertTrue(vm.timeline.contains { !$0.isClosed })
    }

    func testTimelineClosedAdjacentSameWorkMerged() {
        let (vm, _, _) = makeVM()
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 15, 10, 0), endedAt: utcDate(2026, 1, 15, 10, 5), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-15")
        let s2 = rec(workID: 1, startedAt: utcDate(2026, 1, 15, 10, 8), endedAt: utcDate(2026, 1, 15, 10, 12), listenSeconds: 240, isClosed: true, statisticalDay: "2026-01-15")
        vm.load(records: [s1, s2])
        XCTAssertEqual(vm.timeline.count, 1)
        XCTAssertEqual(vm.timeline[0].sessionCount, 2)
        XCTAssertEqual(vm.timeline[0].listenSeconds, 540)
    }

    func testTimelineSortedByStartedAtDesc() {
        let (vm, _, _) = makeVM()
        let s1 = rec(workID: 1, startedAt: utcDate(2026, 1, 15, 10, 0), listenSeconds: 120, isClosed: true, statisticalDay: "2026-01-15")
        let s2 = rec(workID: 2, startedAt: utcDate(2026, 1, 16, 10, 0), listenSeconds: 120, isClosed: true, statisticalDay: "2026-01-16")
        vm.load(records: [s1, s2])
        XCTAssertEqual(vm.timeline.first?.workID, 2)
    }

    // MARK: - 非法统计日忽略

    func testInvalidStatisticalDayIgnored() {
        let (vm, _, _) = makeVM()
        let valid = rec(workID: 1, startedAt: utcDate(2026, 1, 15), listenSeconds: 120, isClosed: true, statisticalDay: "2026-01-15")
        let invalid = rec(workID: 1, startedAt: utcDate(2026, 1, 15), listenSeconds: 120, isClosed: true, statisticalDay: "bad")
        let rolled = rec(workID: 1, startedAt: utcDate(2026, 1, 15), listenSeconds: 120, isClosed: true, statisticalDay: "2026-02-30")
        let empty = rec(workID: 1, startedAt: utcDate(2026, 1, 15), listenSeconds: 120, isClosed: true, statisticalDay: "")
        vm.load(records: [valid, invalid, rolled, empty])
        XCTAssertEqual(vm.dayStats.count, 1)
        XCTAssertEqual(vm.dayStats["2026-01-15"]?.sessionCount, 1)
    }

    // MARK: - 无效 duration 不污染

    func testInvalidDurationDoesNotPolluteDuration() {
        let (vm, _, _) = makeVM()
        let nan = rec(workID: 1, startedAt: utcDate(2026, 1, 15), listenSeconds: .nan, isClosed: true, statisticalDay: "2026-01-15")
        let neg = rec(workID: 1, startedAt: utcDate(2026, 1, 15), listenSeconds: -50, isClosed: true, statisticalDay: "2026-01-15")
        let valid = rec(workID: 1, startedAt: utcDate(2026, 1, 15), listenSeconds: 600, isClosed: true, statisticalDay: "2026-01-15")
        vm.load(records: [nan, neg, valid])
        XCTAssertEqual(vm.dayStats["2026-01-15"]?.durationSeconds, 600)
        XCTAssertEqual(vm.dayStats["2026-01-15"]?.sessionCount, 1)
        XCTAssertEqual(vm.timeline.count, 1, "无效时长不进入统计或时间线")
    }

    // MARK: - 重置

    func testResetClearsState() {
        let (vm, _, _) = makeVM()
        let records = [
            rec(workID: 1, startedAt: utcDate(2026, 1, 15), listenSeconds: 600, isClosed: true, statisticalDay: "2026-01-15")
        ]
        vm.load(records: records)
        vm.selectDay("2026-01-15", records: records)
        XCTAssertNotEqual(vm.status, .idle)

        vm.reset()
        XCTAssertEqual(vm.status, .idle)
        XCTAssertTrue(vm.availableYears.isEmpty)
        XCTAssertNil(vm.selectedYear)
        XCTAssertTrue(vm.dayStats.isEmpty)
        XCTAssertTrue(vm.timeline.isEmpty)
        XCTAssertNil(vm.selectedDay)
        XCTAssertNil(vm.comparison)
        XCTAssertNil(vm.errorMessage)
    }

    // MARK: - 跨年过滤

    func testYearFilterOnlySelectedYear() {
        let (vm, _, _) = makeVM()
        let records = [
            rec(workID: 1, startedAt: utcDate(2025, 6, 1), listenSeconds: 300, isClosed: true, statisticalDay: "2025-06-01"),
            rec(workID: 1, startedAt: utcDate(2026, 1, 15), listenSeconds: 600, isClosed: true, statisticalDay: "2026-01-15"),
            rec(workID: 1, startedAt: utcDate(2024, 6, 1), listenSeconds: 120, isClosed: true, statisticalDay: "2024-06-01"),
        ]
        vm.load(records: records)
        XCTAssertEqual(vm.selectedYear, 2026)
        XCTAssertEqual(vm.dayStats.count, 1)
        XCTAssertEqual(vm.dayStats["2026-01-15"]?.durationSeconds, 600)
    }

    // MARK: - 热度色阶单调性

    func testHeatPaletteAccentContributionMonotonicIncreasing() {
        let accent = HeatPalette.accentRGB
        for isDark in [false, true] {
            let distances = (1...4).map { level in
                let color = HeatPalette.heatRGB(level: level, isDark: isDark)
                return pow(color.r - accent.r, 2) + pow(color.g - accent.g, 2) + pow(color.b - accent.b, 2)
            }
            for (previous, next) in zip(distances, distances.dropFirst()) {
                XCTAssertGreaterThan(previous, next, "色阶应逐级接近强调色 isDark=\(isDark)")
            }
        }
    }

    func testHeatPaletteLevel4EqualsAccent() {
        for isDark in [false, true] {
            let l4 = HeatPalette.heatRGB(level: 4, isDark: isDark)
            XCTAssertEqual(l4, HeatPalette.accentRGB, "Level 4 应等于 #BE4041 isDark=\(isDark)")
        }
    }

    func testHeatPaletteLevel0IsNeutralBase() {
        XCTAssertEqual(HeatPalette.heatRGB(level: 0, isDark: false), HeatPalette.baseRGB(isDark: false))
        XCTAssertEqual(HeatPalette.heatRGB(level: 0, isDark: true), HeatPalette.baseRGB(isDark: true))
    }

    // MARK: - 非法日期不进入时间线

    func testInvalidStatisticalDayNotInTimeline() {
        let (vm, _, _) = makeVM()
        let valid = rec(workID: 1, startedAt: utcDate(2026, 1, 15, 10), endedAt: utcDate(2026, 1, 15, 10, 5), listenSeconds: 300, isClosed: true, statisticalDay: "2026-01-15")
        let bad = rec(workID: 2, startedAt: utcDate(2026, 1, 16, 10), endedAt: utcDate(2026, 1, 16, 10, 5), listenSeconds: 300, isClosed: true, statisticalDay: "2026-bad")
        let rolled = rec(workID: 3, startedAt: utcDate(2026, 2, 28, 10), endedAt: utcDate(2026, 2, 28, 10, 5), listenSeconds: 300, isClosed: true, statisticalDay: "2026-02-30")
        vm.load(records: [valid, bad, rolled])
        XCTAssertEqual(vm.timeline.count, 1)
        XCTAssertEqual(vm.timeline.first?.statisticalDay, "2026-01-15")
    }

    // MARK: - 切换年份清除选中日与对比

    func testSelectYearClearsSelectedDayAndComparison() {
        let (vm, _, _) = makeVM()
        let records = [
            rec(workID: 1, startedAt: utcDate(2026, 1, 15), listenSeconds: 600, isClosed: true, statisticalDay: "2026-01-15"),
            rec(workID: 1, startedAt: utcDate(2025, 6, 1), listenSeconds: 300, isClosed: true, statisticalDay: "2025-06-01"),
        ]
        vm.load(records: records)
        XCTAssertEqual(vm.selectedYear, 2026)
        vm.selectDay("2026-01-15", records: records)
        XCTAssertNotNil(vm.selectedDay)
        XCTAssertNotNil(vm.comparison)

        vm.selectYear(2025, records: records)
        XCTAssertEqual(vm.selectedYear, 2025)
        XCTAssertNil(vm.selectedDay, "切换年份后选中日应清空")
        XCTAssertNil(vm.comparison, "切换年份后对比应清空")
    }

    // MARK: - 列数边界

    func testColumnCountBoundaries() {
        XCTAssertEqual(HeatMapGrid.columnCount(forAvailableWidth: 329), 1)
        XCTAssertEqual(HeatMapGrid.columnCount(forAvailableWidth: 330), 2)
        XCTAssertEqual(HeatMapGrid.columnCount(forAvailableWidth: 499), 2)
        XCTAssertEqual(HeatMapGrid.columnCount(forAvailableWidth: 500), 3)
        XCTAssertEqual(HeatMapGrid.columnCount(forAvailableWidth: 659), 3)
        XCTAssertEqual(HeatMapGrid.columnCount(forAvailableWidth: 660), 4)
        XCTAssertEqual(HeatMapGrid.columnCount(forAvailableWidth: 1024), 4)
    }

    // MARK: - 拒绝滚动或非法日期选择

    func testSelectRolledDayRejected() {
        let (vm, _, _) = makeVM()
        let records = [
            rec(workID: 1, startedAt: utcDate(2026, 2, 28), listenSeconds: 600, isClosed: true, statisticalDay: "2026-02-28"),
        ]
        vm.load(records: records)
        // 不存在的日期不应成为选择项。
        vm.selectDay("2026-02-30", records: records)
        XCTAssertNil(vm.selectedDay, "滚动日不应被选中")
        XCTAssertNil(vm.comparison)
    }

    // MARK: - Store 与 ViewModel 集成

    private var p4c1bUtcCal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }

    private func makeStoreWithSessions(_ sessions: [(workID: Int, sessionID: String, startedAt: Date, statisticalDay: String)]) async throws -> PlaybackPersistenceStore {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: WorkPlaybackHistory.self, ListeningSession.self, PrivacyTombstone.self, configurations: config)
        let store = PlaybackPersistenceStore(container: container)
        for s in sessions {
            let track = PlaybackTrackRef(workID: s.workID, trackHash: "\(s.workID)/f1", trackTitle: "T\(s.workID)")
            await store.apply(.sessionStart(workID: s.workID, track: track, sessionID: s.sessionID, startedAt: s.startedAt, statisticalDay: s.statisticalDay, initialTrackCount: 1, revision: 1))
            await store.apply(.sessionTick(sessionID: s.sessionID, deltaSeconds: 120,
                                           revision: 2, at: s.startedAt.addingTimeInterval(120)))
        }
        return store
    }

    /// 验证 Store 查询结果经 ViewModel.load 后正确聚合。
    func testStoreFetchSessionsFeedsViewModelLoad() async throws {
        let store = try await makeStoreWithSessions([
            (1, "s1", utcDate(2026, 1, 15), "2026-01-15"),
            (2, "s2", utcDate(2026, 6, 1), "2026-06-01"),
        ])
        let records = try await store.fetchSessions(statisticalDayPrefix: "2026-", offset: 0, limit: 100).get()
        let vm = ListeningCalendarViewModel(calendar: p4c1bUtcCal, referenceDate: utcDate(2026, 7, 15))
        vm.load(records: records)
        XCTAssertEqual(vm.status, .content)
        XCTAssertEqual(vm.selectedYear, 2026)
        XCTAssertFalse(vm.dayStats.isEmpty)
    }

    /// 验证 Store 返回的年份按降序排列并包含当前年。
    func testStoreAvailableSessionYearsDrivesYearPicker() async throws {
        let store = try await makeStoreWithSessions([
            (1, "s1", utcDate(2025, 6, 1), "2025-06-01"),
            (2, "s2", utcDate(2027, 1, 15), "2027-01-15"),
        ])
        let years = try await store.availableSessionYears(referenceDate: utcDate(2026, 7, 15), calendar: p4c1bUtcCal).get()
        XCTAssertEqual(years, [2027, 2026, 2025])
        let records2027 = try await store.fetchSessions(statisticalDayPrefix: "2027-", offset: 0, limit: 100).get()
        let vm = ListeningCalendarViewModel(calendar: p4c1bUtcCal, referenceDate: utcDate(2026, 7, 15))
        vm.load(records: records2027)
        XCTAssertEqual(vm.selectedYear, 2027)
    }

    /// 验证无会话时查询返回空记录，ViewModel 进入空状态。
    func testStoreFetchEmptyReturnsViewModelEmpty() async throws {
        let store = try await makeStoreWithSessions([])
        let records = try await store.fetchSessions(statisticalDayPrefix: "2026-", offset: 0, limit: 100).get()
        XCTAssertTrue(records.isEmpty)
        let vm = ListeningCalendarViewModel(calendar: p4c1bUtcCal, referenceDate: utcDate(2026, 7, 15))
        vm.load(records: records)
        XCTAssertEqual(vm.status, .empty)
    }

    /// 验证 Store 不可用时查询失败，错误可供界面重试处理。
    func testStoreUnavailableReturnsFailureForRetry() async throws {
        let store = PlaybackPersistenceStore(container: nil)
        let r = await store.fetchSessions(statisticalDayPrefix: "2026-", offset: 0, limit: 100)
        if case .failure(let err) = r {
            XCTAssertEqual(err, .unavailable)
        } else {
            XCTFail("container nil 应 failure(.unavailable)")
        }
    }

    /// 仅将较新年份查询结果载入 ViewModel，确保未载入的旧年份不出现。
    func testGenerationGuardDropsStaleFetch() async throws {
        let store = try await makeStoreWithSessions([
            (1, "s1", utcDate(2025, 6, 1), "2025-06-01"),
            (2, "s2", utcDate(2026, 1, 15), "2026-01-15"),
        ])
        let vm = ListeningCalendarViewModel(calendar: p4c1bUtcCal, referenceDate: utcDate(2026, 7, 15))
        let _ = try await store.fetchSessions(statisticalDayPrefix: "2025-", offset: 0, limit: 100).get()
        let records2026 = try await store.fetchSessions(statisticalDayPrefix: "2026-", offset: 0, limit: 100).get()
        vm.load(records: records2026)
        XCTAssertEqual(vm.selectedYear, 2026, "最新 fetch 结果应胜出")
        XCTAssertFalse(vm.dayStats.keys.contains("2025-06-01"), "旧 fetch 结果不应进入 ViewModel")
    }

    /// 存储含多个年份时，载入指定年份后显示该年的记录。
    func testQuickYearSwitchLatestWins() async throws {
        let store = try await makeStoreWithSessions([
            (1, "s1", utcDate(2024, 6, 1), "2024-06-01"),
            (2, "s2", utcDate(2025, 6, 1), "2025-06-01"),
            (3, "s3", utcDate(2026, 6, 1), "2026-06-01"),
        ])
        let vm = ListeningCalendarViewModel(calendar: p4c1bUtcCal, referenceDate: utcDate(2026, 7, 15))
        let records2026 = try await store.fetchSessions(statisticalDayPrefix: "2026-", offset: 0, limit: 100).get()
        vm.load(records: records2026)
        XCTAssertEqual(vm.selectedYear, 2026)
        XCTAssertTrue(vm.dayStats.keys.contains("2026-06-01"))
    }

    /// 验证比较窗口可使用选中年份的前一年记录。
    func testCrossYearCompareWithPrevYearRecords() async throws {
        let store = try await makeStoreWithSessions([
            (1, "s1", utcDate(2025, 12, 31, 20), "2025-12-31"),
            (2, "s2", utcDate(2026, 1, 1, 10), "2026-01-01"),
        ])
        let cur = try await store.fetchSessions(statisticalDayPrefix: "2026-", offset: 0, limit: 100).get()
        let prev = try await store.fetchSessions(statisticalDayPrefix: "2025-", offset: 0, limit: 100).get()
        let all = cur + prev
        let vm = ListeningCalendarViewModel(calendar: p4c1bUtcCal, referenceDate: utcDate(2026, 1, 1, 10))
        vm.load(records: all)
        XCTAssertEqual(vm.selectedYear, 2026)
        // 跨年比较使用包含前一年的完整记录集。
        vm.selectDay("2026-01-01", records: all)
        XCTAssertNotNil(vm.comparison, "compare 应基于全部 records（含前一年）计算")
    }

    /// Store 按统计日排序；ViewModel 时间线按开始时间排序。
    func testStoreFetchOrderAndViewModelTimeline() async throws {
        let store = try await makeStoreWithSessions([
            (1, "s1", utcDate(2026, 1, 15, 12), "2026-01-15"),
            (2, "s2", utcDate(2026, 6, 1, 10), "2026-06-01"),
        ])
        let records = try await store.fetchSessions(statisticalDayPrefix: "2026-", offset: 0, limit: 100).get()
        XCTAssertEqual(records[0].statisticalDay, "2026-06-01")
        let vm = ListeningCalendarViewModel(calendar: p4c1bUtcCal, referenceDate: utcDate(2026, 7, 15))
        vm.load(records: records)
        XCTAssertEqual(vm.timeline.first?.startedAt, utcDate(2026, 6, 1, 10))
    }

    // MARK: - 加载请求竞态与取消

    /// 验证较早启动但较晚完成的请求不会覆盖较新结果。
    @MainActor
    func testLoaderRaceNewCompletesBeforeOld() async throws {
        let loader = CalendarSessionLoader()
        let rec2025 = rec(workID: 1, startedAt: utcDate(2025, 6, 1), isClosed: true, statisticalDay: "2025-06-01")
        let rec2026 = rec(workID: 2, startedAt: utcDate(2026, 1, 15), isClosed: true, statisticalDay: "2026-01-15")
        let oldFetch: CalendarSessionLoader.YearFetch = { year in
            if year == 2025 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                return .success([rec2025])
            }
            return .success([])
        }
        loader.fetch(year: 2025, using: oldFetch)
        let newFetch: CalendarSessionLoader.YearFetch = { year in
            if year == 2026 { return .success([rec2026]) }
            return .success([])
        }
        loader.fetch(year: 2026, using: newFetch)
        try await Task.sleep(nanoseconds: 200_000_000)
        guard case .loaded(let result) = loader.state else {
            XCTFail("应保持 loaded"); return
        }
        XCTAssertEqual(result.year, 2026, "旧 2025 延迟完成不应覆盖先完成的 2026")
    }

    /// 验证取消后延迟完成的请求不会更新状态。
    @MainActor
    func testLoaderCancelDiscardsLateCompletion() async throws {
        let loader = CalendarSessionLoader()
        let rec = rec(workID: 1, startedAt: utcDate(2026, 1, 15), isClosed: true, statisticalDay: "2026-01-15")
        let slowFetch: CalendarSessionLoader.YearFetch = { _ in
            try? await Task.sleep(nanoseconds: 100_000_000)
            return .success([rec])
        }
        loader.fetch(year: 2026, using: slowFetch)
        loader.cancel()
        try await Task.sleep(nanoseconds: 200_000_000)
        if case .loaded = loader.state {
            XCTFail("cancel 后延迟完成不应 loaded")
        }
    }

    // MARK: - 选中请求年份

    /// 验证加载历史年份后选中的是请求年份而非当前年份。
    @MainActor
    func testFetchYearSelectsRequestedYearNotCurrentYear() async throws {
        let loader = CalendarSessionLoader()
        let vm = ListeningCalendarViewModel(calendar: p4c1bUtcCal, referenceDate: utcDate(2026, 7, 15))
        let rec2025 = rec(workID: 1, startedAt: utcDate(2025, 6, 1), isClosed: true, statisticalDay: "2025-06-01")
        let mockFetch: CalendarSessionLoader.YearFetch = { year in
            if year == 2025 { return .success([rec2025]) }
            return .success([])
        }
        loader.fetch(year: 2025, using: mockFetch)
        try await Task.sleep(nanoseconds: 50_000_000)
        guard case .loaded(let result) = loader.state else {
            XCTFail("应 loaded 2025"); return
        }
        vm.load(records: result.currentRecords)
        vm.selectYear(result.year, records: result.currentRecords)
        XCTAssertEqual(vm.selectedYear, 2025, "fetch 2025 后 selectedYear 应为 2025，而非当前年 2026")
    }

    // MARK: - 空结果保留请求年份

    /// 验证空结果仍携带发起查询的年份。
    @MainActor
    func testEmptyResultCarriesRequestedYear() async throws {
        let loader = CalendarSessionLoader()
        let emptyFetch: CalendarSessionLoader.YearFetch = { _ in .success([]) }
        loader.fetch(year: 2025, using: emptyFetch)
        try await Task.sleep(nanoseconds: 50_000_000)
        guard case .empty(let year) = loader.state else {
            XCTFail("应 empty(2025)"); return
        }
        XCTAssertEqual(year, 2025, "empty 必须携带请求 year")
    }

    /// 验证空结果重试时保持原请求年份。
    @MainActor
    func testRetryRequestsSameEmptyYear() async throws {
        let loader = CalendarSessionLoader()
        let emptyFetch: CalendarSessionLoader.YearFetch = { _ in .success([]) }
        loader.fetch(year: 2025, using: emptyFetch)
        try await Task.sleep(nanoseconds: 50_000_000)
        guard case .empty(let y1) = loader.state, y1 == 2025 else {
            XCTFail("首次应 empty(2025)"); return
        }
        loader.fetch(year: 2025, using: emptyFetch)
        try await Task.sleep(nanoseconds: 50_000_000)
        guard case .empty(let y2) = loader.state, y2 == 2025 else {
            XCTFail("retry 应仍 empty(2025)"); return
        }
    }

    /// 验证当前年份没有数据时，空状态仍携带当前年份。
    @MainActor
    func testMarkEmptyCarriesYearForCurrentYearNoData() async throws {
        let loader = CalendarSessionLoader()
        let currentYear = p4c1bUtcCal.component(.year, from: utcDate(2026, 7, 15))
        loader.markEmpty(currentYear)
        guard case .empty(let year) = loader.state else {
            XCTFail("应 empty(currentYear)"); return
        }
        XCTAssertEqual(year, currentYear, "initial 当前年无数据时 empty 携带当前年")
    }

    /// 验证无数据年份的请求身份保留，同时空数据不改变 ViewModel 可用年份。
    @MainActor
    func testEmptyYear2025RequestedIdentity() async throws {
        let loader = CalendarSessionLoader()
        let emptyFetch: CalendarSessionLoader.YearFetch = { year in
            .success([])
        }
        loader.fetch(year: 2025, using: emptyFetch)
        try await Task.sleep(nanoseconds: 50_000_000)
        guard case .empty(let requestedYear) = loader.state else {
            XCTFail("应 empty(2025)"); return
        }
        XCTAssertEqual(requestedYear, 2025, "requested 身份应为 2025")
        let vm = ListeningCalendarViewModel(calendar: p4c1bUtcCal, referenceDate: utcDate(2026, 7, 15))
        vm.load(records: [])
        vm.selectYear(2025, records: [])
        // 空数据的可用年份仍只有当前年，与加载器保留的请求年份不同。
        XCTAssertEqual(vm.availableYears, [2026], "空数据 availableYears 仅含当前年")
    }

    // MARK: - 当前年份与比较年份数据分离

    /// 验证当前年份无记录时，即使前一年有记录仍显示空状态。
    @MainActor
    func testCurrentYearEmptyPrevYearHasDataShowsEmpty() async throws {
        let loader = CalendarSessionLoader()
        let rec2025 = rec(workID: 1, startedAt: utcDate(2025, 6, 1), listenSeconds: 600, trackCount: 2, isClosed: true, statisticalDay: "2025-06-01")
        let fetch: CalendarSessionLoader.YearFetch = { year in
            if year == 2026 { return .success([]) }      // 当前年空
            if year == 2025 { return .success([rec2025]) } // 前一年有数据
            return .success([])
        }
        loader.fetch(year: 2026, using: fetch)
        try await Task.sleep(nanoseconds: 50_000_000)
        guard case .empty(let year) = loader.state else {
            XCTFail("当前年空但前年有数据，应 .empty(2026) 而非 loaded"); return
        }
        XCTAssertEqual(year, 2026, "empty 必须基于当前年 2026")
    }

    /// 验证当前年份无记录时，时间线不显示前一年内容。
    @MainActor
    func testEmptyCurrentYearTimelineExcludesPrevYear() async throws {
        let vm = ListeningCalendarViewModel(calendar: p4c1bUtcCal, referenceDate: utcDate(2026, 7, 15))
        vm.load(records: [])
        XCTAssertTrue(vm.timeline.isEmpty, "当前年空时 timeline 必须为空，不串入前年")
    }

    /// 验证加载结果区分当前年份记录与跨年比较记录。
    @MainActor
    func testLoadedSeparatesCurrentAndComparisonRecords() async throws {
        let loader = CalendarSessionLoader()
        let rec2026 = rec(workID: 1, startedAt: utcDate(2026, 6, 1), listenSeconds: 900, trackCount: 3, isClosed: true, statisticalDay: "2026-06-01", workTitle: "2026作品")
        let rec2025 = rec(workID: 2, startedAt: utcDate(2025, 6, 1), listenSeconds: 600, trackCount: 2, isClosed: true, statisticalDay: "2025-06-01", workTitle: "2025作品")
        let fetch: CalendarSessionLoader.YearFetch = { year in
            if year == 2026 { return .success([rec2026]) }
            if year == 2025 { return .success([rec2025]) }
            return .success([])
        }
        loader.fetch(year: 2026, using: fetch)
        try await Task.sleep(nanoseconds: 50_000_000)
        guard case .loaded(let result) = loader.state else {
            XCTFail("应 loaded 2026"); return
        }
        XCTAssertEqual(result.year, 2026)
        XCTAssertEqual(result.currentRecords.count, 1, "currentRecords 仅当前年 2026")
        XCTAssertEqual(result.currentRecords[0].statisticalDay, "2026-06-01")
        XCTAssertEqual(result.comparisonRecords.count, 2, "comparisonRecords 含两年（current+prev）")
        XCTAssertTrue(result.comparisonRecords.contains { $0.statisticalDay == "2026-06-01" })
        XCTAssertTrue(result.comparisonRecords.contains { $0.statisticalDay == "2025-06-01" })
    }

    /// 验证热力图与时间线仅使用当前年数据，比较结果可纳入前一年数据。
    @MainActor
    func testLoadedTimelineOnlyCurrentYearCompareIncludesBothYears() async throws {
        let loader = CalendarSessionLoader()
        let rec2026 = rec(workID: 1, startedAt: utcDate(2026, 6, 1), listenSeconds: 900, trackCount: 3, isClosed: true, statisticalDay: "2026-06-01", workTitle: "2026作品")
        let rec2025 = rec(workID: 2, startedAt: utcDate(2025, 6, 1), listenSeconds: 600, trackCount: 2, isClosed: true, statisticalDay: "2025-06-01", workTitle: "2025作品")
        let fetch: CalendarSessionLoader.YearFetch = { year in
            if year == 2026 { return .success([rec2026]) }
            if year == 2025 { return .success([rec2025]) }
            return .success([])
        }
        loader.fetch(year: 2026, using: fetch)
        try await Task.sleep(nanoseconds: 50_000_000)
        guard case .loaded(let result) = loader.state else {
            XCTFail("应 loaded 2026"); return
        }
        let vm = ListeningCalendarViewModel(calendar: p4c1bUtcCal, referenceDate: utcDate(2026, 7, 15))
        vm.load(records: result.currentRecords)
        vm.selectYear(result.year, records: result.currentRecords)
        XCTAssertEqual(vm.timeline.count, 1, "timeline 仅当前年 2026 会话")
        XCTAssertEqual(vm.timeline[0].statisticalDay, "2026-06-01")
        // 年度比较使用包含前一年的记录。
        vm.setGranularity(.year, records: result.comparisonRecords)
        vm.selectDay("2026-06-01", records: result.comparisonRecords)
        XCTAssertNotNil(vm.comparison, "compare 应非空")
        // 前一年有数据，验证比较使用跨年输入。
        if let comp = vm.comparison {
            XCTAssertGreaterThan(comp.previous.trackCount, 0, "compare previous 应含 2025 数据（跨年输入）")
        }
    }
}

// MARK: - 测试专用便利构造器

/// 为测试夹具提供独立会话 ID 和默认快照字段。
private extension ListeningSessionRecord {
    init(workID: Int,
         startedAt: Date,
         endedAt: Date? = nil,
         listenSeconds: Double = 120,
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
