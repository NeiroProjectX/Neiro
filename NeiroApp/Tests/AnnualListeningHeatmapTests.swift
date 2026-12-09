import XCTest
@testable import Neiro

/// 年度热力图纯函数测试。
/// 覆盖：色阶边界、年首偏移、动态列数（53/54）、闰年、月标签结构、自动定位、firstWeekday 组合、invalid year。
final class AnnualListeningHeatmapTests: XCTestCase {

    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        c.firstWeekday = 1 // 周日
        return c
    }()

    private func day(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = DateComponents()
        c.year = y; c.month = m; c.day = d
        return cal.date(from: c)!
    }

    private func calWith(_ firstWeekday: Int) -> Calendar {
        var c = cal
        c.firstWeekday = firstWeekday
        return c
    }

    // MARK: - 色阶边界

    func testHeatLevel0ForZero() {
        XCTAssertEqual(AnnualHeatPalette.heatLevel(seconds: 0), 0)
    }

    func testHeatLevel0ForNegative() {
        XCTAssertEqual(AnnualHeatPalette.heatLevel(seconds: -100), 0)
    }

    func testHeatLevel0ForNaN() {
        XCTAssertEqual(AnnualHeatPalette.heatLevel(seconds: .nan), 0)
    }

    func testHeatLevel1ForSmallPositive() {
        XCTAssertEqual(AnnualHeatPalette.heatLevel(seconds: 1), 1)
        XCTAssertEqual(AnnualHeatPalette.heatLevel(seconds: 299), 1)
    }

    func testHeatLevel2ForFiveMin() {
        XCTAssertEqual(AnnualHeatPalette.heatLevel(seconds: 300), 2)
        XCTAssertEqual(AnnualHeatPalette.heatLevel(seconds: 899), 2)
    }

    func testHeatLevel3ForFifteenMin() {
        XCTAssertEqual(AnnualHeatPalette.heatLevel(seconds: 900), 3)
        XCTAssertEqual(AnnualHeatPalette.heatLevel(seconds: 1799), 3)
    }

    func testHeatLevel4ForThirtyMin() {
        XCTAssertEqual(AnnualHeatPalette.heatLevel(seconds: 1800), 4)
        XCTAssertEqual(AnnualHeatPalette.heatLevel(seconds: 3599), 4)
    }

    func testHeatLevel5ForSixtyMin() {
        XCTAssertEqual(AnnualHeatPalette.heatLevel(seconds: 3600), 5)
        XCTAssertEqual(AnnualHeatPalette.heatLevel(seconds: 7199), 5)
    }

    func testHeatLevel6ForTwoHours() {
        XCTAssertEqual(AnnualHeatPalette.heatLevel(seconds: 7200), 6)
        XCTAssertEqual(AnnualHeatPalette.heatLevel(seconds: 14400), 6)
    }

    func testColorDoesNotCrash() {
        for level in 0...6 {
            _ = AnnualHeatPalette.color(level: level, isDark: true)
            _ = AnnualHeatPalette.color(level: level, isDark: false)
        }
    }

    // MARK: - 动态列数

    func testWeekCount53Or54() {
        // 2026 周日起始：offset=4，365+4=369，ceil(369/7)=53
        XCTAssertEqual(AnnualHeatGrid.weekCount(year: 2026, calendar: cal), 53)
    }

    /// 遍历周起始日与闰年，验证 offset=6 时有 54 列、366 天且包含 12/31。
    /// 不硬编码某个 firstWeekday 猜测。
    func testWeekCount54FoundByIteration() {
        let leapYears = [2020, 2024, 2028, 2032, 2036, 2040]
        var found54Case = false
        for firstWeekday in 1...7 {
            let c = calWith(firstWeekday)
            for y in leapYears {
                var comp = DateComponents()
                comp.year = y; comp.month = 1; comp.day = 1
                guard let jan1 = c.date(from: comp) else { continue }
                let jan1Weekday = c.component(.weekday, from: jan1)
                let offset = (jan1Weekday - firstWeekday + 7) % 7
                if offset == 6 {
                    let wc = AnnualHeatGrid.weekCount(year: y, calendar: c)
                    XCTAssertEqual(wc, 54, "闰年\(y) firstWeekday=\(firstWeekday) offset=6 必须54列")
                    let grid = AnnualHeatGrid.buildGrid(year: y, secondsByDay: [:], calendar: c)
                    XCTAssertEqual(grid.count, 54)
                    let nonNil = grid.flatMap { $0 }.compactMap { $0 }
                    XCTAssertEqual(nonNil.count, 366, "闰年366天")
                    var dec31Found = false
                    for w in grid.indices {
                        for r in 0..<7 {
                            if let cell = grid[w][r] {
                                var dec31Comp = DateComponents()
                                dec31Comp.year = y; dec31Comp.month = 12; dec31Comp.day = 31
                                if let dec31 = c.date(from: dec31Comp),
                                   c.isDate(cell.date, inSameDayAs: dec31) {
                                    dec31Found = true
                                }
                            }
                        }
                    }
                    XCTAssertTrue(dec31Found, "12月31日必须存在")
                    found54Case = true
                }
            }
        }
        XCTAssertTrue(found54Case, "应至少找到一个 offset=6 的闰年组合")
    }

    func testGridNonNilCountMatchesYearDays() {
        // 所有 firstWeekday 组合每年 nonNil==365/366
        for firstWeekday in 1...7 {
            let c = calWith(firstWeekday)
            let grid2026 = AnnualHeatGrid.buildGrid(year: 2026, secondsByDay: [:], calendar: c)
            let nonNil2026 = grid2026.flatMap { $0 }.compactMap { $0 }
            XCTAssertEqual(nonNil2026.count, 365, "2026平年 firstWeekday=\(firstWeekday) 应365")

            let grid2024 = AnnualHeatGrid.buildGrid(year: 2024, secondsByDay: [:], calendar: c)
            let nonNil2024 = grid2024.flatMap { $0 }.compactMap { $0 }
            XCTAssertEqual(nonNil2024.count, 366, "2024闰年 firstWeekday=\(firstWeekday) 应366")
        }
    }

    func testGridIndicesUsedNotHardcoded53() {
        // 网格列数应等于 weekCount，不写死 53
        let c = calWith(3)
        let grid = AnnualHeatGrid.buildGrid(year: 2024, secondsByDay: [:], calendar: c)
        XCTAssertEqual(grid.count, AnnualHeatGrid.weekCount(year: 2024, calendar: c))
    }

    // MARK: - invalid year

    /// 用 Int.min 构造无效年份，验证网格与月标签为空。
    func testInvalidYearReturnsEmpty() {
        let grid = AnnualHeatGrid.buildGrid(year: Int.min, secondsByDay: [:], calendar: cal)
        XCTAssertTrue(grid.isEmpty, "无效年份应返回空网格")
        let labels = AnnualHeatGrid.monthLabels(year: Int.min, calendar: cal)
        XCTAssertTrue(labels.isEmpty, "无效年份应返回空标签")
        // weekCount 对 invalid year 返回默认 53（fallback，不崩溃）
        XCTAssertEqual(AnnualHeatGrid.weekCount(year: Int.min, calendar: cal), 53, "无效年份 weekCount fallback 53")
    }

    // MARK: - 年首偏移

    func testYearStartOffsetPlacesJan1AtCorrectRow() {
        // 2026-01-01 周四，firstWeekday=1（周日），offset=4
        let grid = AnnualHeatGrid.buildGrid(year: 2026, secondsByDay: [:], calendar: cal)
        let jan1 = day(2026, 1, 1)
        var foundWeek = -1, foundRow = -1
        for w in grid.indices {
            for r in 0..<7 {
                if let cell = grid[w][r], cal.isDate(cell.date, inSameDayAs: jan1) {
                    foundWeek = w; foundRow = r
                }
            }
        }
        XCTAssertEqual(foundWeek, 0)
        XCTAssertEqual(foundRow, 4, "2026周四 → 第4行（周日=0）")
    }

    func testYearStartOffsetFillsLeadingNils() {
        let grid = AnnualHeatGrid.buildGrid(year: 2026, secondsByDay: [:], calendar: cal)
        for r in 0..<4 {
            XCTAssertNil(grid[0][r], "第0列前\(r)行应为nil")
        }
        XCTAssertNotNil(grid[0][4])
    }

    // MARK: - 秒数与分级

    func testSecondsAppliedToCell() {
        var secondsByDay: [Date: Double] = [:]
        secondsByDay[cal.startOfDay(for: day(2026, 6, 15))] = 7200
        let grid = AnnualHeatGrid.buildGrid(year: 2026, secondsByDay: secondsByDay, calendar: cal)
        var target: HeatCell?
        for w in grid.indices {
            for r in 0..<7 {
                if let cell = grid[w][r], cal.isDate(cell.date, inSameDayAs: day(2026, 6, 15)) {
                    target = cell
                }
            }
        }
        XCTAssertEqual(target?.seconds, 7200)
        XCTAssertEqual(target?.level, 6)
    }

    // MARK: - 月标签结构（week==真实列，不篡改 rawWeek）

    func testMonthLabelsCountIs12() {
        for firstWeekday in 1...7 {
            let c = calWith(firstWeekday)
            let labels = AnnualHeatGrid.monthLabels(year: 2026, calendar: c)
            XCTAssertEqual(labels.count, 12, "12个月都应标记 firstWeekday=\(firstWeekday)")
        }
    }

    func testMonthLabelsStartAtJanuaryWeek0() {
        let labels = AnnualHeatGrid.monthLabels(year: 2026, calendar: cal)
        let expectedJan = String(format: NeiroLocalization.string("%lld月"), 1)
        let jan = labels.first { $0.text == expectedJan }
        XCTAssertEqual(jan?.week, 0, "1月在第0列")
    }

    /// 每个 label.week 必须等于该月 1 日的真实网格列（rawWeek），不为避免冲突而移动。
    func testMonthLabelsWeekEqualsMonth1RealColumn() {
        for firstWeekday in 1...7 {
            let c = calWith(firstWeekday)
            for y in [2026, 2024] { // 平年 + 闰年
                let labels = AnnualHeatGrid.monthLabels(year: y, calendar: c)
                XCTAssertEqual(labels.count, 12)
                for (idx, label) in labels.enumerated() {
                    let raw = AnnualHeatGrid.rawWeekOfMonth1(year: y, month: idx + 1, calendar: c)
                    XCTAssertEqual(label.week, raw, "\(y) month \(idx+1) label.week == rawWeek firstWeekday=\(firstWeekday)")
                }
            }
        }
    }

    /// 标签不越总宽（week+span ≤ totalCols），不要求覆盖区间无重叠
    func testMonthLabelsNoExceedTotalWidth() {
        for firstWeekday in 1...7 {
            let c = calWith(firstWeekday)
            for y in [2026, 2024] {
                let labels = AnnualHeatGrid.monthLabels(year: y, calendar: c)
                let totalCols = AnnualHeatGrid.weekCount(year: y, calendar: c)
                for label in labels {
                    XCTAssertLessThanOrEqual(label.week + label.span, totalCols,
                        "\(y) label 不应越总宽 \(totalCols)")
                }
            }
        }
    }

    // MARK: - shouldDisplayLabel（同 week 冲突，后月优先）

    func testShouldDisplayLabelHidesEarlierSameWeekLabel() {
        // 同 week 两个 struct 标签：前隐藏、后显示
        let labels = [
            HeatmapMonthLabel(week: 5, span: 4, text: "Jan"),
            HeatmapMonthLabel(week: 5, span: 3, text: "Feb"),
        ]
        XCTAssertFalse(AnnualHeatGrid.shouldDisplayLabel(labels, at: 0), "同 week 前月隐藏")
        XCTAssertTrue(AnnualHeatGrid.shouldDisplayLabel(labels, at: 1), "同 week 后月显示")
    }

    func testShouldDisplayLabelAllDistinctWeeksAllVisible() {
        let labels = [
            HeatmapMonthLabel(week: 0, span: 4, text: "Jan"),
            HeatmapMonthLabel(week: 5, span: 4, text: "Feb"),
            HeatmapMonthLabel(week: 9, span: 4, text: "Mar"),
        ]
        for i in labels.indices {
            XCTAssertTrue(AnnualHeatGrid.shouldDisplayLabel(labels, at: i), "不同 week 都显示 idx=\(i)")
        }
    }

    func testShouldDisplayLabelThreeSameWeekLastVisible() {
        // 三个同 week：仅最后一个显示
        let labels = [
            HeatmapMonthLabel(week: 7, span: 2, text: "A"),
            HeatmapMonthLabel(week: 7, span: 2, text: "B"),
            HeatmapMonthLabel(week: 7, span: 2, text: "C"),
        ]
        XCTAssertFalse(AnnualHeatGrid.shouldDisplayLabel(labels, at: 0))
        XCTAssertFalse(AnnualHeatGrid.shouldDisplayLabel(labels, at: 1))
        XCTAssertTrue(AnnualHeatGrid.shouldDisplayLabel(labels, at: 2))
    }

    func testShouldDisplayLabelIndexOutOfRangeReturnsTrue() {
        let labels = [HeatmapMonthLabel(week: 0, span: 4, text: "Jan")]
        XCTAssertTrue(AnnualHeatGrid.shouldDisplayLabel(labels, at: -1), "越界返回 true（安全默认）")
        XCTAssertTrue(AnnualHeatGrid.shouldDisplayLabel(labels, at: 5), "越界返回 true（安全默认）")
    }

    // MARK: - latestNonEmptyWeek（自动定位）

    func testLatestNonEmptyWeekFindsRecent() {
        var secondsByDay: [Date: Double] = [:]
        secondsByDay[cal.startOfDay(for: day(2026, 12, 31))] = 3600
        let grid = AnnualHeatGrid.buildGrid(year: 2026, secondsByDay: secondsByDay, calendar: cal)
        let week = AnnualHeatGrid.latestNonEmptyWeek(grid, referenceDate: day(2026, 12, 31), calendar: cal)
        XCTAssertGreaterThan(week, 0, "有活动应返回最近活动列")
    }

    func testLatestNonEmptyWeekFallsBackToReferenceDateWhenNoActivity() {
        let grid = AnnualHeatGrid.buildGrid(year: 2026, secondsByDay: [:], calendar: cal)
        let ref = day(2026, 6, 15)
        let week = AnnualHeatGrid.latestNonEmptyWeek(grid, referenceDate: ref, calendar: cal)
        var expectedWeek = 0
        for w in grid.indices {
            for r in 0..<7 {
                if let cell = grid[w][r], cal.isDate(cell.date, inSameDayAs: ref) {
                    expectedWeek = w
                }
            }
        }
        XCTAssertEqual(week, expectedWeek, "无活动应返回 referenceDate 所在列")
        XCTAssertGreaterThan(week, 0)
    }

    func testLatestNonEmptyWeekReturnsLastDatedColumnWhenReferenceOutOfRange() {
        // referenceDate 不在年内且无活动 → 返回最后含日期的列
        let grid = AnnualHeatGrid.buildGrid(year: 2026, secondsByDay: [:], calendar: cal)
        let week = AnnualHeatGrid.latestNonEmptyWeek(grid, referenceDate: day(2030, 1, 1), calendar: cal)
        XCTAssertGreaterThan(week, 0, "referenceDate 超出范围应返回最后含日期列")
    }

    // MARK: - 周起始日尊重注入

    func testFirstWeekdayMondayShiftsOffset() {
        let mondayCal = calWith(2)
        // 2026-01-01 周四，firstWeekday=2（周一），offset=(5-2+7)%7=3
        let grid = AnnualHeatGrid.buildGrid(year: 2026, secondsByDay: [:], calendar: mondayCal)
        XCTAssertNil(grid[0][0], "周一起始：第0列第0行nil")
        XCTAssertNotNil(grid[0][3], "1月1日在第3行")
    }

    // MARK: - 当前年裁切与周一起始日历

    /// 当前年仅生成到 referenceDate 当天，未来格为 nil。
    func testCurrentYearGridCutOffToReferenceDate() {
        let mondayCal = calWith(2)
        let ref = day(2026, 6, 15)
        let grid = AnnualHeatGrid.buildGrid(year: 2026, secondsByDay: [:],
                                            calendar: mondayCal, referenceDate: ref)
        // 最后一个非 nil cell 应 == referenceDate 当天（2026-06-15）
        let nonNil = grid.flatMap { $0 }.compactMap { $0 }
        let lastCell = nonNil.last!
        XCTAssertTrue(mondayCal.isDate(lastCell.date, inSameDayAs: ref),
                      "当前年最后非 nil cell 应为 referenceDate 当天")
        // 不应含未来日（2026-06-16 及以后）
        let future = day(2026, 6, 16)
        XCTAssertFalse(nonNil.contains { mondayCal.isDate($0.date, inSameDayAs: future) },
                       "当前年不应生成未来日 cell")
    }

    /// 历史年完整自然年（不裁切）。
    func testHistoricalYearGridCompleteFullYear() {
        let mondayCal = calWith(2)
        let ref = day(2026, 6, 15)  // 当前年 2026
        // 2025 是历史年，应完整 365 天
        let grid = AnnualHeatGrid.buildGrid(year: 2025, secondsByDay: [:],
                                            calendar: mondayCal, referenceDate: ref)
        let nonNil = grid.flatMap { $0 }.compactMap { $0 }
        XCTAssertEqual(nonNil.count, 365, "历史年 2025 应完整 365 天")
        // 最后一天应为 2025-12-31
        let lastCell = nonNil.last!
        let dec31 = day(2025, 12, 31)
        XCTAssertTrue(mondayCal.isDate(lastCell.date, inSameDayAs: dec31),
                      "历史年最后 cell 应为 12/31")
    }

    /// 2026/2027 Jan1 落位真实且不同（周一真实 Gregorian calendar）。
    func testJan1PlacementRealGregorianMondayStart() {
        let mondayCal = calWith(2)
        // 2026-01-01 周四，firstWeekday=2（周一），offset=3
        let grid2026 = AnnualHeatGrid.buildGrid(year: 2026, secondsByDay: [:],
                                                calendar: mondayCal, referenceDate: day(2026, 6, 15))
        // 2027-01-01 周五，firstWeekday=2（周一），offset=4
        let grid2027 = AnnualHeatGrid.buildGrid(year: 2027, secondsByDay: [:],
                                                calendar: mondayCal, referenceDate: day(2027, 6, 15))
        var row2026 = -1
        for r in 0..<7 {
            if let cell = grid2026[0][r], mondayCal.isDate(cell.date, inSameDayAs: day(2026, 1, 1)) {
                row2026 = r
            }
        }
        var row2027 = -1
        for r in 0..<7 {
            if let cell = grid2027[0][r], mondayCal.isDate(cell.date, inSameDayAs: day(2027, 1, 1)) {
                row2027 = r
            }
        }
        XCTAssertEqual(row2026, 3, "2026 Jan1 周四应在 row 3（周一起始）")
        XCTAssertEqual(row2027, 4, "2027 Jan1 周五应在 row 4（周一起始）")
        XCTAssertNotEqual(row2026, row2027, "两年 Jan1 落位应不同")
    }

    // MARK: - 未来日期隐藏与动态列数

    /// 未来年（year > referenceYear）grid 真正空。
    func testFutureYearGridIsEmpty() {
        let mondayCal = calWith(2)
        let ref = day(2026, 6, 15)
        // 2027 > 2026 → 未来年
        let grid = AnnualHeatGrid.buildGrid(year: 2027, secondsByDay: [:],
                                            calendar: mondayCal, referenceDate: ref)
        XCTAssertTrue(grid.isEmpty, "未来年 grid 应为空数组")
        XCTAssertEqual(AnnualHeatGrid.effectiveWeekCount(year: 2027, calendar: mondayCal, referenceDate: ref),
                       0, "未来年 effectiveWeekCount 应为 0")
    }

    /// 当前年 grid.count 等于裁到今天所在周的动态列数（非全年 53/54）。
    func testCurrentYearGridCountCutToTodayWeek() {
        let mondayCal = calWith(2)
        let ref = day(2026, 6, 15)  // 当前年 2026，裁到 6/15
        let grid = AnnualHeatGrid.buildGrid(year: 2026, secondsByDay: [:],
                                            calendar: mondayCal, referenceDate: ref)
        let expected = AnnualHeatGrid.effectiveWeekCount(year: 2026, calendar: mondayCal, referenceDate: ref)
        XCTAssertEqual(grid.count, expected, "当前年 grid.count 应等于 effectiveWeekCount")
        XCTAssertLessThan(expected, AnnualHeatGrid.weekCount(year: 2026, calendar: mondayCal),
                          "当前年有效列数应小于全年 weekCount")
    }

    /// 当前年所有非 nil cell 日期 <= referenceDate 当天（无未来日）。
    func testCurrentYearAllNonNilCellsNotAfterToday() {
        let mondayCal = calWith(2)
        let ref = day(2026, 6, 15)
        let grid = AnnualHeatGrid.buildGrid(year: 2026, secondsByDay: [:],
                                            calendar: mondayCal, referenceDate: ref)
        let today = mondayCal.startOfDay(for: ref)
        let nonNil = grid.flatMap { $0 }.compactMap { $0 }
        for cell in nonNil {
            XCTAssertLessThanOrEqual(cell.date, today, "当前年非 nil cell 不应晚于今天")
        }
    }

    /// nil cell isVisible=false；非 nil cell isVisible=true。
    func testIsVisiblePureFunction() {
        let cell = HeatCell(date: day(2026, 1, 1), seconds: 60, level: 1)
        XCTAssertTrue(AnnualHeatGrid.isVisible(cell))
        XCTAssertFalse(AnnualHeatGrid.isVisible(nil))
    }

    /// 当前年未来月份标签不渲染（week >= grid.count 的 label 被过滤）。
    func testCurrentYearFutureMonthsFiltered() {
        let mondayCal = calWith(2)
        let ref = day(2026, 2, 10)  // 当前年 2026，裁到 2/10（第 6 周左右）
        let grid = AnnualHeatGrid.buildGrid(year: 2026, secondsByDay: [:],
                                            calendar: mondayCal, referenceDate: ref)
        let labels = AnnualHeatGrid.monthLabels(year: 2026, calendar: mondayCal)
        let cols = grid.count
        // 月份 label.week >= cols 的应被 View 过滤；这里断言至少有一个月份被过滤（未来月）
        let filtered = labels.filter { $0.week < cols }
        XCTAssertLessThan(filtered.count, 12, "当前年裁切后至少有一个未来月份被过滤")
        // 所有保留的 label.week < cols
        for label in filtered {
            XCTAssertLessThan(label.week, cols, "保留的 label.week 应 < grid.count")
        }
    }
}
