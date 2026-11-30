import XCTest
@testable import Neiro

@MainActor
final class SleepTimerDraftTests: XCTestCase {
    func testExplicitCancelClearsTimedAndTrackEndDraftsBeforeReselecting() {
        let plans: [SleepTimerState] = [
            .countdown(deadline: Date().addingTimeInterval(600), finishCurrentTrack: true),
            .waitingForTrackEnd(trackID: "track", deadlineElapsed: false),
            .waitingForTrackEnd(trackID: "track", deadlineElapsed: true)
        ]
        for plan in plans {
            var draft = SleepTimerView.Draft(plan: plan)
            draft.cancel()
            XCTAssertEqual(draft.timedDraft.mode, .none)
            XCTAssertFalse(draft.selectsEndOfTrack)
            XCTAssertFalse(draft.selectsFinishCurrentTrack)
            draft.selectTime(.minutes(20))
            XCTAssertEqual(draft.timedDraft.mode, .minutes(20))
            XCTAssertTrue(draft.canConfirm)
        }
    }

    func testClockIgnoresHiddenPickerDateAndRollsAcrossMidnight() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 10, day: 6, hour: 23, minute: 50)))
        let selected = try XCTUnwrap(calendar.date(from: DateComponents(year: 2000, month: 1, day: 1, hour: 0, minute: 10)))
        let target = try XCTUnwrap(SleepTimerView.normalizedClockTarget(selected: selected, now: now, calendar: calendar))
        XCTAssertEqual(target.timeIntervalSince(now), 20 * 60, accuracy: 0.01)
        XCTAssertEqual(calendar.component(.day, from: target), 7)
    }

    func testClockKeepsWallClockHourAcrossDaylightSavingChange() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 22)))
        let selected = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 8)))
        let target = try XCTUnwrap(SleepTimerView.normalizedClockTarget(selected: selected, now: now, calendar: calendar))
        XCTAssertEqual(calendar.component(.day, from: target), 8)
        XCTAssertEqual(calendar.component(.hour, from: target), 8)
        XCTAssertEqual(target.timeIntervalSince(now), 9 * 3600, accuracy: 0.01)
    }

    /// 21:45:40 选 21:46 只差 20 秒，必须落在**今天**。
    /// 原来的 30 秒宽限会把它判成已过去而顺延到明天。
    func testClockTargetForTheNextMinuteStaysToday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 10, day: 6, hour: 21, minute: 45, second: 40)))
        let selected = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2000, month: 1, day: 1, hour: 21, minute: 46)))
        let target = try XCTUnwrap(SleepTimerView.normalizedClockTarget(
            selected: selected, now: now, calendar: calendar))
        XCTAssertEqual(calendar.component(.day, from: target), 6)
        XCTAssertEqual(calendar.component(.hour, from: target), 21)
        XCTAssertEqual(calendar.component(.minute, from: target), 46)
        XCTAssertEqual(target.timeIntervalSince(now), 20, accuracy: 0.01)
    }

    /// 选中当前这一分钟时按「本分钟结束」执行，同样不顺延到明天。
    func testClockTargetForTheCurrentMinuteEndsThisMinute() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 10, day: 6, hour: 21, minute: 45, second: 10)))
        let selected = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2000, month: 1, day: 1, hour: 21, minute: 45)))
        let target = try XCTUnwrap(SleepTimerView.normalizedClockTarget(
            selected: selected, now: now, calendar: calendar))
        XCTAssertEqual(calendar.component(.day, from: target), 6)
        XCTAssertEqual(target.timeIntervalSince(now), 50, accuracy: 0.01)
    }

    func testDeselectingTrackEndRestoresMinutesAndGrace() {
        var draft = SleepTimerView.Draft(plan: .inactive)
        draft.selectTime(.minutes(45))
        draft.toggleFinishCurrentTrack()

        draft.toggleEndOfTrack()
        XCTAssertTrue(draft.selectsEndOfTrack)
        XCTAssertFalse(draft.selectsFinishCurrentTrack)
        draft.toggleEndOfTrack()

        XCTAssertEqual(draft.timedDraft.mode, .minutes(45))
        XCTAssertTrue(draft.selectsFinishCurrentTrack)
    }

    func testGraceSelectionRestoresClockFromTrackEnd() {
        var draft = SleepTimerView.Draft(plan: .inactive)
        draft.selectTime(.clock)
        draft.toggleEndOfTrack()

        draft.toggleFinishCurrentTrack()

        XCTAssertFalse(draft.selectsEndOfTrack)
        XCTAssertEqual(draft.timedDraft.mode, .clock)
        XCTAssertTrue(draft.selectsFinishCurrentTrack)
        draft.toggleFinishCurrentTrack()
        XCTAssertFalse(draft.selectsFinishCurrentTrack)
        XCTAssertEqual(draft.timedDraft.mode, .clock)
    }

    func testDeselectingExistingIndependentTrackEndDoesNotCreateTimer() {
        var draft = SleepTimerView.Draft(plan: .waitingForTrackEnd(trackID: "track", deadlineElapsed: false))

        draft.toggleEndOfTrack()

        XCTAssertEqual(draft.timedDraft.mode, .none)
        XCTAssertFalse(draft.selectsEndOfTrack)
        XCTAssertFalse(draft.selectsFinishCurrentTrack)
        XCTAssertTrue(draft.canConfirm)
    }

    func testGraceWithoutTimeRequiresSelectionBeforeConfirmation() {
        var draft = SleepTimerView.Draft(plan: .waitingForTrackEnd(trackID: "track", deadlineElapsed: false))

        draft.toggleFinishCurrentTrack()

        XCTAssertEqual(draft.timedDraft.mode, .none)
        XCTAssertTrue(draft.selectsFinishCurrentTrack)
        XCTAssertFalse(draft.canConfirm)
        draft.selectTime(.minutes(20))
        XCTAssertTrue(draft.canConfirm)
        XCTAssertTrue(draft.selectsFinishCurrentTrack)
    }

    func testCancelingGraceWithoutTimeAllowsPlanCancellation() {
        var draft = SleepTimerView.Draft(plan: .waitingForTrackEnd(trackID: "track", deadlineElapsed: false))
        draft.toggleFinishCurrentTrack()

        draft.toggleFinishCurrentTrack()

        XCTAssertEqual(draft.timedDraft.mode, .none)
        XCTAssertTrue(draft.canConfirm)
        XCTAssertFalse(draft.selectsFinishCurrentTrack)
    }

    func testExistingDeadlineRemainsExistingAcrossModeToggles() {
        let deadline = Date(timeIntervalSince1970: 2_000_000_000)
        var draft = SleepTimerView.Draft(plan: .countdown(deadline: deadline, finishCurrentTrack: false))

        draft.toggleEndOfTrack()
        draft.toggleFinishCurrentTrack()

        XCTAssertEqual(draft.timedDraft.mode, .existing)
        XCTAssertTrue(draft.selectsFinishCurrentTrack)
    }

    func testElapsedDeadlineGraceIsNotIndependentTrackEnd() {
        let draft = SleepTimerView.Draft(plan: .waitingForTrackEnd(trackID: "track", deadlineElapsed: true))

        XCTAssertEqual(draft.timedDraft.mode, .existing)
        XCTAssertFalse(draft.selectsEndOfTrack)
        XCTAssertTrue(draft.selectsFinishCurrentTrack)
    }
}
