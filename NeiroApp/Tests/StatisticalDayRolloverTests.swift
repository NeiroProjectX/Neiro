import Foundation
import SwiftData
import XCTest
@testable import Neiro

/// 经过真实 Coordinator、SwiftData 事务和查询 DTO，验证跨日分配及历史/会话一致性。
final class StatisticalDayRolloverTests: XCTestCase {
    private struct Fixture {
        let store: PlaybackPersistenceStore
        let coordinator: PlaybackPersistenceCoordinator
        let calendar: Calendar
    }

    private func fixture(boundaryHour: Int = 0, timeZone: String = "UTC") throws -> Fixture {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: PlaybackCheckpoint.self, WorkPlaybackHistory.self, ListeningSession.self, PrivacyTombstone.self,
            configurations: configuration)
        let store = PlaybackPersistenceStore(container: container)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: timeZone))
        let coordinator = PlaybackPersistenceCoordinator(
            store: store,
            statisticsDayPolicy: StatisticsDayPolicy(calendar: calendar, dayBoundaryHour: boundaryHour))
        return Fixture(store: store, coordinator: coordinator, calendar: calendar)
    }

    private func date(_ value: String) -> Date {
        // 所有 fixture 都是下方明确给定的 ISO 8601 UTC 常量。
        ISO8601DateFormatter().date(from: value)!
    }

    private func snapshot(_ wallTime: String, uptime: Int64, playing: Bool = true) -> PlaybackPlayerSnapshot {
        PlaybackPlayerSnapshot(
            generation: 1, workID: 7, trackID: "7/audio", trackHash: "7/audio", trackTitle: "Fixture",
            isActuallyPlaying: playing, position: 30, duration: 1_000_000,
            monotonicUptimeMs: uptime, wallDate: date(wallTime), queueIndex: 0, queueCount: 1)
    }

    private func apply(_ event: PlaybackCoordinatorEvent, to fixture: Fixture,
                       file: StaticString = #filePath, line: UInt = #line) async {
        let result = await fixture.coordinator.apply(event)
        XCTAssertTrue(result.isAllStoresSuccessful, result.diagnostics ?? "事件未完整提交", file: file, line: line)
    }

    @discardableResult
    private func assertTotals(_ fixture: Fixture, expectedDays: [String: Double],
                              file: StaticString = #filePath, line: UInt = #line) async throws -> [ListeningSessionRecord] {
        let sessions = await fixture.store.fetchRecentSessions(limit: 100)
        let storedHistory = await fixture.store.fetchHistory(workID: 7)
        let history = try XCTUnwrap(storedHistory, file: file, line: line)
        let days = Dictionary(grouping: sessions, by: \.statisticalDay)
            .mapValues { $0.reduce(0.0) { $0 + $1.listenSeconds } }
        XCTAssertEqual(Set(days.keys), Set(expectedDays.keys), file: file, line: line)
        for (day, seconds) in expectedDays {
            let actual = try XCTUnwrap(days[day], file: file, line: line)
            XCTAssertEqual(actual, seconds, accuracy: 0.001, file: file, line: line)
        }
        let sessionTotal = sessions.reduce(0.0) { $0 + $1.listenSeconds }
        XCTAssertEqual(sessionTotal, history.totalListenSeconds, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(history.totalListenSeconds, expectedDays.values.reduce(0, +), accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(history.playCount, 1, "跨日切分不能增加播放次数", file: file, line: line)
        return sessions
    }

    func testContinuousPlaybackAcrossMidnightReconcilesSessionsAndHistory() async throws {
        let f = try fixture()
        await apply(.started(snapshot("2026-06-30T23:50:00Z", uptime: 1_000)), to: f)
        await apply(.tick(snapshot("2026-06-30T23:55:00Z", uptime: 301_000)), to: f)
        await apply(.tick(snapshot("2026-07-01T00:10:00Z", uptime: 1_201_000)), to: f)
        await apply(.stopped(snapshot("2026-07-01T00:20:00Z", uptime: 1_801_000)), to: f)
        let sessions = try await assertTotals(f, expectedDays: ["2026-06-30": 600, "2026-07-01": 1_200])
        XCTAssertEqual(sessions.count, 2)
        XCTAssertTrue(sessions.allSatisfy(\.isClosed))
        let previousDay = try XCTUnwrap(sessions.first { $0.statisticalDay == "2026-06-30" })
        let nextDay = try XCTUnwrap(sessions.first { $0.statisticalDay == "2026-07-01" })
        XCTAssertEqual(previousDay.endedAt, date("2026-07-01T00:00:00Z"))
        XCTAssertEqual(nextDay.startedAt, date("2026-07-01T00:00:00Z"))
    }

    func testYearBoundaryAndAdjacentWindowsDoNotDoubleCountNewYearsDay() async throws {
        let f = try fixture()
        await apply(.started(snapshot("2026-12-31T23:58:00Z", uptime: 0)), to: f)
        await apply(.tick(snapshot("2027-01-01T00:03:00Z", uptime: 300_000)), to: f)
        let sessions = try await assertTotals(f, expectedDays: ["2026-12-31": 120, "2027-01-01": 180])
        for granularity in [StatisticsGranularity.day, .month, .year] {
            let before = ListeningStatistics.summary(sessions, granularity: granularity, calendar: f.calendar,
                                                      referenceDate: date("2026-12-31T12:00:00Z"))
            let after = ListeningStatistics.summary(sessions, granularity: granularity, calendar: f.calendar,
                                                     referenceDate: date("2027-01-01T12:00:00Z"))
            let comparison = ListeningStatistics.compare(sessions, granularity: granularity, calendar: f.calendar,
                                                         referenceDate: date("2027-01-01T12:00:00Z"))
            XCTAssertEqual(before.durationSeconds, 120, accuracy: 0.001)
            XCTAssertEqual(after.durationSeconds, 180, accuracy: 0.001)
            XCTAssertEqual(before.durationSeconds + after.durationSeconds, 300, accuracy: 0.001)
            XCTAssertEqual(comparison.previous, before)
            XCTAssertEqual(comparison.current, after)
        }
    }

    func testConfiguredFourAndFiveHourBoundariesUseConfiguredStatisticalDay() async throws {
        for hour in [4, 5] {
            let f = try fixture(boundaryHour: hour)
            let before = String(format: "2026-07-07T%02d:55:00Z", hour - 1)
            let after = String(format: "2026-07-07T%02d:05:00Z", hour)
            let end = String(format: "2026-07-07T%02d:10:00Z", hour)
            let boundary = date(String(format: "2026-07-07T%02d:00:00Z", hour))
            await apply(.started(snapshot(before, uptime: 0)), to: f)
            await apply(.tick(snapshot(after, uptime: 600_000)), to: f)
            await apply(.tick(snapshot(end, uptime: 900_000)), to: f)
            let sessions = try await assertTotals(f, expectedDays: ["2026-07-06": 300, "2026-07-07": 600])
            let nextDay = try XCTUnwrap(sessions.first { $0.statisticalDay == "2026-07-07" })
            XCTAssertEqual(nextDay.startedAt, boundary)
        }
    }

    func testPauseAcrossMidnightAndResumeExcludeTheEntirePause() async throws {
        let f = try fixture()
        await apply(.started(snapshot("2026-06-30T23:50:00Z", uptime: 0)), to: f)
        // paused 快照携带暂停前实际在播状态，用于结算最后五分钟。
        await apply(.paused(snapshot("2026-06-30T23:55:00Z", uptime: 300_000)), to: f)
        // 生产 Play 使用 seekCommitted 重设 baseline；整个暂停间隔不结算。
        await apply(.seekCommitted(snapshot("2026-07-01T01:00:00Z", uptime: 4_200_000)), to: f)
        await apply(.tick(snapshot("2026-07-01T01:10:00Z", uptime: 4_800_000)), to: f)
        let sessions = try await assertTotals(f, expectedDays: ["2026-06-30": 300, "2026-07-01": 600])
        let resumed = try XCTUnwrap(sessions.first { $0.statisticalDay == "2026-07-01" })
        XCTAssertEqual(resumed.startedAt, date("2026-07-01T01:00:00Z"))
        XCTAssertEqual(sessions.count, 2, "暂停期间不应创建零时长中间会话")
    }

    func testSpringDSTDaySplitsAtCalendarMidnightAndPreservesMonotonicDuration() async throws {
        let f = try fixture(timeZone: "America/Los_Angeles")
        // 本地 3月7日23:50 PST → 3月9日00:10 PDT：中间统计日实际只有23小时。
        await apply(.started(snapshot("2026-03-08T07:50:00Z", uptime: 0)), to: f)
        await apply(.tick(snapshot("2026-03-09T07:10:00Z", uptime: 84_000_000)), to: f)
        let sessions = try await assertTotals(f, expectedDays: ["2026-03-07": 600, "2026-03-08": 82_800, "2026-03-09": 600])
        XCTAssertEqual(sessions.count, 3)
    }

    func testBatchRollsBackCloseAndHistoryWhenNewSessionValidationFails() async throws {
        let f = try fixture()
        let track = PlaybackTrackRef(workID: 7, trackHash: "7/audio", trackTitle: "Fixture", queueCount: 1)
        let start = date("2026-06-30T23:59:00Z")
        let seed = await f.store.applyCompound(.init(
            history: .delta(workID: 7, deltaSeconds: 40, deltaPlays: 1, track: track, revision: 1, at: start),
            session: .batch([
                .start(workID: 7, track: track, sessionID: "old", startedAt: start,
                       statisticalDay: "2026-06-30", initialTrackCount: 1, revision: 1),
                .tick(sessionID: "old", deltaSeconds: 40, revision: 2, at: start.addingTimeInterval(40))
            ])))
        XCTAssertTrue(seed.isFullySuccessful)

        func operation(newDay: String) -> CompoundPersistenceOperation {
            let boundary = start.addingTimeInterval(50)
            return .init(
                history: .delta(workID: 7, deltaSeconds: 10, deltaPlays: 0, track: track, revision: 2, at: boundary),
                session: .batch([
                    .tickAndClose(sessionID: "old", deltaSeconds: 10, tickRevision: 3, closeRevision: 4,
                                  endedAt: boundary, completed: nil),
                    .start(workID: 7, track: track, sessionID: "new", startedAt: boundary,
                           statisticalDay: newDay, initialTrackCount: 1, revision: 5)
                ]))
        }
        let failed = await f.store.applyCompound(operation(newDay: ""))
        XCTAssertEqual(failed.historyStatus, .failed)
        XCTAssertEqual(failed.sessionStatus, .failed)
        let persistedOld = await f.store.fetchSession(sessionID: "old")
        let old = try XCTUnwrap(persistedOld)
        let absentNew = await f.store.fetchSession(sessionID: "new")
        XCTAssertFalse(old.isClosed)
        XCTAssertNil(old.endedAt)
        XCTAssertEqual(old.revision, 2)
        XCTAssertEqual(old.listenSeconds, 40, accuracy: 0.001)
        XCTAssertNil(absentNew)
        try await assertTotals(f, expectedDays: ["2026-06-30": 40])

        // 使用相同 revisions 重试：失败事务不能推进任何 revision 门禁。
        let retried = await f.store.applyCompound(operation(newDay: "2026-06-30"))
        XCTAssertTrue(retried.isFullySuccessful, retried.diagnostics ?? "重试未提交")
        let savedOld = await f.store.fetchSession(sessionID: "old")
        let savedNew = await f.store.fetchSession(sessionID: "new")
        XCTAssertEqual(savedOld?.isClosed, true)
        XCTAssertNotNil(savedNew)
        try await assertTotals(f, expectedDays: ["2026-06-30": 50])
    }

    func testSkippedTickCannotCommitHistoryOrCloseInsideBatch() async throws {
        let f = try fixture()
        let track = PlaybackTrackRef(workID: 7, trackHash: "7/audio", trackTitle: "Fixture", queueCount: 1)
        let start = date("2026-06-30T12:00:00Z")
        let seed = await f.store.applyCompound(.init(
            history: .delta(workID: 7, deltaSeconds: 40, deltaPlays: 1, track: track, revision: 1, at: start),
            session: .batch([
                .start(workID: 7, track: track, sessionID: "old", startedAt: start,
                       statisticalDay: "2026-06-30", initialTrackCount: 1, revision: 1),
                .tick(sessionID: "old", deltaSeconds: 40, revision: 10, at: start.addingTimeInterval(40))
            ])))
        XCTAssertTrue(seed.isFullySuccessful)
        let failed = await f.store.applyCompound(.init(
            history: .delta(workID: 7, deltaSeconds: 10, deltaPlays: 0, track: track,
                            revision: 2, at: start.addingTimeInterval(50)),
            session: .batch([
                .tickAndClose(sessionID: "old", deltaSeconds: 10, tickRevision: 10, closeRevision: 11,
                              endedAt: start.addingTimeInterval(50), completed: nil)
            ])))
        XCTAssertEqual(failed.historyStatus, .failed)
        XCTAssertEqual(failed.sessionStatus, .failed)
        let old = await f.store.fetchSession(sessionID: "old")
        XCTAssertEqual(old?.isClosed, false)
        XCTAssertEqual(old?.revision, 10)
        try await assertTotals(f, expectedDays: ["2026-06-30": 40])
    }

    func testWallClockRollbackDoesNotCommitHalfAnIncrementAndLaterRetryRecoversIt() async throws {
        let f = try fixture()
        await apply(.started(snapshot("2026-07-07T12:00:00Z", uptime: 0)), to: f)
        await apply(.tick(snapshot("2026-07-07T12:01:00Z", uptime: 60_000)), to: f)
        let rollback = await f.coordinator.apply(.tick(snapshot("2026-07-07T11:01:00Z", uptime: 120_000)))
        XCTAssertFalse(rollback.isAllStoresSuccessful, "会话拒绝倒序墙钟时，历史不能单独提交")
        try await assertTotals(f, expectedDays: ["2026-07-07": 60])
        await apply(.tick(snapshot("2026-07-07T12:02:00Z", uptime: 180_000)), to: f)
        try await assertTotals(f, expectedDays: ["2026-07-07": 180])
    }
}
