import Foundation

/// 按注入的时区和起始小时归一化统计日。
/// 使用 Calendar 计算日界，避免固定减秒在夏令时切换时产生偏差。
struct StatisticsDayPolicy: Sendable {
    let calendar: Calendar
    let dayBoundaryHour: Int

    init(calendar: Calendar = .current, dayBoundaryHour: Int = 0) {
        self.calendar = calendar
        self.dayBoundaryHour = (0...23).contains(dayBoundaryHour) ? dayBoundaryHour : 0
    }

    /// 返回所属统计日的起点；无法构造边界日期时返回自然日起点。
    func statisticsDay(for date: Date) -> Date {
        let comps = calendar.dateComponents([.year, .month, .day, .hour], from: date)
        let hour = comps.hour ?? 0
        var baseComps = DateComponents()
        baseComps.year = comps.year
        baseComps.month = comps.month
        if hour < dayBoundaryHour {
            guard let prevDay = calendar.date(byAdding: .day, value: -1, to: date) else {
                return calendar.startOfDay(for: date)
            }
            let prevComps = calendar.dateComponents([.year, .month, .day], from: prevDay)
            baseComps.year = prevComps.year
            baseComps.month = prevComps.month
            baseComps.day = prevComps.day
        } else {
            baseComps.day = comps.day
        }
        baseComps.hour = dayBoundaryHour
        baseComps.minute = 0
        baseComps.second = 0
        if let boundary = calendar.date(from: baseComps) {
            return boundary
        }
        return calendar.startOfDay(for: date)
    }

    /// 两个时刻是否属于同一统计日。
    func isSameStatisticsDay(_ a: Date, _ b: Date) -> Bool {
        statisticsDay(for: a) == statisticsDay(for: b)
    }

    /// 按日历将统计日起点偏移 `n` 天；负数表示过去。
    func statisticsDay(byAddingDays n: Int, to date: Date) -> Date? {
        let current = statisticsDay(for: date)
        guard let shifted = calendar.date(byAdding: .day, value: n, to: current) else {
            return nil
        }
        return shifted
    }
}
