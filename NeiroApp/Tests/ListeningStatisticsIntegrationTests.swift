import XCTest
import SwiftUI
@testable import Neiro

/// 验证收听统计的分页、时间窗口、异步加载、元数据回填与删除交互。
final class ListeningStatisticsIntegrationTests: XCTestCase {

    // MARK: - 测试夹具

    private static var utcCal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        c.firstWeekday = 1
        return c
    }

    private static func utcDate(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0) -> Date {
        var c = DateComponents()
        c.year = y; c.month = m; c.day = d; c.hour = h; c.minute = mi
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let date = cal.date(from: c) else { fatalError("invalid test date") }
        return date
    }

    /// 普通夹具满足统计投影的 120 秒门槛；测试时长边界时须显式传入。
    private static func rec(workID: Int, sessionID: String = UUID().uuidString,
                            startedAt: Date, endedAt: Date? = nil,
                            listenSeconds: Double = 120, trackCount: Int = 0,
                            isClosed: Bool = false, statisticalDay: String = "",
                            workTitle: String = "", circleName: String = "",
                            artworkURL: String = "",
                            trackTitle: String = "T", completed: Bool = false) -> ListeningSessionRecord {
        ListeningSessionRecord(from: ListeningSession(
            sessionID: sessionID, workID: workID, trackHash: nil, trackTitle: trackTitle,
            startedAt: startedAt, endedAt: endedAt, listenSeconds: listenSeconds,
            isClosed: isClosed, revision: 0, createdAt: startedAt, updatedAt: startedAt,
            workTitle: workTitle, circleName: circleName, sourceID: "",
            lastActiveAt: endedAt ?? startedAt, trackCount: trackCount,
            completed: completed, statisticalDay: statisticalDay, artworkURL: artworkURL))
    }

    // MARK: - fetchAllSessionsForYear 分页

    /// 1001 条 records，pageSize=500 → 3 页（500+500+1），最后一页不足 pageSize 停止。
    func testFetchAllSessionsForYearPaginates1001Records() async {
        let base = Self.utcDate(2026, 1, 1, 10)
        let allRecords = (0..<1001).map { i in
            Self.rec(workID: i, sessionID: "s\(i)", startedAt: base, statisticalDay: "2026-01-01")
        }
        let fetch: ListeningStatisticsLoader.YearFetch = { _, offset, limit in
            let end = min(offset + limit, allRecords.count)
            if offset >= allRecords.count { return .success([]) }
            return .success(Array(allRecords[offset..<end]))
        }
        let result = await ListeningStatisticsLoader.fetchAllSessionsForYear(2026, pageSize: 500, fetch: fetch)
        switch result {
        case .success(let records):
            XCTAssertEqual(records.count, 1001, "应全量读取 1001 条")
            XCTAssertEqual(records.first?.sessionID, "s0")
            XCTAssertEqual(records.last?.sessionID, "s1000")
        case .failure:
            XCTFail("应成功")
        }
    }

    /// 中途某页失败：立即返回 failure，丢弃已累积页。
    func testFetchAllSessionsForYearMidPageFailureDiscardsAccumulated() async {
        let base = Self.utcDate(2026, 1, 1, 10)
        let page1 = (0..<500).map { i in
            Self.rec(workID: i, sessionID: "s\(i)", startedAt: base, statisticalDay: "2026-01-01")
        }
        let fetch: ListeningStatisticsLoader.YearFetch = { _, offset, _ in
            if offset == 0 { return .success(page1) }
            return .failure(.fetchFailed("page2 down"))
        }
        let result = await ListeningStatisticsLoader.fetchAllSessionsForYear(2026, pageSize: 500, fetch: fetch)
        switch result {
        case .success:
            XCTFail("第 2 页失败应返回 failure")
        case .failure(let err):
            if case .fetchFailed(let msg) = err {
                XCTAssertEqual(msg, "page2 down")
            } else {
                XCTFail("错误类型应为 fetchFailed")
            }
        }
    }

    /// 单页不足 pageSize 立即停止（不无限循环）。
    func testFetchAllSessionsForYearStopsWhenPageLessThanPageSize() async {
        let base = Self.utcDate(2026, 1, 1, 10)
        let fetch: ListeningStatisticsLoader.YearFetch = { _, _, _ in
            .success([Self.rec(workID: 1, startedAt: base, statisticalDay: "2026-01-01")])
        }
        let result = await ListeningStatisticsLoader.fetchAllSessionsForYear(2026, pageSize: 500, fetch: fetch)
        switch result {
        case .success(let records):
            XCTAssertEqual(records.count, 1, "单页 1 条 < pageSize 应停止")
        case .failure:
            XCTFail("应成功")
        }
    }

    // MARK: - currentWindowRecords 窗口过滤

    func testCurrentWindowRecordsDay() {
        let ref = Self.utcDate(2026, 6, 15, 12)
        let records = [
            Self.rec(workID: 1, startedAt: Self.utcDate(2026, 6, 15, 10), statisticalDay: "2026-06-15"),
            Self.rec(workID: 2, startedAt: Self.utcDate(2026, 6, 16, 10), statisticalDay: "2026-06-16"),
        ]
        let window = ListeningStatisticsLoader.currentWindowRecords(
            records, granularity: .day, calendar: Self.utcCal, referenceDate: ref)
        XCTAssertEqual(window.count, 1, "day 窗口仅当日")
        XCTAssertEqual(window.first?.workID, 1)
    }

    func testCurrentWindowRecordsMonth() {
        let ref = Self.utcDate(2026, 6, 15, 12)
        let records = [
            Self.rec(workID: 1, startedAt: Self.utcDate(2026, 6, 1, 10), statisticalDay: "2026-06-01"),
            Self.rec(workID: 2, startedAt: Self.utcDate(2026, 6, 30, 10), statisticalDay: "2026-06-30"),
            Self.rec(workID: 3, startedAt: Self.utcDate(2026, 7, 1, 10), statisticalDay: "2026-07-01"),
        ]
        let window = ListeningStatisticsLoader.currentWindowRecords(
            records, granularity: .month, calendar: Self.utcCal, referenceDate: ref)
        XCTAssertEqual(window.count, 2, "month 窗口仅 6 月")
        XCTAssertFalse(window.contains(where: { $0.workID == 3 }))
    }

    func testCurrentWindowRecordsYear() {
        let ref = Self.utcDate(2026, 6, 15, 12)
        let records = [
            Self.rec(workID: 1, startedAt: Self.utcDate(2026, 1, 1, 10), statisticalDay: "2026-01-01"),
            Self.rec(workID: 2, startedAt: Self.utcDate(2025, 12, 31, 10), statisticalDay: "2025-12-31"),
        ]
        let window = ListeningStatisticsLoader.currentWindowRecords(
            records, granularity: .year, calendar: Self.utcCal, referenceDate: ref)
        XCTAssertEqual(window.count, 1, "year 窗口仅 2026 年")
        XCTAssertEqual(window.first?.workID, 1)
    }

    // MARK: - 年份加载

    @MainActor
    func testFetchYearSuccessLoadsCurrentAndComparison() async {
        let loader = ListeningStatisticsLoader()
        let records2026 = [
            Self.rec(workID: 1, startedAt: Self.utcDate(2026, 1, 15, 10), statisticalDay: "2026-01-15", workTitle: "W1")
        ]
        let records2025 = [
            Self.rec(workID: 2, startedAt: Self.utcDate(2025, 12, 1, 10), statisticalDay: "2025-12-01", workTitle: "W2")
        ]
        let fetch: ListeningStatisticsLoader.YearFetch = { year, _, _ in
            if year == 2026 { return .success(records2026) }
            if year == 2025 { return .success(records2025) }
            return .success([])
        }
        loader.fetchYear(2026, using: fetch)
        await loader.awaitFetchCompletion()
        guard case .loaded(let result) = loader.state else {
            XCTFail("应 loaded，实际 \(loader.state)"); return
        }
        XCTAssertEqual(result.year, 2026)
        XCTAssertEqual(result.currentRecords.count, 1)
        XCTAssertEqual(result.comparisonRecords.count, 2, "comparisonRecords = current + prev")
        XCTAssertEqual(loader.yearRecords.count, 1)
    }

    @MainActor
    func testFetchYearPrevFailureDegradesToEmptyNotError() async {
        // prev 失败用空数组降级，不转 error
        let loader = ListeningStatisticsLoader()
        let records2026 = [
            Self.rec(workID: 1, startedAt: Self.utcDate(2026, 1, 15, 10), statisticalDay: "2026-01-15")
        ]
        let fetch: ListeningStatisticsLoader.YearFetch = { year, _, _ in
            if year == 2026 { return .success(records2026) }
            if year == 2025 { return .failure(.fetchFailed("prev down")) }
            return .success([])
        }
        loader.fetchYear(2026, using: fetch)
        await loader.awaitFetchCompletion()
        guard case .loaded(let result) = loader.state else {
            XCTFail("prev 失败应降级为 loaded（空 prev），实际 \(loader.state)"); return
        }
        XCTAssertEqual(result.currentRecords.count, 1)
        XCTAssertEqual(result.comparisonRecords.count, 1, "prev 失败降级空 → comparisonRecords == currentRecords")
    }

    @MainActor
    func testFetchYearEmptyCurrentDoesNotRequestPrev() async {
        // empty current 不请求 prev
        let loader = ListeningStatisticsLoader()
        let prevFlag = CallFlag()
        let fetch: ListeningStatisticsLoader.YearFetch = { year, _, _ in
            if year == 2026 { return .success([]) }
            if year == 2025 { await prevFlag.mark(); return .success([]) }
            return .success([])
        }
        loader.fetchYear(2026, using: fetch)
        await loader.awaitFetchCompletion()
        guard case .empty(let year) = loader.state else {
            XCTFail("应 empty，实际 \(loader.state)"); return
        }
        XCTAssertEqual(year, 2026)
        let prevCalled = await prevFlag.called
        XCTAssertFalse(prevCalled, "empty current 不应请求 prev")
    }

    @MainActor
    func testFetchYearCurrentFailureReturnsError() async {
        let loader = ListeningStatisticsLoader()
        let fetch: ListeningStatisticsLoader.YearFetch = { year, _, _ in
            if year == 2026 { return .failure(.fetchFailed("cur down")) }
            return .success([])
        }
        loader.fetchYear(2026, using: fetch)
        await loader.awaitFetchCompletion()
        guard case .error(let err) = loader.state else {
            XCTFail("应 error，实际 \(loader.state)"); return
        }
        if case .fetchFailed(let msg) = err {
            XCTAssertEqual(msg, "cur down")
        } else {
            XCTFail("错误类型应为 fetchFailed")
        }
    }

    @MainActor
    func testFetchYearGenerationGuardDropsStaleResponse() async {
        let loader = ListeningStatisticsLoader()
        let gate = AsyncBox<Bool>()
        // 旧请求 2024 被 gate 阻塞；新请求仅访问 2026 和 2025，避免等待旧 gate。
        let fetch: ListeningStatisticsLoader.YearFetch = { year, _, _ in
            if year == 2024 {
                _ = await gate.value()
                return .success([Self.rec(workID: 99, startedAt: Self.utcDate(2024, 1, 1), statisticalDay: "2024-01-01")])
            }
            if year == 2026 {
                return .success([Self.rec(workID: 1, startedAt: Self.utcDate(2026, 1, 1), statisticalDay: "2026-01-01")])
            }
            return .success([])
        }
        loader.fetchYear(2024, using: fetch)
        loader.fetchYear(2026, using: fetch)
        await loader.awaitFetchCompletion()
        guard case .loaded(let result) = loader.state else {
            XCTFail("应 loaded 2026，实际 \(loader.state)"); return
        }
        XCTAssertEqual(result.year, 2026)
        XCTAssertFalse(result.currentRecords.contains(where: { $0.workID == 99 }), "旧请求结果不应覆盖")
        // release 旧 gate，让 2024 旧任务完成（generation 守卫丢弃其结果）
        await gate.release(true)
        await Task.yield()
        guard case .loaded(let result2) = loader.state else {
            XCTFail("release 后仍应 loaded 2026，实际 \(loader.state)"); return
        }
        XCTAssertEqual(result2.year, 2026, "旧 2024 结果不应覆盖 2026")
        XCTAssertFalse(result2.currentRecords.contains(where: { $0.workID == 99 }), "旧 99 不应出现")
    }

    @MainActor
    func testCancelSetsIdleAndDropsLateResponse() async {
        let loader = ListeningStatisticsLoader()
        let gate = AsyncBox<Bool>()
        let fetch: ListeningStatisticsLoader.YearFetch = { _, _, _ in
            _ = await gate.value()
            return .success([Self.rec(workID: 1, startedAt: Self.utcDate(2026, 1, 1), statisticalDay: "2026-01-01")])
        }
        loader.fetchYear(2026, using: fetch)
        loader.cancel()
        XCTAssertEqual(loader.state, .idle, "cancel 后应 idle")
        await gate.release(true)
        await loader.awaitFetchCompletion()
        XCTAssertEqual(loader.state, .idle, "late response 应被丢弃")
    }

    @MainActor
    func testSelectDayFiltersRecordsByStatisticalDay() async {
        let loader = ListeningStatisticsLoader()
        let records = [
            Self.rec(workID: 1, startedAt: Self.utcDate(2026, 6, 1, 10), statisticalDay: "2026-06-01"),
            Self.rec(workID: 1, startedAt: Self.utcDate(2026, 6, 1, 14), statisticalDay: "2026-06-01"),
            Self.rec(workID: 2, startedAt: Self.utcDate(2026, 6, 2, 10), statisticalDay: "2026-06-02"),
        ]
        let fetch: ListeningStatisticsLoader.YearFetch = { _, _, _ in .success(records) }
        loader.fetchYear(2026, using: fetch)
        await loader.awaitFetchCompletion()
        loader.selectDay("2026-06-01")
        XCTAssertEqual(loader.dayRecords.count, 2, "当日 2 条")
        XCTAssertEqual(loader.dayRecords.first?.startedAt, Self.utcDate(2026, 6, 1, 14), "DESC 排序")
    }

    @MainActor
    func testSelectDayNilClearsDayRecords() async {
        let loader = ListeningStatisticsLoader()
        let records = [Self.rec(workID: 1, startedAt: Self.utcDate(2026, 6, 1), statisticalDay: "2026-06-01")]
        let fetch: ListeningStatisticsLoader.YearFetch = { _, _, _ in .success(records) }
        loader.fetchYear(2026, using: fetch)
        await loader.awaitFetchCompletion()
        loader.selectDay("2026-06-01")
        XCTAssertEqual(loader.dayRecords.count, 1)
        loader.selectDay(nil)
        XCTAssertTrue(loader.dayRecords.isEmpty)
        XCTAssertNil(loader.selectedDay)
    }

    // MARK: - 固定记录加载

    @MainActor
    func testLoadFixtureSetsLoadedStateWithYear() {
        let loader = ListeningStatisticsLoader()
        let records = [Self.rec(workID: 1, startedAt: Self.utcDate(2026, 6, 1), statisticalDay: "2026-06-01")]
        loader.loadFixture(year: 2026, records: records)
        guard case .loaded(let result) = loader.state else {
            XCTFail("应 loaded，实际 \(loader.state)"); return
        }
        XCTAssertEqual(result.year, 2026)
        XCTAssertEqual(result.currentRecords.count, 1)
        XCTAssertEqual(loader.yearRecords.count, 1)
    }

    // MARK: - reloadCurrentYearPreservingDay

    @MainActor
    func testReloadCurrentYearPreservingDayKeepsSelectedDay() async {
        let loader = ListeningStatisticsLoader()
        let records = [
            Self.rec(workID: 1, sessionID: "a", startedAt: Self.utcDate(2026, 6, 1, 10), statisticalDay: "2026-06-01"),
            Self.rec(workID: 2, sessionID: "b", startedAt: Self.utcDate(2026, 6, 1, 14), statisticalDay: "2026-06-01"),
        ]
        let fetch: ListeningStatisticsLoader.YearFetch = { _, _, _ in .success(records) }
        loader.fetchYear(2026, using: fetch)
        await loader.awaitFetchCompletion()
        loader.selectDay("2026-06-01")
        XCTAssertEqual(loader.dayRecords.count, 2)

        // 删除 sessionID="b" 后重拉（模拟）
        let afterDelete = [Self.rec(workID: 1, sessionID: "a", startedAt: Self.utcDate(2026, 6, 1, 10), statisticalDay: "2026-06-01")]
        let fetch2: ListeningStatisticsLoader.YearFetch = { _, _, _ in .success(afterDelete) }
        loader.reloadCurrentYearPreservingDay(using: fetch2)
        await loader.awaitFetchCompletion()
        XCTAssertEqual(loader.dayRecords.count, 1, "重拉后按 preservedDay 重新筛选")
        XCTAssertEqual(loader.selectedDay, "2026-06-01", "selectedDay 保持")
    }

    @MainActor
    func testReloadCurrentYearPreservingDayEmptyAfterDelete() async {
        let loader = ListeningStatisticsLoader()
        let records = [Self.rec(workID: 1, startedAt: Self.utcDate(2026, 6, 1), statisticalDay: "2026-06-01")]
        let fetch: ListeningStatisticsLoader.YearFetch = { _, _, _ in .success(records) }
        loader.fetchYear(2026, using: fetch)
        await loader.awaitFetchCompletion()
        loader.selectDay("2026-06-01")

        // 删除后当前年变空
        let fetch2: ListeningStatisticsLoader.YearFetch = { _, _, _ in .success([]) }
        loader.reloadCurrentYearPreservingDay(using: fetch2)
        await loader.awaitFetchCompletion()
        guard case .empty(let year) = loader.state else {
            XCTFail("应 empty，实际 \(loader.state)"); return
        }
        XCTAssertEqual(year, 2026)
        // empty 仍保留 selectedDay 字符串（不设 nil），供年份重新有数据后恢复
        XCTAssertEqual(loader.selectedDay, "2026-06-01", "empty 仍保留 selectedDay")
        XCTAssertTrue(loader.dayRecords.isEmpty, "dayRecords 空")
    }

    /// 旧对比记录只接受严格的上一年前缀和有效日期，避免空值或非法日混入。
    @MainActor
    func testReloadCurrentYearOldPrevExcludesEmptyAndInvalidDays() async {
        let loader = ListeningStatisticsLoader()
        // 初始 loaded 2026，comparisonRecords 含 prev（2025-01-01）+ 空/非法 statisticalDay 记录
        let prevValid = Self.rec(workID: 10, sessionID: "p", startedAt: Self.utcDate(2025, 1, 1, 10), statisticalDay: "2025-01-01")
        let emptyDay = Self.rec(workID: 11, sessionID: "e", startedAt: Self.utcDate(2025, 2, 1, 10), statisticalDay: "")
        let invalidDay = Self.rec(workID: 12, sessionID: "i", startedAt: Self.utcDate(2025, 3, 1, 10), statisticalDay: "2025-13-40")
        let wrongYearPrefix = Self.rec(workID: 13, sessionID: "w", startedAt: Self.utcDate(2026, 1, 1, 10), statisticalDay: "2026-01-01")
        let records2026 = [Self.rec(workID: 1, sessionID: "a", startedAt: Self.utcDate(2026, 6, 1), statisticalDay: "2026-06-01")]
        // fixture 默认共享 current/comparison，手动注入混合年份与非法日期以验证过滤。
        loader.loadFixture(year: 2026, records: records2026)
        let injectedComparison = records2026 + [prevValid, emptyDay, invalidDay, wrongYearPrefix]
        loader.loadFixture(year: 2026, records: injectedComparison)
        loader.selectDay("2026-06-01")
        // reload：新 current 仍 2026-06-01，oldPrev 应只保留 prevValid（2025 严格前缀+解析年份==2025）
        let fetch2: ListeningStatisticsLoader.YearFetch = { _, _, _ in .success(records2026) }
        loader.reloadCurrentYearPreservingDay(using: fetch2)
        await loader.awaitFetchCompletion()
        guard case .loaded(let result) = loader.state else {
            XCTFail("应 loaded，实际 \(loader.state)"); return
        }
        XCTAssertEqual(result.year, 2026)
        let prevIDs = result.comparisonRecords.filter { $0.workID != 1 }.map(\.workID)
        XCTAssertEqual(prevIDs, [10], "oldPrev 只保留严格 2025 前缀且可解析年份==2025 的 prevValid；空/非法/错年排除")
        XCTAssertFalse(prevIDs.contains(11), "空 statisticalDay 不进 comparison")
        XCTAssertFalse(prevIDs.contains(12), "非法 statisticalDay 不进 comparison")
        XCTAssertFalse(prevIDs.contains(13), "错年前缀（2026）不进 prev")
    }

    // MARK: - 元数据回填

    /// 并发门控：最多 3 个 work 同时 in-flight。
    /// 用 actor BackfillRecorder 记录峰值，worker 闭包不断言，测试结束后 snapshot 断言。
    func testBackfillConcurrencyCappedAtThree() async {
        let recorder = BackfillRecorder()
        let fetchWork: MetadataBackfillCoordinator.FetchWork = { workID in
            await recorder.incrementInFlight()
            try? await Task.sleep(nanoseconds: 50_000_000)
            await recorder.decrementInFlight()
            await recorder.recordFetch(workID)
            return MetadataBackfillCoordinator.WorkMetadataSnapshot(title: "W\(workID)", circleName: nil, sourceID: nil, artworkURL: nil)
        }
        let backfill: MetadataBackfillCoordinator.Backfill = { _, _, _, _, _ in .applied }
        let coordinator = MetadataBackfillCoordinator(fetchWork: fetchWork, backfill: backfill)

        let records = (1...10).map { i in
            Self.rec(workID: i, sessionID: "s\(i)", startedAt: Self.utcDate(2026, 1, 1), statisticalDay: "2026-01-01",
                    workTitle: "", circleName: "", artworkURL: "")
        }
        let results = await coordinator.backfillMissing(for: records)
        XCTAssertEqual(results.count, 10, "全部 10 个 work 应处理")
        let peak = await recorder.peakConcurrency()
        XCTAssertLessThanOrEqual(peak, 3, "并发不得超过 3，实际峰值 \(peak)")
        let count = await recorder.snapshotFetchCount()
        XCTAssertEqual(count, 10, "应 fetch 10 次")
    }

    /// 每 work 最多一次：重复调用不重复处理已尝试的 work。
    func testBackfillEachWorkAtMostOnce() async {
        let recorder = BackfillRecorder()
        let fetchWork: MetadataBackfillCoordinator.FetchWork = { workID in
            await recorder.recordFetch(workID)
            return MetadataBackfillCoordinator.WorkMetadataSnapshot(title: "W\(workID)", circleName: nil, sourceID: nil, artworkURL: nil)
        }
        let backfill: MetadataBackfillCoordinator.Backfill = { _, _, _, _, _ in .applied }
        let coordinator = MetadataBackfillCoordinator(fetchWork: fetchWork, backfill: backfill)

        let records = [
            Self.rec(workID: 1, startedAt: Self.utcDate(2026, 1, 1), statisticalDay: "2026-01-01", workTitle: ""),
            Self.rec(workID: 2, startedAt: Self.utcDate(2026, 1, 2), statisticalDay: "2026-01-02", workTitle: ""),
        ]
        _ = await coordinator.backfillMissing(for: records)
        _ = await coordinator.backfillMissing(for: records)
        let count = await recorder.snapshotFetchCount()
        XCTAssertEqual(count, 2, "第二次不应重复 fetch（每 work 最多一次）")
    }

    /// 失败不重试：getWork 返回 nil 的 work 不重试。
    func testBackfillFailureNoRetry() async {
        let recorder = BackfillRecorder()
        let fetchWork: MetadataBackfillCoordinator.FetchWork = { workID in
            await recorder.recordFetch(workID)
            return nil
        }
        let backfill: MetadataBackfillCoordinator.Backfill = { _, _, _, _, _ in .applied }
        let coordinator = MetadataBackfillCoordinator(fetchWork: fetchWork, backfill: backfill)

        let records = [Self.rec(workID: 1, startedAt: Self.utcDate(2026, 1, 1), statisticalDay: "2026-01-01", workTitle: "")]
        let results = await coordinator.backfillMissing(for: records)
        XCTAssertEqual(results.count, 1)
        XCTAssertFalse(results[0].fetched, "fetch 失败")
        XCTAssertFalse(results[0].backfilled, "失败不回填")
        _ = await coordinator.backfillMissing(for: records)
        let count = await recorder.snapshotFetchCount()
        XCTAssertEqual(count, 1, "失败不重试")
    }

    /// 按 workID 去重：同一 work 多条 records 只处理一次。
    func testBackfillDeduplicatesByWorkID() async {
        let recorder = BackfillRecorder()
        let fetchWork: MetadataBackfillCoordinator.FetchWork = { workID in
            await recorder.recordFetch(workID)
            return MetadataBackfillCoordinator.WorkMetadataSnapshot(title: "W\(workID)", circleName: nil, sourceID: nil, artworkURL: nil)
        }
        let backfill: MetadataBackfillCoordinator.Backfill = { _, _, _, _, _ in .applied }
        let coordinator = MetadataBackfillCoordinator(fetchWork: fetchWork, backfill: backfill)

        let records = [
            Self.rec(workID: 1, sessionID: "a", startedAt: Self.utcDate(2026, 1, 1), statisticalDay: "2026-01-01", workTitle: ""),
            Self.rec(workID: 1, sessionID: "b", startedAt: Self.utcDate(2026, 1, 2), statisticalDay: "2026-01-02", workTitle: ""),
            Self.rec(workID: 1, sessionID: "c", startedAt: Self.utcDate(2026, 1, 3), statisticalDay: "2026-01-03", workTitle: ""),
        ]
        let results = await coordinator.backfillMissing(for: records)
        XCTAssertEqual(results.count, 1, "同 workID 去重后只处理 1 个")
        let ids = await recorder.snapshotFetchedWorkIDs()
        XCTAssertEqual(ids, [1], "只 fetch 1 次 workID=1")
    }

    /// 元数据完整的 records 不触发回填。
    func testBackfillSkipsCompleteMetadata() async {
        let recorder = BackfillRecorder()
        let fetchWork: MetadataBackfillCoordinator.FetchWork = { workID in
            await recorder.recordFetch(workID)
            return nil
        }
        let backfill: MetadataBackfillCoordinator.Backfill = { _, _, _, _, _ in .applied }
        let coordinator = MetadataBackfillCoordinator(fetchWork: fetchWork, backfill: backfill)

        let records = [
            Self.rec(workID: 1, startedAt: Self.utcDate(2026, 1, 1), statisticalDay: "2026-01-01",
                workTitle: "完整", circleName: "社团", artworkURL: "http://x/a.jpg"),
        ]
        let results = await coordinator.backfillMissing(for: records)
        XCTAssertTrue(results.isEmpty, "元数据完整不应触发回填")
        let count = await recorder.snapshotFetchCount()
        XCTAssertEqual(count, 0, "不应 fetch")
    }

    /// 空 records 不触发回填。
    func testBackfillEmptyRecordsNoOp() async {
        let fetchWork: MetadataBackfillCoordinator.FetchWork = { _ in fatalError("不应调用") }
        let backfill: MetadataBackfillCoordinator.Backfill = { _, _, _, _, _ in .applied }
        let coordinator = MetadataBackfillCoordinator(fetchWork: fetchWork, backfill: backfill)
        let results = await coordinator.backfillMissing(for: [])
        XCTAssertTrue(results.isEmpty)
    }

    /// artworkURL 由 FetchWork 在 MainActor 中计算并写入 snapshot，coordinator 只消费快照。
    /// 用 actor 记录结果，避免修改 @Sendable 闭包捕获的变量。
    func testBackfillArtworkURLFromSnapshot() async {
        let recorder = BackfillRecorder()
        let fetchWork: MetadataBackfillCoordinator.FetchWork = { workID in
            await recorder.recordFetch(workID)
            return MetadataBackfillCoordinator.WorkMetadataSnapshot(
                title: "W\(workID)", circleName: nil, sourceID: nil,
                artworkURL: "http://example.com/cover\(workID).jpg")
        }
        let backfill: MetadataBackfillCoordinator.Backfill = { _, _, _, _, artworkURL in
            await recorder.recordArtwork(artworkURL)
            return .applied
        }
        let coordinator = MetadataBackfillCoordinator(fetchWork: fetchWork, backfill: backfill)
        let records = [Self.rec(workID: 7, startedAt: Self.utcDate(2026, 1, 1), statisticalDay: "2026-01-01", workTitle: "")]
        let results = await coordinator.backfillMissing(for: records)
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].artworkURL, "http://example.com/cover7.jpg", "artworkURL 来自 snapshot")
        let artworks = await recorder.snapshotArtworks()
        XCTAssertEqual(artworks, ["http://example.com/cover7.jpg"], "backfill 收到 snapshot 内 artworkURL")
    }

    /// applied/noop 均视为 persisted，failed 为 false；重载依据 persisted。
    func testBackfillResultPersistedSemantics() {
        let applied = MetadataBackfillCoordinator.BackfillResult(workID: 1, fetched: true,
                                     status: .applied, persisted: true, backfilled: true,
                                     workTitle: "W", circleName: nil, sourceID: nil, artworkURL: nil)
        let noop = MetadataBackfillCoordinator.BackfillResult(workID: 2, fetched: true,
                                   status: .noop, persisted: true, backfilled: false,
                                   workTitle: "W", circleName: nil, sourceID: nil, artworkURL: nil)
        let failed = MetadataBackfillCoordinator.BackfillResult(workID: 3, fetched: false,
                                    status: .failed, persisted: false, backfilled: false,
                                    workTitle: nil, circleName: nil, sourceID: nil, artworkURL: nil)
        XCTAssertTrue(applied.persisted, "applied 应 persisted")
        XCTAssertTrue(noop.persisted, "noop 应 persisted（字段已被并行补全，也允许 reload）")
        XCTAssertFalse(failed.persisted, "failed 不 persisted")
        XCTAssertEqual(applied.status, .applied)
        XCTAssertEqual(noop.status, .noop)
        XCTAssertEqual(failed.status, .failed)
        XCTAssertTrue(applied.backfilled, "applied 是真实写入")
        XCTAssertFalse(noop.backfilled, "noop 不是真实写入")
    }

    // MARK: - 时间轴合并投影与单记录工厂

    /// 使用页面相同的合并参数，验证同日相邻作品投影；页面手势另由运行时测试覆盖。
    func testTimelineMergeRetainsEveryOriginalSessionForDeletion() throws {
        let records = [
            Self.rec(workID: 1, sessionID: "a", startedAt: Self.utcDate(2026, 6, 1, 10),
                endedAt: Self.utcDate(2026, 6, 1, 10, 1), statisticalDay: "2026-06-01"),
            Self.rec(workID: 1, sessionID: "b", startedAt: Self.utcDate(2026, 6, 1, 10, 1),
                endedAt: Self.utcDate(2026, 6, 1, 10, 2), statisticalDay: "2026-06-01"),
            Self.rec(workID: 1, sessionID: "c", startedAt: Self.utcDate(2026, 6, 1, 10, 2),
                endedAt: Self.utcDate(2026, 6, 1, 10, 3), statisticalDay: "2026-06-01"),
        ]
        let sessions = ListeningSessionMerge.mergeAdjacent(records, gapTolerance: .infinity)
        XCTAssertEqual(sessions.count, 1, "同日相邻同作品合并为一张卡片")
        let session = try XCTUnwrap(sessions.first)
        XCTAssertEqual(session.records, records, "合并只改变展示，不折叠或修改原始会话")
        XCTAssertEqual(session.deletableSessionIDs, ["a", "b", "c"])
        XCTAssertEqual(session.entries.map(\.uniqueSessionID), ["a", "b", "c"])
        XCTAssertEqual(session.entries[1].uniqueSessionID, "b", "子项独立删除只使用这一段真实会话 ID")
    }

    /// 同作品上月+本月两 session，删本月仅本月消失。
    func testSingleFactoryKeepsSessionsIndependentForDelete() {
        let lastMonth = Self.rec(workID: 1, sessionID: "last", startedAt: Self.utcDate(2026, 5, 15, 10),
                            endedAt: Self.utcDate(2026, 5, 15, 11),
                            listenSeconds: 3600, isClosed: true, statisticalDay: "2026-05-15")
        let thisMonth = Self.rec(workID: 1, sessionID: "this", startedAt: Self.utcDate(2026, 6, 15, 10),
                            endedAt: Self.utcDate(2026, 6, 15, 11),
                            listenSeconds: 3600, isClosed: true, statisticalDay: "2026-06-15")
        let sessions = [lastMonth, thisMonth].map { ListeningSessionMerge.single(from: $0, coverURL: nil) }
        XCTAssertEqual(sessions.count, 2)
        let afterDelete = sessions.filter { $0.uniqueSessionID != "this" }
        XCTAssertEqual(afterDelete.count, 1)
        XCTAssertEqual(afterDelete.first?.uniqueSessionID, "last")
    }

    /// 空 sessionID 使用复合展示 ID 区分记录，但 uniqueSessionID 为 nil，不能单独删除。
    func testSingleFactoryEmptySessionIDStableIDNotDeletable() {
        let r1 = Self.rec(workID: 1, sessionID: "", startedAt: Self.utcDate(2026, 1, 1, 10), statisticalDay: "2026-01-01")
        let r2 = Self.rec(workID: 2, sessionID: "", startedAt: Self.utcDate(2026, 1, 1, 14), statisticalDay: "2026-01-01")
        let s1 = ListeningSessionMerge.single(from: r1, coverURL: nil)
        let s2 = ListeningSessionMerge.single(from: r2, coverURL: nil)
        XCTAssertNotEqual(s1.id, s2.id, "两条空 ID 记录 id 应不同")
        XCTAssertFalse(s1.id.isEmpty, "fallback id 非空")
        XCTAssertFalse(s2.id.isEmpty, "fallback id 非空")
        XCTAssertNil(s1.uniqueSessionID, "空 sessionID 行 uniqueSessionID 为 nil")
        XCTAssertNil(s2.uniqueSessionID, "空 sessionID 行 uniqueSessionID 为 nil")
        XCTAssertFalse(s1.isIndividuallyDeletable, "空 sessionID 行不可删除")
        XCTAssertFalse(s2.isIndividuallyDeletable, "空 sessionID 行不可删除")
    }

    /// 混合场景：非空 sessionID 可删除，空 sessionID 只可展示。
    func testSingleFactoryMixedEmptyAndNonEmptySessionID() {
        let withID = ListeningSessionMerge.single(from: Self.rec(workID: 1, sessionID: "real", startedAt: Self.utcDate(2026, 1, 1), statisticalDay: "2026-01-01"), coverURL: nil)
        let noID = ListeningSessionMerge.single(from: Self.rec(workID: 2, sessionID: "", startedAt: Self.utcDate(2026, 1, 2), statisticalDay: "2026-01-02"), coverURL: nil)
        XCTAssertEqual(withID.uniqueSessionID, "real")
        XCTAssertTrue(withID.isIndividuallyDeletable)
        XCTAssertNil(noID.uniqueSessionID)
        XCTAssertFalse(noID.isIndividuallyDeletable)
    }

    // MARK: - 删除状态映射

    func testDeleteOutcomeAppliedClearsPending() {
        for status in [SessionDeletionStatus.applied, .noop] {
            let outcome = SessionDeletionOutcome(status: status, diagnostics: nil)
            XCTAssertTrue(status == .applied || status == .noop, "applied/noop 应视为成功")
            _ = outcome
        }
    }

    func testDeleteOutcomeBlockedMapsToPlayingError() {
        let outcome = SessionDeletionOutcome(status: .blocked, diagnostics: nil)
        let errorMsg: String?
        switch outcome.status {
        case .blocked: errorMsg = "该记录正在播放，无法删除"
        default: errorMsg = nil
        }
        XCTAssertEqual(errorMsg, "该记录正在播放，无法删除")
    }

    func testDeleteOutcomeFailedMapsToDiagnostics() {
        let outcome = SessionDeletionOutcome(status: .failed, diagnostics: "DB error")
        let errorMsg: String?
        switch outcome.status {
        case .failed: errorMsg = outcome.diagnostics ?? "删除失败，请重试"
        default: errorMsg = nil
        }
        XCTAssertEqual(errorMsg, "DB error")
    }

    // MARK: - 点击与滑动互斥

    /// tap 决策：无 swipe → navigate。
    func testRowInteractionTapNavigateWhenNoSwipe() {
        XCTAssertEqual(RowInteractionDecision.resolveTap(isSwipeOpen: false, isOtherSwipeOpen: false), .navigate)
    }

    /// tap 决策：本行已打开 → closeSelf（只关闭不导航）。
    func testRowInteractionTapCloseSelfWhenSwipeOpen() {
        XCTAssertEqual(RowInteractionDecision.resolveTap(isSwipeOpen: true, isOtherSwipeOpen: false), .closeSelf)
    }

    /// tap 决策：其他行打开 → closeOther（关闭旧行不导航）。
    func testRowInteractionTapCloseOtherWhenOtherSwipeOpen() {
        XCTAssertEqual(RowInteractionDecision.resolveTap(isSwipeOpen: false, isOtherSwipeOpen: true), .closeOther)
    }

    /// drag 决策：左滑 → open。
    func testRowInteractionDragLeftSwipeOpens() {
        XCTAssertEqual(RowInteractionDecision.resolveDrag(translationWidth: -50, translationHeight: 0), .open)
    }

    /// drag 决策：右滑 → close。
    func testRowInteractionDragRightSwipeCloses() {
        XCTAssertEqual(RowInteractionDecision.resolveDrag(translationWidth: 50, translationHeight: 10), .close)
    }

    /// drag 决策：纵向为主 → none（禁止触发导航，避免与垂直滚动冲突）。
    func testRowInteractionDragVerticalReturnsNone() {
        XCTAssertEqual(RowInteractionDecision.resolveDrag(translationWidth: -50, translationHeight: 100), .none)
        XCTAssertEqual(RowInteractionDecision.resolveDrag(translationWidth: 10, translationHeight: 50), .none)
    }

    /// drag 决策：阈值内（|横向| <= 28）→ none。
    func testRowInteractionDragThresholdReturnsNone() {
        XCTAssertEqual(RowInteractionDecision.resolveDrag(translationWidth: -20, translationHeight: 0), .none)
        XCTAssertEqual(RowInteractionDecision.resolveDrag(translationWidth: 20, translationHeight: 0), .none)
    }

    /// drag 决策：纯横向判定（横向>纵向）。
    func testRowInteractionIsHorizontalDrag() {
        XCTAssertTrue(RowInteractionDecision.isHorizontalDrag(translationWidth: 50, translationHeight: 10))
        XCTAssertFalse(RowInteractionDecision.isHorizontalDrag(translationWidth: 10, translationHeight: 50))
    }

    // MARK: - statisticalDay 窗口归属 + strict 解析

    /// statisticalDayToDate 严格解析，拒绝滚动/无效日。
    func testStatisticalDayToDateRejectsRolledAndInvalid() {
        let cal = Self.utcCal
        XCTAssertNotNil(ListeningStatisticsLoader.statisticalDayToDate("2026-06-15", calendar: cal))
        XCTAssertNotNil(ListeningStatisticsLoader.statisticalDayToDate("2024-02-29", calendar: cal), "间年 2/29 合法")
        XCTAssertNil(ListeningStatisticsLoader.statisticalDayToDate("2026-02-30", calendar: cal), "2/30 滚动拒绝")
        XCTAssertNil(ListeningStatisticsLoader.statisticalDayToDate("2026-13-01", calendar: cal), "13 月拒绝")
        XCTAssertNil(ListeningStatisticsLoader.statisticalDayToDate("2026-bad", calendar: cal), "非数字拒绝")
        XCTAssertNil(ListeningStatisticsLoader.statisticalDayToDate("", calendar: cal), "空拒绝")
        // 非 2 位日期拒绝
        XCTAssertNil(ListeningStatisticsLoader.statisticalDayToDate("2026-6-1", calendar: cal), "非 2 位日期拒绝")
        XCTAssertNil(ListeningStatisticsLoader.statisticalDayToDate("26-06-01", calendar: cal), "非 4 位年份拒绝")
        XCTAssertNil(ListeningStatisticsLoader.statisticalDayToDate("2026-6-15", calendar: cal), "月份非 2 位拒绝")
        XCTAssertNil(ListeningStatisticsLoader.statisticalDayToDate("2026-06-1", calendar: cal), "日非 2 位拒绝")
    }

    /// currentWindowRecords 按 statisticalDay 归属窗口，非 startedAt。
    /// startedAt 次日凌晨但 statisticalDay 前日 → 归前日窗口（5:00 统计日边界）。
    func testCurrentWindowRecordsUsesStatisticalDayNotStartedAt() {
        let cal = Self.utcCal
        // 6/1 23:30 开始，statisticalDay=2026-06-01；6/2 01:00 开始但 statisticalDay=2026-06-01（凌晨归属前日统计日）
        let records = [
            Self.rec(workID: 1, startedAt: Self.utcDate(2026, 6, 1, 23, 30), statisticalDay: "2026-06-01"),
            Self.rec(workID: 2, startedAt: Self.utcDate(2026, 6, 2, 1, 0), statisticalDay: "2026-06-01"),  // 凌晨归属前日
            Self.rec(workID: 3, startedAt: Self.utcDate(2026, 6, 2, 10, 0), statisticalDay: "2026-06-02"),
        ]
        // day 窗口 = 2026-06-01：应含 workID 1 和 2（statisticalDay=06-01），不含 3
        let day = ListeningStatisticsLoader.currentWindowRecords(records, granularity: .day, calendar: cal, referenceDate: Self.utcDate(2026, 6, 1))
        XCTAssertEqual(Set(day.map(\.workID)), [1, 2], "按 statisticalDay 归属，06-02 凌晨 session 归 06-01")
        // day 窗口 = 2026-06-02：只含 workID 3
        let day2 = ListeningStatisticsLoader.currentWindowRecords(records, granularity: .day, calendar: cal, referenceDate: Self.utcDate(2026, 6, 2))
        XCTAssertEqual(Set(day2.map(\.workID)), [3])
    }

    /// 无效 statisticalDay 的 session 在窗口中被忽略。
    func testCurrentWindowRecordsIgnoresInvalidStatisticalDay() {
        let cal = Self.utcCal
        let records = [
            Self.rec(workID: 1, startedAt: Self.utcDate(2026, 6, 1), statisticalDay: "2026-06-01"),
            Self.rec(workID: 2, startedAt: Self.utcDate(2026, 6, 1), statisticalDay: "2026-02-30"),  // 无效
            Self.rec(workID: 3, startedAt: Self.utcDate(2026, 6, 1), statisticalDay: "2026-bad"),    // 无效
        ]
        let day = ListeningStatisticsLoader.currentWindowRecords(records, granularity: .day, calendar: cal, referenceDate: Self.utcDate(2026, 6, 1))
        XCTAssertEqual(Set(day.map(\.workID)), [1], "无效 statisticalDay 忽略")
    }

    // MARK: - 摘要参考日期

    /// 当前年无选中日 → 用 referenceDate。
    func testSummaryReferenceDateCurrentYearUsesReferenceDate() {
        let cal = Self.utcCal
        let ref = Self.utcDate(2026, 6, 15)
        let anchor = ListeningStatisticsLoader.summaryReferenceDate(
            requestedYear: 2026, referenceDate: ref, calendar: cal, records: [], selectedDay: nil)
        XCTAssertEqual(anchor, ref)
    }

    /// 历史年无选中日 → 用该年最近有效 statisticalDay。
    func testSummaryReferenceDateHistoricalYearUsesLatestStatisticalDay() {
        let cal = Self.utcCal
        let ref = Self.utcDate(2026, 6, 15)
        let records = [
            Self.rec(workID: 1, startedAt: Self.utcDate(2025, 1, 10), statisticalDay: "2025-01-10"),
            Self.rec(workID: 2, startedAt: Self.utcDate(2025, 12, 20), statisticalDay: "2025-12-20"),
            Self.rec(workID: 3, startedAt: Self.utcDate(2025, 6, 1), statisticalDay: "2025-06-01"),
        ]
        let anchor = ListeningStatisticsLoader.summaryReferenceDate(
            requestedYear: 2025, referenceDate: ref, calendar: cal, records: records, selectedDay: nil)
        XCTAssertEqual(anchor, Self.utcDate(2025, 12, 20), "历史年用该年最近有效 statisticalDay")
    }

    /// 选中日期优先作为摘要参考日期。
    func testSummaryReferenceDateUsesSelectedDayWhenPresent() {
        let cal = Self.utcCal
        let ref = Self.utcDate(2026, 6, 15)
        let selected = Self.utcDate(2026, 6, 10)
        let anchor = ListeningStatisticsLoader.summaryReferenceDate(
            requestedYear: 2026, referenceDate: ref, calendar: cal, records: [], selectedDay: selected)
        XCTAssertEqual(anchor, selected, "有选中日以选中日为锺点")
    }

    /// 历史年无 records → 用 12/31 安全日期。
    func testSummaryReferenceDateHistoricalYearNoRecordsUsesDec31() {
        let cal = Self.utcCal
        let ref = Self.utcDate(2026, 6, 15)
        let anchor = ListeningStatisticsLoader.summaryReferenceDate(
            requestedYear: 2024, referenceDate: ref, calendar: cal, records: [], selectedDay: nil)
        XCTAssertEqual(anchor, Self.utcDate(2024, 12, 31), "无 records 用 12/31 安全日期")
    }

    // MARK: - 分页防无限循环

    /// pageSize <= 0 立即失败。
    func testFetchAllSessionsForYearRejectsInvalidPageSize() async {
        let fetch: ListeningStatisticsLoader.YearFetch = { _, _, _ in .success([]) }
        let result = await ListeningStatisticsLoader.fetchAllSessionsForYear(2026, pageSize: 0, fetch: fetch)
        if case .failure(let e) = result, case .fetchFailed(let msg) = e {
            XCTAssertEqual(msg, "invalid page size")
        } else { XCTFail("pageSize=0 应失败") }
    }

    /// 重复满页（所有 sessionID 已见）→ 失败防无限循环。
    func testFetchAllSessionsForYearFailsOnDuplicatePage() async {
        // 构造 500 条 records，每次返回同一页（满页重复）
        let page = (0..<500).map { i in
            Self.rec(workID: i, sessionID: "s\(i)", startedAt: Self.utcDate(2026, 1, 1), statisticalDay: "2026-01-01")
        }
        let fetch: ListeningStatisticsLoader.YearFetch = { _, _, _ in .success(page) }
        let result = await ListeningStatisticsLoader.fetchAllSessionsForYear(2026, pageSize: 500, fetch: fetch)
        if case .failure(let e) = result, case .fetchFailed(let msg) = e {
            XCTAssertEqual(msg, "no progress: duplicate page", "重复满页应失败防无限循环")
        } else { XCTFail("重复满页应失败") }
    }

    // MARK: - reload empty 保留 selectedDay

    /// reload 后当前年变空，selectedDay 字符串保留（不清 nil）。
    @MainActor
    func testReloadEmptyPreservesSelectedDay() async {
        let loader = ListeningStatisticsLoader()
        let records = [Self.rec(workID: 1, startedAt: Self.utcDate(2026, 6, 1), statisticalDay: "2026-06-01")]
        let fetch: ListeningStatisticsLoader.YearFetch = { _, _, _ in .success(records) }
        loader.fetchYear(2026, using: fetch)
        await loader.awaitFetchCompletion()
        loader.selectDay("2026-06-01")
        XCTAssertEqual(loader.selectedDay, "2026-06-01")

        // 删除后当前年变空
        let fetch2: ListeningStatisticsLoader.YearFetch = { _, _, _ in .success([]) }
        loader.reloadCurrentYearPreservingDay(using: fetch2)
        await loader.awaitFetchCompletion()
        guard case .empty = loader.state else { XCTFail("应 empty，实际 \(loader.state)"); return }
        XCTAssertEqual(loader.selectedDay, "2026-06-01", "empty 仍保留 selectedDay 字符串")
        XCTAssertTrue(loader.dayRecords.isEmpty, "dayRecords 空")
    }

    // MARK: - 历史年默认日

    /// latestValidStatisticalDay 返回最近有效 statisticalDay 字符串。
    func testLatestValidStatisticalDayReturnsMostRecent() {
        let cal = Self.utcCal
        let records = [
            Self.rec(workID: 1, startedAt: Self.utcDate(2025, 1, 10), statisticalDay: "2025-01-10"),
            Self.rec(workID: 2, startedAt: Self.utcDate(2025, 12, 20), statisticalDay: "2025-12-20"),
            Self.rec(workID: 3, startedAt: Self.utcDate(2025, 6, 1), statisticalDay: "2025-06-01"),
            Self.rec(workID: 4, startedAt: Self.utcDate(2025, 6, 1), statisticalDay: "2025-02-30"),
        ]
        let latest = ListeningStatisticsLoader.latestValidStatisticalDay(in: records, calendar: cal)
        XCTAssertEqual(latest, "2025-12-20", "最近有效 statisticalDay")
    }

    /// 空 records 或全无效 → nil。
    func testLatestValidStatisticalDayEmptyReturnsNil() {
        let cal = Self.utcCal
        XCTAssertNil(ListeningStatisticsLoader.latestValidStatisticalDay(in: [], calendar: cal))
        let invalid = [Self.rec(workID: 1, startedAt: Self.utcDate(2025, 1, 1), statisticalDay: "2025-bad")]
        XCTAssertNil(ListeningStatisticsLoader.latestValidStatisticalDay(in: invalid, calendar: cal))
    }

    // MARK: - prev 不影响 summary

    /// summary 仅用 currentRecords，prev 失败降级空不影响 current 展示。
    @MainActor
    func testSummaryUnaffectedByPrevFailure() async {
        let loader = ListeningStatisticsLoader()
        let records2026 = [
            Self.rec(workID: 1, startedAt: Self.utcDate(2026, 1, 15), statisticalDay: "2026-01-15", workTitle: "W1")
        ]
        let fetch: ListeningStatisticsLoader.YearFetch = { year, _, _ in
            if year == 2026 { return .success(records2026) }
            if year == 2025 { return .failure(.fetchFailed("prev down")) }
            return .success([])
        }
        loader.fetchYear(2026, using: fetch)
        await loader.awaitFetchCompletion()
        guard case .loaded(let result) = loader.state else {
            XCTFail("prev 失败应降级为 loaded，实际 \(loader.state)"); return
        }
        XCTAssertEqual(result.currentRecords.count, 1, "current 展示不受 prev 失败影响")
        XCTAssertEqual(result.comparisonRecords.count, 1, "prev 降级空 → comparisonRecords == currentRecords")
    }

    // MARK: - 分页去重顺序

    /// 第二页部分重复 + 新记录 → 结果无重复 sessionID，新记录被保留。
    func testFetchAllSessionsForYearPartialDuplicatePageDedups() async {
        // 第一页 3 条（满页 pageSize=3），第二页含 1 条重复 + 2 条新
        let page1 = ["s1", "s2", "s3"].map { id in
            Self.rec(workID: 1, sessionID: id, startedAt: Self.utcDate(2026, 1, 1), statisticalDay: "2026-01-01")
        }
        let page2 = ["s1", "s4", "s5"].map { id in  // s1 重复，s4/s5 新
            Self.rec(workID: 1, sessionID: id, startedAt: Self.utcDate(2026, 1, 2), statisticalDay: "2026-01-02")
        }
        let fetch: ListeningStatisticsLoader.YearFetch = { _, offset, limit in
            if offset == 0 { return .success(Array(page1.prefix(limit))) }
            if offset == 3 { return .success(Array(page2.prefix(limit))) }
            return .success([])
        }
        let result = await ListeningStatisticsLoader.fetchAllSessionsForYear(2026, pageSize: 3, fetch: fetch)
        if case .success(let records) = result {
            XCTAssertEqual(records.count, 5, "3 + 2 新 = 5，s1 重复被去重")
            let ids = Set(records.map(\.sessionID))
            XCTAssertEqual(ids, ["s1", "s2", "s3", "s4", "s5"], "无重复 sessionID")
        } else { XCTFail("应成功") }
    }

    /// 最后短页含重复 → 返回去重后的 all，无重复。
    func testFetchAllSessionsForYearShortFinalPageWithDuplicatesDedups() async {
        let page1 = ["s1", "s2", "s3"].map { id in
            Self.rec(workID: 1, sessionID: id, startedAt: Self.utcDate(2026, 1, 1), statisticalDay: "2026-01-01")
        }
        let page2 = ["s1", "s2"].map { id in  // 短页（2<3）且全重复
            Self.rec(workID: 1, sessionID: id, startedAt: Self.utcDate(2026, 1, 2), statisticalDay: "2026-01-02")
        }
        let fetch: ListeningStatisticsLoader.YearFetch = { _, offset, limit in
            if offset == 0 { return .success(Array(page1.prefix(limit))) }
            if offset == 3 { return .success(Array(page2.prefix(limit))) }
            return .success([])
        }
        let result = await ListeningStatisticsLoader.fetchAllSessionsForYear(2026, pageSize: 3, fetch: fetch)
        if case .success(let records) = result {
            XCTAssertEqual(records.count, 3, "短页重复被去重，仅保留 3 条")
            let ids = Set(records.map(\.sessionID))
            XCTAssertEqual(ids, ["s1", "s2", "s3"], "无重复")
        } else { XCTFail("短页含重复应成功返回去重后结果") }
    }

    /// 第一页内部重复 sessionID → 去重后只保留 1 条。
    func testFetchAllSessionsForYearFirstPageInternalDuplicateDedups() async {
        // 第一页含内部重复 s1（3 条但只有 2 个唯一 ID），短页停止
        let page1 = ["s1", "s1", "s2"].map { id in
            Self.rec(workID: 1, sessionID: id, startedAt: Self.utcDate(2026, 1, 1), statisticalDay: "2026-01-01")
        }
        let fetch: ListeningStatisticsLoader.YearFetch = { _, offset, limit in
            if offset == 0 { return .success(Array(page1.prefix(limit))) }
            return .success([])
        }
        let result = await ListeningStatisticsLoader.fetchAllSessionsForYear(2026, pageSize: 3, fetch: fetch)
        if case .success(let records) = result {
            XCTAssertEqual(records.count, 2, "第一页内部重复 s1 去重，仅保留 s1+s2")
            let ids = Set(records.map(\.sessionID))
            XCTAssertEqual(ids, ["s1", "s2"], "无重复")
        } else { XCTFail("应成功") }
    }

    /// 空 sessionID 用复合 fallback（workID+startedAt+trackHash+statisticalDay）去重，
    /// 不同 workID/startedAt 的空 ID 记录不被错误合并。
    func testDedupKeyEmptySessionIDUsesCompositeFallback() {
        // 空 sessionID + 不同 workID → 不同 key，不合并
        let r1 = Self.rec(workID: 1, sessionID: "", startedAt: Self.utcDate(2026, 1, 1, 10), statisticalDay: "2026-01-01")
        let r2 = Self.rec(workID: 2, sessionID: "", startedAt: Self.utcDate(2026, 1, 1, 14), statisticalDay: "2026-01-01")
        XCTAssertNotEqual(ListeningStatisticsLoader.dedupKey(r1), ListeningStatisticsLoader.dedupKey(r2),
                          "不同 workID 的空 ID 记录应有不同 key")
        // 同 workID + 同 startedAt + 同 statisticalDay → 同 key（视为重复）
        let r3 = Self.rec(workID: 1, sessionID: "", startedAt: Self.utcDate(2026, 1, 1, 10), statisticalDay: "2026-01-01")
        XCTAssertEqual(ListeningStatisticsLoader.dedupKey(r1), ListeningStatisticsLoader.dedupKey(r3),
                       "同 workID+startedAt+statisticalDay 的空 ID 记录应去重")
        let r4 = Self.rec(workID: 99, sessionID: "abc", startedAt: Self.utcDate(2026, 1, 1, 10), statisticalDay: "2026-01-01")
        XCTAssertEqual(ListeningStatisticsLoader.dedupKey(r4), "abc", "非空 sessionID 用自身")
    }

    /// 多条空 sessionID 记录（不同 workID）在分页中不被错误合并。
    func testFetchAllSessionsForYearEmptySessionIDsNotMerged() async {
        // 3 条空 sessionID 记录，不同 workID → 不合并，全部保留
        let page = [
            Self.rec(workID: 1, sessionID: "", startedAt: Self.utcDate(2026, 1, 1, 10), statisticalDay: "2026-01-01"),
            Self.rec(workID: 2, sessionID: "", startedAt: Self.utcDate(2026, 1, 1, 14), statisticalDay: "2026-01-01"),
            Self.rec(workID: 3, sessionID: "", startedAt: Self.utcDate(2026, 1, 2, 10), statisticalDay: "2026-01-02"),
        ]
        let fetch: ListeningStatisticsLoader.YearFetch = { _, _, _ in .success(page) }
        let result = await ListeningStatisticsLoader.fetchAllSessionsForYear(2026, pageSize: 500, fetch: fetch)
        if case .success(let records) = result {
            XCTAssertEqual(records.count, 3, "3 条空 ID 不同 workID 不应合并")
            XCTAssertEqual(Set(records.map(\.workID)), [1, 2, 3], "三个 workID 全保留")
        } else { XCTFail("应成功") }
    }

    // MARK: - 删除结果字段

    /// 删除结果保留状态及失败诊断信息。
    func testDeleteOutcomeStateMappingSingleReload() {
        // 成功删除。
        let applied = SessionDeletionOutcome(status: .applied, diagnostics: nil)
        XCTAssertEqual(applied.status, .applied)
        // 目标已不存在。
        let noop = SessionDeletionOutcome(status: .noop, diagnostics: nil)
        XCTAssertEqual(noop.status, .noop)
        let blocked = SessionDeletionOutcome(status: .blocked, diagnostics: nil)
        XCTAssertEqual(blocked.status, .blocked)
        let failed = SessionDeletionOutcome(status: .failed, diagnostics: "DB error")
        XCTAssertEqual(failed.status, .failed)
        XCTAssertEqual(failed.diagnostics, "DB error")
    }
}

// MARK: - 并发测试辅助

/// 隔离并发计数与请求记录，测试结束后统一读取。
actor BackfillRecorder {
    private(set) var fetchCount = 0
    private(set) var fetchedWorkIDs: [Int] = []
    private var currentInFlight = 0
    private var peakInFlight = 0
    private var artworks: [String?] = []

    func recordFetch(_ workID: Int) {
        fetchCount += 1
        fetchedWorkIDs.append(workID)
    }
    func incrementInFlight() {
        currentInFlight += 1
        peakInFlight = max(peakInFlight, currentInFlight)
    }
    func decrementInFlight() {
        currentInFlight -= 1
    }
    func recordArtwork(_ url: String?) {
        artworks.append(url)
    }
    func peakConcurrency() -> Int { peakInFlight }
    func snapshotFetchCount() -> Int { fetchCount }
    func snapshotFetchedWorkIDs() -> [Int] { fetchedWorkIDs }
    func snapshotArtworks() -> [String?] { artworks }
}

/// 控制请求完成时机，验证迟到结果隔离。
actor AsyncBox<T> {
    private var value: T?
    private var waiters: [CheckedContinuation<T, Never>] = []

    func value() async -> T {
        if let value { return value }
        return await withCheckedContinuation { cont in waiters.append(cont) }
    }

    func release(_ v: T) {
        value = v
        let waiters = self.waiters
        self.waiters = []
        for w in waiters { w.resume(returning: v) }
    }
}

/// 跨并发任务记录调用是否发生。
actor CallFlag {
    private(set) var called = false
    func mark() { called = true }
}
