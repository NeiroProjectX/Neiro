import SwiftUI
import Foundation

/// 管理收听日历的年份、选中日期与比较状态。
/// 统计日使用已持久化的 `statisticalDay`，避免按会话开始时间重新划分凌晨记录。
/// 聚合与会话合并复用 `ListeningStatistics`，数据加载由外部驱动。
@Observable
final class ListeningCalendarViewModel {

    // MARK: - 状态

    enum LoadStatus: Equatable {
        case idle
        case loading
        case content
        case empty
        case error(String)
    }

    private(set) var status: LoadStatus = .idle
    /// 可选年份（降序，含当前年）。
    private(set) var availableYears: [Int] = []
    private(set) var selectedYear: Int?
    /// 当前选中年份的日统计（key = statisticalDay）。
    private(set) var dayStats: [String: ListeningDayStat] = [:]
    private(set) var timeline: [MergedListeningSession] = []
    /// 当前选中统计日字符串（`yyyy-MM-dd`）。
    private(set) var selectedDay: String? = nil
    private(set) var granularity: StatisticsGranularity = .day
    private(set) var comparison: ListeningComparison? = nil
    private(set) var errorMessage: String? = nil

    private(set) var loadGeneration: Int = 0

    private let calendar: Calendar
    /// 注入的参考日期（不读 `Date`）。
    private let referenceDate: Date

    // MARK: - init

    init(calendar: Calendar, referenceDate: Date) {
        self.calendar = calendar
        self.referenceDate = referenceDate
    }

    // MARK: - 加载（纯计算驱动）

    /// 聚合会话并保留有效年份选择；每次更新递增加载代次，供调用方识别状态变更。
    func load(records: [ListeningSessionRecord]) {
        loadGeneration += 1
        let gen = loadGeneration
        status = .loading
        errorMessage = nil

        let years = ListeningStatistics.availableYears(records, calendar: calendar, referenceDate: referenceDate)
        guard gen == loadGeneration else { return }
        availableYears = years

        // 刷新时保留仍然有效的年份，避免无关更新打断用户浏览。
        if let current = selectedYear, years.contains(current) {
        } else {
            selectedYear = years.first
        }
        guard gen == loadGeneration else { return }
        applyYear(records: records, gen: gen)
    }

    /// 切换年份。
    func selectYear(_ year: Int, records: [ListeningSessionRecord]) {
        guard availableYears.contains(year) else { return }
        loadGeneration += 1
        let gen = loadGeneration
        selectedYear = year
        status = .loading
        applyYear(records: records, gen: gen)
    }

    /// 选中某统计日（驱动对比卡）。
    /// 仅接受当前年份合法集合内的日（`dayStats[day] != nil`），拒绝非法/滚动/跨年。
    func selectDay(_ day: String, records: [ListeningSessionRecord]) {
        guard dayStats[day] != nil else {
            selectedDay = nil
            comparison = nil
            return
        }
        selectedDay = day
        recomputeComparison(records: records)
    }

    func setGranularity(_ g: StatisticsGranularity, records: [ListeningSessionRecord]) {
        granularity = g
        recomputeComparison(records: records)
    }

    /// 重置（fixture/错误恢复用）。
    func reset() {
        loadGeneration += 1
        status = .idle
        availableYears = []
        selectedYear = nil
        dayStats = [:]
        timeline = []
        selectedDay = nil
        granularity = .day
        comparison = nil
        errorMessage = nil
    }

    /// 注入错误（外部数据适配）。
    func injectError(_ message: String) {
        loadGeneration += 1
        status = .error(message)
        errorMessage = message
    }

    // MARK: - 内部

    private func applyYear(records: [ListeningSessionRecord], gen: Int) {
        guard let year = selectedYear else {
            status = .empty
            dayStats = [:]
            timeline = []
            return
        }

        let prefix = "\(year)-"
        let yearRecords = records.filter { $0.statisticalDay.hasPrefix(prefix) }

        guard gen == loadGeneration else { return }

        let aggregated = ListeningStatistics.aggregate(yearRecords, calendar: calendar)
        guard gen == loadGeneration else { return }
        var statsMap: [String: ListeningDayStat] = [:]
        for s in aggregated { statsMap[s.statisticalDay] = s }
        dayStats = statsMap

        // 时间线只接收 statisticalDay 属于合法集合的 records，
        // 不让 "2026-bad"/"2026-02-30" 等前缀匹配后进入时间线。
        let validDays = Set(statsMap.keys)
        let validRecords = yearRecords.filter { validDays.contains($0.statisticalDay) }
        let merged = ListeningStatistics.mergeAdjacentSessions(validRecords, maxGap: 300)
        guard gen == loadGeneration else { return }
        timeline = merged.sorted { $0.startedAt > $1.startedAt }

        if statsMap.isEmpty && merged.isEmpty {
            status = .empty
        } else {
            status = .content
        }

        if let day = selectedDay, !validDays.contains(day) {
            selectedDay = nil
            comparison = nil
        } else {
            recomputeComparison(records: records)
        }
    }

    private func recomputeComparison(records: [ListeningSessionRecord]) {
        guard let day = selectedDay,
              dayStats[day] != nil,
              let dayStart = uiReferenceDate(fromStatisticalDay: day) else {
            comparison = nil
            return
        }
        comparison = ListeningStatistics.compare(
            records,
            granularity: granularity,
            calendar: calendar,
            referenceDate: dayStart
        )
    }

    /// 将选中统计日转换为比较窗口的参考日期，严格解析以避免非法日期滚动到其他月份。
    private func uiReferenceDate(fromStatisticalDay day: String) -> Date? {
        let parts = day.split(separator: "-")
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) else {
            return nil
        }
        var c = DateComponents()
        c.year = y
        c.month = m
        c.day = d
        c.hour = 0
        c.minute = 0
        c.second = 0
        guard let date = calendar.date(from: c) else { return nil }
        let verify = calendar.dateComponents([.year, .month, .day], from: date)
        return (verify.year == y && verify.month == m && verify.day == d) ? date : nil
    }
}

// MARK: - View 便利（声明在本文件内以访问 private calendar）

extension ListeningCalendarViewModel {
    /// 向热力图提供同一日历，避免布局与统计使用不同周起始日或时区。
    var calendarForView: Calendar {
        calendar
    }
}
