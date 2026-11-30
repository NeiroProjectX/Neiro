import XCTest
@testable import Neiro

@MainActor
final class BrowsingContextPreservationTests: XCTestCase {
    func testCalendarCompletedYearSurvivesTemporaryPresentation() async {
        let loader = CalendarSessionLoader()
        let date = Date(timeIntervalSince1970: 1_735_689_600)
        let record = ListeningSessionRecord(from: ListeningSession(
            sessionID: "context-test", workID: 1, trackHash: nil, trackTitle: "track",
            startedAt: date, listenSeconds: 120, isClosed: true,
            createdAt: date, updatedAt: date, statisticalDay: "2025-01-01"
        ))
        loader.fetch(year: 2025) { year in
            .success(year == 2025 ? [record] : [])
        }
        await loader.awaitFetchCompletion()
        let completed = loader.state
        guard case .loaded(let result) = completed else { return XCTFail("初次加载应完成") }
        XCTAssertEqual(result.year, 2025)

        loader.cancel(preservingCompletedState: true)

        XCTAssertEqual(loader.state, completed, "临时展示播放器不能清空当前年份和记录")
    }

    func testCalendarEmptyAndErrorRemainVisibleWhenCovered() {
        let loader = CalendarSessionLoader()
        loader.markEmpty(2024)
        loader.cancel(preservingCompletedState: true)
        XCTAssertEqual(loader.state, .empty(2024))
        loader.markError(.unavailable)
        loader.cancel(preservingCompletedState: true)
        XCTAssertEqual(loader.state, .error(.unavailable), "返回后保留可重试错误，不能伪装成功")
    }

    func testCalendarInterruptedRequestCanResumeSameYear() async {
        let loader = CalendarSessionLoader()
        loader.fetch(year: 2024) { _ in .success([]) }
        loader.cancel(preservingCompletedState: true)
        await loader.awaitFetchCompletion()
        XCTAssertEqual(loader.state, .idle, "中断加载必须恢复为可重试状态")

        loader.fetch(year: 2024) { _ in .success([]) }
        await loader.awaitFetchCompletion()
        XCTAssertEqual(loader.state, .empty(2024))
    }

    func testCalendarDataClearStillInvalidatesCompletedContext() async {
        let loader = CalendarSessionLoader()
        loader.markEmpty(2025)
        loader.cancel()
        XCTAssertEqual(loader.state, .idle, "数据清空仍使用彻底失效语义")
        loader.fetch(year: 2026) { _ in .success([]) }
        await loader.awaitFetchCompletion()
        XCTAssertEqual(loader.state, .empty(2026))
    }
}
