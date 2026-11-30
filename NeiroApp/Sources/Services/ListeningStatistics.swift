import Foundation

// MARK: - 统计粒度

/// 收听统计聚合粒度。
/// 各粒度边界由注入的 `Calendar` 决定：周窗口尊重 `calendar.firstWeekday`，不写死。
enum StatisticsGranularity: Sendable, Equatable {
    case day
    case week
    case month
    case year
}

// MARK: - 日统计

/// 单个统计日的收听聚合结果（不可变快照）。
/// statisticalDay 沿用会话记录的归属，按 yyyy-MM-dd 解析，不从开始时间重算。
struct ListeningDayStat: Sendable, Equatable {
    let statisticalDay: String
    let durationSeconds: Double
    let trackCount: Int
    let sessionCount: Int
}

// MARK: - 摘要

/// 某时间窗口内的收听摘要。
struct ListeningSummary: Sendable, Equatable {
    let durationSeconds: Double
    let trackCount: Int
    /// 至少包含一条达到投影门槛会话的不同统计日数量。
    let activeDayCount: Int
}

// MARK: - 趋势

/// 根据窗口收听时长变化确定的趋势。
enum ListeningTrend: Sendable, Equatable {
    case up
    case down
    case flat
}

// MARK: - 比较

/// 当前窗口与上一窗口的比较；差值统一为当前减上一窗口。
struct ListeningComparison: Sendable, Equatable {
    let granularity: StatisticsGranularity
    let current: ListeningSummary
    let previous: ListeningSummary
    let durationDelta: Double
    let trackCountDelta: Int
    let activeDayCountDelta: Int
    /// 趋势方向（基于 durationSeconds）。
    let trend: ListeningTrend
}

// MARK: - 合并后会话

/// 相邻会话合并后的纯计算投影，不修改原始记录。
/// 展示字段取较新会话；只有 isClosed 为真且结束时间存在时才视为已结束。
struct MergedListeningSession: Sendable, Equatable {
    let workID: Int
    let startedAt: Date
    let endedAt: Date?
    let listenSeconds: Double
    let trackCount: Int
    let sessionCount: Int
    let isClosed: Bool
    let workTitle: String
    let circleName: String
    let sourceID: String
    let lastTrackTitle: String
    let completed: Bool
    let statisticalDay: String
}

// MARK: - 纯函数命名空间

/// 基于已固化统计日生成收听统计投影，不访问存储、播放器或网络。
/// 窗口归属依据 session 的 `statisticalDay`（`yyyy-MM-dd`），以保留凌晨跨越 5:00 统计日边界时的正确归属。
enum ListeningStatistics {

    /// 判断统计日是否位于左闭右开的日期区间内。
    static func containsStatisticalDay(_ day: Date, in interval: DateInterval) -> Bool {
        interval.start <= day && day < interval.end
    }

    // MARK: - 统一投影门槛

    /// 纳入统计投影所需的最短收听时长（秒）。
    static let minimumProjectionSeconds: Double = 120

    /// 判断单次会话是否纳入统计投影。
    /// active 与 closed 均须达到最短有效时长；门槛只影响统计展示，不删除记录。
    static func includeInProjection(_ s: ListeningSessionRecord) -> Bool {
        s.listenSeconds.isFinite && s.listenSeconds >= minimumProjectionSeconds
    }

    /// 对所有统计入口应用相同的会话时长门槛。
    static func projected(_ sessions: [ListeningSessionRecord]) -> [ListeningSessionRecord] {
        sessions.filter(includeInProjection)
    }

    // MARK: - 按日聚合

    /// 聚合达到时长门槛且统计日合法的会话，按日期升序返回。
    /// 日期严格按注入的 `Calendar` 解析；空、非法或发生日期滚动的值会被忽略。
    /// 计数采用非负饱和累加，时长溢出时保留此前累计值。结果按日期升序返回。
    static func aggregate(
        _ sessions: [ListeningSessionRecord],
        calendar: Calendar = .current
    ) -> [ListeningDayStat] {
        var durationByDay: [String: Double] = [:]
        var trackByDay: [String: Int] = [:]
        var sessionByDay: [String: Int] = [:]
        for s in projected(sessions) {
            guard dayStartDate(from: s.statisticalDay, calendar: calendar) != nil else { continue }
            let day = s.statisticalDay
            let dur = s.listenSeconds
            if dur.isFinite, dur >= 0 {
                durationByDay[day] = safeAdd(durationByDay[day] ?? 0, dur)
            }
            trackByDay[day] = safeAddInt(trackByDay[day] ?? 0, s.trackCount)
            sessionByDay[day] = safeAddInt(sessionByDay[day] ?? 0, 1)
        }
        return sessionByDay.keys.sorted().map { day in
            ListeningDayStat(
                statisticalDay: day,
                durationSeconds: durationByDay[day] ?? 0,
                trackCount: trackByDay[day] ?? 0,
                sessionCount: sessionByDay[day] ?? 0
            )
        }
    }

    // MARK: - 强度等级

    /// 按累计收听时长返回强度等级（0...4）。
    static func levelFor(durationSeconds: Double) -> Int {
        guard durationSeconds.isFinite, durationSeconds > 0 else { return 0 }
        let minutes = durationSeconds / 60
        if minutes < 10 { return 1 }
        if minutes < 60 { return 2 }
        if minutes <= 120 { return 3 }
        return 4
    }

    // MARK: - 合并相邻同作品会话

    /// 将相邻的同作品、同统计日 closed 会话合并为一条投影。
    /// 仅合并同作品、同非空统计日且间隔为 0...maxGap 的已结束会话；展示字段取较新记录。
    /// active 会话不合并，非法 maxGap 保留各条投影，输入记录不变。
    static func mergeAdjacentSessions(
        _ sessions: [ListeningSessionRecord],
        maxGap seconds: TimeInterval
    ) -> [MergedListeningSession] {
        let sorted = projected(sessions).sorted { $0.startedAt < $1.startedAt }
        if !seconds.isFinite || seconds < 0 {
            return sorted.map { merged(from: $0) }
        }
        var result: [MergedListeningSession] = []
        for s in sorted {
            if let mergeIndex = result.indices.last,
               result[mergeIndex].isClosed,              // 前一条已归一化为 closed。
               isClosedSession(s),                        // 当前会话必须有结束时间。
               result[mergeIndex].workID == s.workID,
               !result[mergeIndex].statisticalDay.isEmpty,
               result[mergeIndex].statisticalDay == s.statisticalDay {
                let gap = gap(prev: result[mergeIndex], nextStartedAt: s.startedAt)
                if 0 <= gap, gap <= seconds {
                    let prev = result[mergeIndex]
                    result[mergeIndex] = MergedListeningSession(
                        workID: prev.workID,
                        startedAt: prev.startedAt,
                        endedAt: mergeEnd(prevEnd: prev.endedAt, nextEnd: s.endedAt),
                        listenSeconds: safeAdd(prev.listenSeconds, s.listenSeconds),
                        trackCount: safeAddInt(prev.trackCount, s.trackCount),
                        sessionCount: safeAddInt(prev.sessionCount, 1),
                        isClosed: prev.isClosed && isClosedSession(s),
                        workTitle: s.workTitle,
                        circleName: s.circleName,
                        sourceID: s.sourceID,
                        lastTrackTitle: s.trackTitle,
                        completed: s.completed,
                        statisticalDay: prev.statisticalDay
                    )
                    continue
                }
            }
            result.append(merged(from: s))
        }
        return result
    }

    // MARK: - 窗口摘要

    /// 返回 `referenceDate` 所在粒度窗口的收听摘要。
    /// 窗口边界由注入的 `Calendar` 决定，周窗口遵从 `calendar.firstWeekday`。
    static func summary(
        _ sessions: [ListeningSessionRecord],
        granularity: StatisticsGranularity,
        calendar: Calendar,
        referenceDate: Date
    ) -> ListeningSummary {
        guard let interval = windowInterval(for: granularity, containing: referenceDate, calendar: calendar) else {
            return ListeningSummary(durationSeconds: 0, trackCount: 0, activeDayCount: 0)
        }
        return summarize(sessions, in: interval, calendar: calendar)
    }

    // MARK: - 窗口比较

    /// 比较当前窗口与紧邻上一窗口的收听摘要。
    /// 依据固化统计日归属窗口，趋势取决于收听时长变化。
    static func compare(
        _ sessions: [ListeningSessionRecord],
        granularity: StatisticsGranularity,
        calendar: Calendar,
        referenceDate: Date
    ) -> ListeningComparison {
        let currentInterval = windowInterval(for: granularity, containing: referenceDate, calendar: calendar)
        let previousInterval: DateInterval?
        if let ci = currentInterval {
            let prevAnchor = ci.start.addingTimeInterval(-1)
            previousInterval = windowInterval(for: granularity, containing: prevAnchor, calendar: calendar)
        } else {
            previousInterval = nil
        }
        let current = summarize(sessions, in: currentInterval, calendar: calendar)
        let previous = summarize(sessions, in: previousInterval, calendar: calendar)
        return ListeningComparison(
            granularity: granularity,
            current: current,
            previous: previous,
            durationDelta: current.durationSeconds - previous.durationSeconds,
            trackCountDelta: current.trackCount - previous.trackCount,
            activeDayCountDelta: current.activeDayCount - previous.activeDayCount,
            trend: trend(current: current.durationSeconds, previous: previous.durationSeconds)
        )
    }

    // MARK: - 年份范围

    /// 返回当前年与有效投影统计日的年份，降序去重；跨年凌晨仍保留原统计日归属。
    static func availableYears(
        _ sessions: [ListeningSessionRecord],
        calendar: Calendar,
        referenceDate: Date
    ) -> [Int] {
        var years = Set<Int>()
        years.insert(calendar.component(.year, from: referenceDate))
        for s in projected(sessions) {
            guard let dayStart = dayStartDate(from: s.statisticalDay, calendar: calendar) else { continue }
            years.insert(calendar.component(.year, from: dayStart))
        }
        return years.sorted(by: >)
    }

    /// 返回日历中的全年半开区间；日期构造失败时返回空范围。
    static func dateRangeForYear(_ year: Int, calendar: Calendar) -> Range<Date> {
        var startComps = DateComponents()
        startComps.year = year
        startComps.month = 1
        startComps.day = 1
        var endComps = DateComponents()
        endComps.year = year + 1
        endComps.month = 1
        endComps.day = 1
        guard let start = calendar.date(from: startComps),
              let end = calendar.date(from: endComps) else {
            return Date(timeIntervalSince1970: 0)..<Date(timeIntervalSince1970: 0)
        }
        return start..<end
    }

    // MARK: - 内部辅助

    private static func merged(from s: ListeningSessionRecord) -> MergedListeningSession {
        MergedListeningSession(
            workID: s.workID,
            startedAt: s.startedAt,
            endedAt: s.endedAt,
            listenSeconds: safeDuration(s.listenSeconds),
            trackCount: max(0, s.trackCount),
            sessionCount: 1,
            isClosed: isClosedSession(s),
            workTitle: s.workTitle,
            circleName: s.circleName,
            sourceID: s.sourceID,
            lastTrackTitle: s.trackTitle,
            completed: s.completed,
            statisticalDay: s.statisticalDay
        )
    }

    /// 严格解析 `yyyy-MM-dd` 为注入的 `Calendar` 时区中的当日零点。
    /// 空值、非法日期及会滚动到其他日期的输入均返回 nil。
    private static func dayStartDate(from statisticalDay: String, calendar: Calendar) -> Date? {
        let parts = statisticalDay.split(separator: "-")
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
        // 校验 Calendar 未将非法日期滚动到下一个月。
        let verify = calendar.dateComponents([.year, .month, .day], from: date)
        return (verify.year == y && verify.month == m && verify.day == d) ? date : nil
    }

    private static func intervalComponent(for granularity: StatisticsGranularity) -> Calendar.Component {
        switch granularity {
        case .day: return .day
        case .week: return .weekOfYear
        case .month: return .month
        case .year: return .year
        }
    }

    private static func windowInterval(
        for granularity: StatisticsGranularity,
        containing date: Date,
        calendar: Calendar
    ) -> DateInterval? {
        calendar.dateInterval(of: intervalComponent(for: granularity), for: date)
    }

    private static func summarize(
        _ sessions: [ListeningSessionRecord],
        in interval: DateInterval?,
        calendar: Calendar
    ) -> ListeningSummary {
        guard let interval = interval else {
            return ListeningSummary(durationSeconds: 0, trackCount: 0, activeDayCount: 0)
        }
        var duration: Double = 0
        var trackCount: Int = 0
        var days = Set<String>()
        for s in projected(sessions) {
            guard let dayStart = dayStartDate(from: s.statisticalDay, calendar: calendar) else { continue }
            guard containsStatisticalDay(dayStart, in: interval) else { continue }
            duration = safeAdd(duration, s.listenSeconds)
            trackCount = safeAddInt(trackCount, s.trackCount)
            days.insert(s.statisticalDay)
        }
        return ListeningSummary(durationSeconds: duration, trackCount: trackCount, activeDayCount: days.count)
    }

    private static func gap(prev: MergedListeningSession, nextStartedAt: Date) -> TimeInterval {
        let prevEnd = prev.endedAt ?? prev.startedAt
        return nextStartedAt.timeIntervalSince(prevEnd)
    }

    private static func mergeEnd(prevEnd: Date?, nextEnd: Date?) -> Date? {
        switch (prevEnd, nextEnd) {
        case let (p?, n?): return max(p, n)
        case let (p?, nil): return p
        case let (nil, n?): return n
        case (nil, nil): return nil
        }
    }

    private static func safeDuration(_ seconds: Double) -> Double {
        (seconds.isFinite && seconds >= 0) ? seconds : 0
    }

    private static func safeAdd(_ a: Double, _ b: Double) -> Double {
        let safeB = safeDuration(b)
        let sum = a + safeB
        return sum.isFinite ? sum : a
    }

    private static func safeAddInt(_ a: Int, _ b: Int) -> Int {
        let safeB = max(0, b)
        let result = a.addingReportingOverflow(safeB)
        return result.overflow ? Int.max : result.partialValue
    }

    private static func isClosedSession(_ s: ListeningSessionRecord) -> Bool {
        s.isClosed && s.endedAt != nil
    }

    private static func trend(current: Double, previous: Double) -> ListeningTrend {
        if current > previous { return .up }
        if current < previous { return .down }
        return .flat
    }
}
