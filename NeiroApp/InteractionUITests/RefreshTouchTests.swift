import XCTest
import CoreGraphics

final class RefreshTouchTests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor
    func testPlainPageRealPullKeepsTitleStableAndAllowsSecondRefresh() throws {
        try verifyTwoRefreshes(mode: "plain", title: "普通刷新验证")
    }

    @MainActor
    func testPagedPageRealPullKeepsTitleStableAndAllowsSecondRefresh() throws {
        try verifyTwoRefreshes(mode: "paged", title: "分页刷新验证")
    }

    @MainActor
    func testSheetRealPullKeepsTitleStableAndAllowsSecondRefresh() throws {
        try verifyTwoRefreshes(mode: "sheet", title: "弹窗刷新验证")
    }

    @MainActor
    func testCancelledRequestEndsNativeRefreshAndAllowsRetry() throws {
        let app = launchFixture(mode: "plain")
        defer { app.terminate() }
        try pullToRefresh(app)
        expectCounts(app, "1|0|0|1|0")
        XCTAssertEqual(try readNativeState(app, refreshing: true)[2], 0)
        app.buttons["refresh-cancel"].tap()
        expectCounts(app, "1|0|1|0|0")
        XCTAssertEqual(try readNativeState(app, refreshing: false)[2], 0)
        try pullToRefresh(app)
        expectCounts(app, "2|0|1|1|0")
        app.buttons["refresh-finish"].tap()
        expectCounts(app, "2|1|1|0|0")
        XCTAssertEqual(try readNativeState(app, refreshing: false)[2], 0)
        attachScreenshot(app, name: "refresh-cancel-and-retry")
    }

    @MainActor
    func testActiveRefreshAllowsScrollingWithoutStartingAnotherRequest() throws {
        let app = launchFixture(mode: "plain")
        defer { app.terminate() }
        try pullToRefresh(app)
        expectCounts(app, "1|0|0|1|0")
        let active = try readNativeState(app, refreshing: true)
        drag(app, state: active, from: 0.24, to: 0.85)
        expectCounts(app, "1|0|0|1|0")
        let beforeScroll = try readNativeState(app, refreshing: true)
        drag(app, state: beforeScroll, from: 0.8, to: 0.3)
        let afterScroll = try readNativeState(app, refreshing: true)
        XCTAssertGreaterThan(afterScroll[3], beforeScroll[3] + 20, "刷新期间必须仍能实际滚动")
        XCTAssertEqual(afterScroll[2], 0)
        expectCounts(app, "1|0|0|1|0")
        app.buttons["refresh-finish"].tap()
        expectCounts(app, "1|1|0|0|0")
        _ = try readNativeState(app, refreshing: false)
        attachScreenshot(app, name: "refresh-active-scroll-without-reentry")
    }

    @MainActor
    private func verifyTwoRefreshes(mode: String, title: String) throws {
        let app = launchFixture(mode: mode)
        defer { app.terminate() }
        let heading = app.staticTexts[title].firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 5))
        let initialFrame = heading.frame
        XCTAssertEqual(try readNativeState(app, refreshing: false)[2], 0)
        for pass in 1...2 {
            try pullToRefresh(app)
            expectCounts(app, "\(pass)|\(pass - 1)|0|1|0")
            XCTAssertEqual(try readNativeState(app, refreshing: true)[2], 0)
            XCTAssertEqual(heading.frame.minY, initialFrame.minY, accuracy: 1)
            XCTAssertEqual(heading.frame.midX, initialFrame.midX, accuracy: 1)
            attachScreenshot(app, name: "refresh-\(mode)-active-\(pass)")
            app.buttons["refresh-finish"].tap()
            expectCounts(app, "\(pass)|\(pass)|0|0|0")
            XCTAssertEqual(try readNativeState(app, refreshing: false)[2], 0)
        }
        attachScreenshot(app, name: "refresh-\(mode)-finished")
    }

    @MainActor
    private func launchFixture(mode: String) -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.neiro.interaction-harness")
        app.launch()
        XCTAssertTrue(app.buttons["fixture-refresh"].waitForExistence(timeout: 5))
        app.buttons["fixture-refresh"].tap()
        XCTAssertTrue(app.buttons["refresh-mode-\(mode)"].waitForExistence(timeout: 5))
        app.buttons["refresh-mode-\(mode)"].tap()
        XCTAssertTrue(app.staticTexts["refresh-counts"].firstMatch.waitForExistence(timeout: 5))
        expectCounts(app, "0|0|0|0|0")
        return app
    }

    @MainActor
    private func pullToRefresh(_ app: XCUIApplication) throws {
        let state = try readNativeState(app, refreshing: false)
        drag(app, state: state, from: 0.24, to: 0.85)
    }

    @MainActor
    private func drag(_ app: XCUIApplication, state: [CGFloat], from: CGFloat, to: CGFloat) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: state[4] + state[6] * 0.5, dy: state[5] + state[7] * from))
        let end = origin.withOffset(CGVector(dx: state[4] + state[6] * 0.5, dy: state[5] + state[7] * to))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    @MainActor
    private func readNativeState(_ app: XCUIApplication, refreshing: Bool) throws -> [CGFloat] {
        let label = app.staticTexts["refresh-native-state"].firstMatch
        var values: [CGFloat] = []
        for _ in 0..<4 {
            let previous = label.label
            app.buttons["refresh-capture"].tap()
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", previous), object: label)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 3), .completed)
            values = label.label.split(separator: "|").compactMap { Double($0).map { CGFloat($0) } }
            if values.count == 8, values[1] == (refreshing ? 1 : 0) { return values }
        }
        XCTFail("Native refresh state did not settle: \(label.label)")
        throw RefreshProbeError.invalidState(label.label)
    }

    private func expectCounts(_ app: XCUIApplication, _ expected: String) {
        let label = app.staticTexts["refresh-counts"].firstMatch
        let matched = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", expected), object: label)
        XCTAssertEqual(XCTWaiter.wait(for: [matched], timeout: 5), .completed, label.label)
    }

    @MainActor
    private func attachScreenshot(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private enum RefreshProbeError: Error { case invalidState(String) }
}
