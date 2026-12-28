import Foundation
import SwiftUI

// MARK: - 统一收听统计加载器

/// 分页加载年度收听记录并管理当日选择，隔离取消或切换年份后的旧响应。
@Observable @MainActor
final class ListeningStatisticsLoader {

    /// 当前年记录与跨年比较记录；前一年加载失败时比较记录仅含当前年。
    struct YearResult: Equatable {
        let year: Int
        let currentRecords: [ListeningSessionRecord]
        let comparisonRecords: [ListeningSessionRecord]
    }

    /// 加载状态（空/错分离，empty 携带请求 year）。
    enum LoadState: Equatable {
        case idle
        case loading
        case loaded(YearResult)
        case empty(Int)
        case error(PlaybackPersistenceError)
    }

    /// 按年份、偏移和条数读取会话；加载器负责遍历全部页面。
    typealias YearFetch = @Sendable (_ year: Int, _ offset: Int, _ limit: Int) async -> Result<[ListeningSessionRecord], PlaybackPersistenceError>

    private(set) var state: LoadState = .idle

    /// generation token：每次 fetch/cancel/reload 递增，丢弃旧响应。
    private(set) var generation: Int = 0

    private var fetchTask: Task<Void, Never>?

    private(set) var yearRecords: [ListeningSessionRecord] = []

    /// 选中日的 statisticalDay 字符串（yyyy-MM-dd）；nil 表示未选日。
    private(set) var selectedDay: String?

    private(set) var dayRecords: [ListeningSessionRecord] = []

    // MARK: - statisticalDay 严格解析 + 窗口归属

    /// 解析 yyyy-MM-dd 统计日；拒绝日历自动滚动出的日期，例如 2 月 30 日。
    nonisolated static func statisticalDayToDate(_ statisticalDay: String, calendar: Calendar) -> Date? {
        let parts = statisticalDay.split(separator: "-")
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let y = Int(parts[0]), y > 0,
              let m = Int(parts[1]), (1...12).contains(m),
              let d = Int(parts[2]), (1...31).contains(d) else { return nil }
        var c = DateComponents()
        c.year = y; c.month = m; c.day = d
        guard let date = calendar.date(from: c) else { return nil }
        // Calendar 会归一化越界日期，须回读年月日验证原值。
        let back = calendar.dateComponents([.year, .month, .day], from: date)
        guard back.year == y, back.month == m, back.day == d else { return nil }
        return date
    }

    /// 返回记录中最近的有效统计日，供历史年份选择默认日期。
    nonisolated static func latestValidStatisticalDay(
        in records: [ListeningSessionRecord], calendar: Calendar
    ) -> String? {
        records.map(\.statisticalDay)
               .filter { statisticalDayToDate($0, calendar: calendar) != nil }
               .max()
    }

    /// 优先以选中日为摘要锚点；当前年用参考日期，历史年用记录中最近统计日或年末。
    nonisolated static func summaryReferenceDate(
        requestedYear: Int?,
        referenceDate: Date,
        calendar: Calendar,
        records: [ListeningSessionRecord],
        selectedDay: Date?
    ) -> Date {
        if let selectedDay { return selectedDay }
        let currentYear = calendar.component(.year, from: referenceDate)
        if requestedYear == currentYear { return referenceDate }
        if let year = requestedYear {
            if let latest = records.compactMap({ statisticalDayToDate($0.statisticalDay, calendar: calendar) }).max() {
                return latest
            }
            var c = DateComponents()
            c.year = year; c.month = 12; c.day = 31
            if let d = calendar.date(from: c) { return d }
        }
        return referenceDate
    }

    /// 按统计日筛选时间窗口，忽略无效日期；凌晨会话可能属于前一统计日，不能按 startedAt 归类。
    nonisolated static func currentWindowRecords(
        _ records: [ListeningSessionRecord],
        granularity: StatisticsGranularity,
        calendar: Calendar,
        referenceDate: Date
    ) -> [ListeningSessionRecord] {
        let component: Calendar.Component
        switch granularity {
        case .day: component = .day
        case .week: component = .weekOfYear
        case .month: component = .month
        case .year: component = .year
        }
        guard let interval = calendar.dateInterval(of: component, for: referenceDate) else { return [] }
        // 与核心统计共用投影门槛，避免时间轴、热力图和摘要各自计算。
        return records.filter { r in
            guard ListeningStatistics.includeInProjection(r) else { return false }
            guard let dayDate = statisticalDayToDate(r.statisticalDay, calendar: calendar) else { return false }
            return ListeningStatistics.containsStatisticalDay(dayDate, in: interval)
        }
    }

    // MARK: - 分页全量读取

    /// 空 sessionID 使用作品、开始时间、轨道和统计日组成稳定键，避免把所有空 ID 合并。
    nonisolated static func dedupKey(_ r: ListeningSessionRecord) -> String {
        if !r.sessionID.isEmpty { return r.sessionID }
        return "\(r.workID)|\(r.startedAt.timeIntervalSince1970)|\(r.trackHash ?? "")|\(r.statisticalDay)"
    }

    /// 分页读取整年并去重；任一页失败或取消时不返回部分结果，避免统计静默缺失。
    /// 满页却没有新记录视为无进展并报错；pageSize 必须为正，偏移溢出也报错。
    nonisolated static func fetchAllSessionsForYear(
        _ year: Int,
        pageSize: Int = 500,
        fetch: @escaping YearFetch
    ) async -> Result<[ListeningSessionRecord], PlaybackPersistenceError> {
        guard pageSize > 0 else {
            return .failure(.fetchFailed("invalid page size"))
        }
        var all: [ListeningSessionRecord] = []
        var seenKeys: Set<String> = []
        var offset = 0
        while true {
            if Task.isCancelled {
                return .failure(.fetchFailed("cancelled"))
            }
            let result = await fetch(year, offset, pageSize)
            if Task.isCancelled {
                return .failure(.fetchFailed("cancelled"))
            }
            switch result {
            case .success(let page):
                var newRecords: [ListeningSessionRecord] = []
                for r in page {
                    let key = dedupKey(r)
                    if !seenKeys.contains(key) {
                        seenKeys.insert(key)
                        newRecords.append(r)
                    }
                }
                all.append(contentsOf: newRecords)
                if page.count < pageSize {
                    return .success(all)
                }
                if newRecords.isEmpty {
                    return .failure(.fetchFailed("no progress: duplicate page"))
                }
                if offset > Int.max - pageSize {
                    return .failure(.fetchFailed("offset overflow"))
                }
                offset += pageSize
            case .failure(let e):
                return .failure(e)  // 中途失败：丢弃已累积页
            }
        }
    }

    // MARK: - fetch 选中年 + 前一年

    /// 加载选中年及用于跨年比较的前一年；前一年失败不阻断当前年，当前年为空时不请求前一年。
    func fetchYear(_ year: Int, using fetch: @escaping YearFetch) {
        fetchTask?.cancel()
        generation += 1
        let gen = generation
        // 同年刷新保留选择以免闪烁；切年立即清除，避免显示旧年记录。
        let decision = Self.preservationDecision(forSelectedDay: selectedDay, requestedYear: year)
        if decision == .clear {
            selectedDay = nil
            dayRecords = []
        }
        state = .loading
        fetchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let curResult = await Self.fetchAllSessionsForYear(year, fetch: fetch)
            guard !Task.isCancelled, gen == self.generation else { return }
            switch curResult {
            case .failure(let e):
                self.state = .error(e)
            case .success(let c):
                if c.isEmpty {
                    self.yearRecords = []
                    self.state = .empty(year)
                    self.restoreSelectedDay(forYear: year)
                } else {
                    self.yearRecords = c
                    let prevResult = await Self.fetchAllSessionsForYear(year - 1, fetch: fetch)
                    guard !Task.isCancelled, gen == self.generation else { return }
                    let prev: [ListeningSessionRecord] = (try? prevResult.get()) ?? []
                    self.state = .loaded(.init(year: year, currentRecords: c, comparisonRecords: c + prev))
                    self.restoreSelectedDay(forYear: year)
                }
            }
        }
    }

    // MARK: - 保持 selectedDay 重拉当前年

    /// 删除、回填或空年实时刷新时重载当前年并保留选中日；失败保留旧数据，前一年沿用已加载的比较记录。
    func reloadCurrentYearPreservingDay(using fetch: @escaping YearFetch) {
        let year: Int
        let comparisonRecords: [ListeningSessionRecord]
        switch state {
        case .loaded(let result):
            year = result.year
            comparisonRecords = result.comparisonRecords
        case .empty(let emptyYear):
            year = emptyYear
            comparisonRecords = []
        default:
            return
        }
        fetchTask?.cancel()
        generation += 1
        let gen = generation
        fetchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let curResult = await Self.fetchAllSessionsForYear(year, fetch: fetch)
            guard !Task.isCancelled, gen == self.generation else { return }
            switch curResult {
            case .success(let c):
                if c.isEmpty {
                    // 即使当年变空也保留选中日，后续数据恢复时仍可还原选择。
                    self.yearRecords = []
                    self.state = .empty(year)
                    self.restoreSelectedDay(forYear: year)
                } else {
                    self.yearRecords = c
                    // 复用前一年记录前严格核对日期，不能把所有“不属于当前年”的记录都当作前一年。
                    let prevYearPrefix = "\(year - 1)-"
                    let oldPrev = comparisonRecords.filter { r in
                        guard r.statisticalDay.hasPrefix(prevYearPrefix),
                              let dayDate = Self.statisticalDayToDate(r.statisticalDay, calendar: .current),
                              Calendar.current.component(.year, from: dayDate) == year - 1 else {
                            return false
                        }
                        return true
                    }
                    self.state = .loaded(.init(year: year, currentRecords: c, comparisonRecords: c + oldPrev))
                    self.restoreSelectedDay(forYear: year)
                }
            case .failure:
                break
            }
        }
    }

    // MARK: - 选中某日

    /// 选中某日：按 statisticalDay 从内存记录中筛选当日数据。
    /// `day` 为 yyyy-MM-dd 字符串。nil 清空当日选择。
    func selectDay(_ day: String?) {
        selectedDay = day
        if let day {
            dayRecords = yearRecords
                .filter { $0.statisticalDay == day && ListeningStatistics.includeInProjection($0) }
                .sorted { $0.startedAt > $1.startedAt }
        } else {
            dayRecords = []
        }
    }

    // MARK: - 统一恢复 selectedDay

    /// 同年重新筛选已选日期，切年则清空选择；调用方须先排除过期请求。
    func restoreSelectedDay(forYear year: Int) {
        if let day = selectedDay, Self.statisticalDayYearMatches(day, year) {
            selectDay(day)
        } else {
            selectedDay = nil
            dayRecords = []
        }
    }

    /// 仅检查前四字符解析出的年份，用于保留选择；不验证完整日期。
    nonisolated static func statisticalDayYearMatches(_ statisticalDay: String, _ year: Int) -> Bool {
        guard statisticalDay.count >= 4 else { return false }
        let prefix = statisticalDay.prefix(4)
        guard let y = Int(prefix) else { return false }
        return y == year
    }

    /// 同年加载保留当日选择，切年或无选择时清空。
    nonisolated static func preservationDecision(forSelectedDay selectedDay: String?, requestedYear: Int) -> SelectedDayPreservationDecision {
        guard let day = selectedDay else { return .clear }
        return statisticalDayYearMatches(day, requestedYear) ? .preserve : .clear
    }

    // MARK: - 取消 / 标记

    /// 取消加载并使旧结果失效，页面状态回到 idle。
    func cancel() {
        fetchTask?.cancel()
        generation += 1
        state = .idle
    }

    func markEmpty(_ year: Int) {
        state = .empty(year)
    }

    func markError(_ error: PlaybackPersistenceError) {
        state = .error(error)
    }

    /// 等待当前加载完成，供测试确定性同步，避免固定延时造成误判。
    func awaitFetchCompletion() async {
        await fetchTask?.value
    }

    // MARK: - 测试与预览数据

    /// 直接注入年度记录供测试和预览，不读取存储。
    func loadFixture(year: Int, records: [ListeningSessionRecord]) {
        yearRecords = records
        state = .loaded(.init(year: year, currentRecords: records, comparisonRecords: records))
    }
}

/// 加载期间是否保留选中日。
enum SelectedDayPreservationDecision: Sendable, Equatable {
    case preserve   // 同年：保留 selectedDay，loaded 后 restoreSelectedDay 恢复 dayRecords
    case clear      // 切年或无选择：立即清 selectedDay/dayRecords
}

// MARK: - 元数据回填协调器

/// 为缺失标题、社团或封面的会话回填作品信息；每次最多并发三个请求。
/// 同一实例每部作品仅尝试一次，失败不阻断其他作品；重置尝试集合后才可重试。
actor MetadataBackfillCoordinator {

    /// 在 MainActor 完成作品与封面投影后跨 actor 传递的值快照，避免传递未声明 Sendable 的 Work。
    struct WorkMetadataSnapshot: Sendable, Equatable {
        let title: String
        let circleName: String?
        let sourceID: String?
        let artworkURL: String?
    }

    /// 在 MainActor 获取作品快照；查询失败返回 nil。
    typealias FetchWork = @MainActor @Sendable (Int) async -> WorkMetadataSnapshot?

    /// 注入的回填闭包：`backfill(workID, workTitle, circleName, sourceID, artworkURL) -> PersistenceOpStatus`。
    typealias Backfill = @Sendable (Int, String?, String?, String?, String?) async -> PersistenceOpStatus

    /// 作品元数据获取与持久回填的结果。
    struct BackfillResult: Sendable, Equatable {
        let workID: Int
        let fetched: Bool       // 是否成功 getWork
        let status: PersistenceOpStatus
        /// applied 或 noop 都允许刷新；noop 可能表示字段已被其他操作补全。
        let persisted: Bool
        /// 仅 applied 表示本次实际写入；是否刷新应检查 persisted。
        let backfilled: Bool
        let workTitle: String?
        let circleName: String?
        let sourceID: String?
        let artworkURL: String?
    }

    private var attemptedWorkIDs: Set<Int> = []

    private let maxConcurrency = 3

    private let fetchWork: FetchWork
    private let backfill: Backfill

    init(fetchWork: @escaping FetchWork,
         backfill: @escaping Backfill) {
        self.fetchWork = fetchWork
        self.backfill = backfill
    }

    /// 对缺失元数据的作品去重回填；同一实例已尝试的作品跳过。
    func backfillMissing(for records: [ListeningSessionRecord]) async -> [BackfillResult] {
        var pendingWorkIDs: [Int] = []
        var seen: Set<Int> = []
        for r in records {
            guard !seen.contains(r.workID) else { continue }
            seen.insert(r.workID)
            if attemptedWorkIDs.contains(r.workID) { continue }
            if r.workTitle.isEmpty || r.circleName.isEmpty || r.artworkURL.isEmpty {
                pendingWorkIDs.append(r.workID)
                attemptedWorkIDs.insert(r.workID)
            }
        }
        guard !pendingWorkIDs.isEmpty else { return [] }

        // 完成一个请求才补充下一个，避免预先创建无界任务。
        return await withTaskGroup(of: BackfillResult.self) { group in
            var results: [BackfillResult] = []
            var index = 0
            var inFlight = 0

            while index < pendingWorkIDs.count || inFlight > 0 {
                while inFlight < maxConcurrency, index < pendingWorkIDs.count {
                    let workID = pendingWorkIDs[index]
                    index += 1
                    inFlight += 1
                    let fetchWork = self.fetchWork
                    let backfill = self.backfill
                    group.addTask {
                        await Self.processWork(workID: workID,
                                               fetchWork: fetchWork,
                                               backfill: backfill)
                    }
                }
                if let result = await group.next() {
                    results.append(result)
                    inFlight -= 1
                }
            }
            return results
        }
    }

    private static func processWork(
        workID: Int,
        fetchWork: FetchWork,
        backfill: Backfill
    ) async -> BackfillResult {
        guard let snapshot = await fetchWork(workID) else {
            return BackfillResult(workID: workID, fetched: false,
                                  status: .failed, persisted: false, backfilled: false,
                                  workTitle: nil, circleName: nil, sourceID: nil, artworkURL: nil)
        }
        let workTitle = snapshot.title
        let circleName = snapshot.circleName
        let sourceID = snapshot.sourceID
        let artworkURL = snapshot.artworkURL
        let status = await backfill(workID, workTitle, circleName, sourceID, artworkURL)
        return BackfillResult(workID: workID, fetched: true,
                              status: status,
                              persisted: status == .applied || status == .noop,
                              backfilled: status == .applied,
                              workTitle: workTitle, circleName: circleName,
                              sourceID: sourceID, artworkURL: artworkURL)
    }

    func resetAttempted() {
        attemptedWorkIDs.removeAll()
    }

    func attemptedWorkIDsSnapshot() -> Set<Int> {
        attemptedWorkIDs
    }
}
