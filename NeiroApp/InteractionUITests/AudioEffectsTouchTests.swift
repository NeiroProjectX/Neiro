import XCTest

final class AudioEffectsTouchTests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor
    func testResetConfirmationIsInsideEffectsSheetAndPreservesPlaybackPreferences() throws {
        for appearance in ["light", "dark"] {
            let app = XCUIApplication()
            app.launchArguments = ["--audio-effects", "--reset-geometry", "--\(appearance)"]
            app.launch()
            defer { app.terminate() }

            let reset = app.buttons["还原音效设置"]
            XCTAssertTrue(reset.waitForExistence(timeout: 5))
            reset.tap()
            let confirmation = app.staticTexts["还原音效设置？"]
            XCTAssertTrue(confirmation.waitForExistence(timeout: 3))
            attachResetDiagnostics(app, name: "audio-effects-reset-\(appearance)")
            let dialog = app.alerts.containing(.staticText, identifier: "还原音效设置？").element
            let cancel = dialog.buttons["取消"]
            let restore = dialog.buttons["还原"]
            XCTAssertTrue(restore.isHittable, "确认框必须位于音效 sheet 内")
            XCTAssertEqual(cancel.frame.midY, restore.frame.midY, accuracy: 1)
            XCTAssertEqual(restore.frame.minX - cancel.frame.maxX, 12, accuracy: 1,
                           "确认与取消应使用CompactFormPanel的并排按钮布局")
            XCTAssertGreaterThanOrEqual(restore.frame.height, 44)

            cancel.tap()
            expectAbsent(confirmation)
            app.buttons["完成音效调节"].tap()
            expectLabel(app.staticTexts["fixture-gain"], "+6.0 dB")
            expectLabel(app.staticTexts["fixture-balance"], "偏右 35%")
            // 自定义模态视图也会映射为 AX Alert，元素分类无法证明使用了 UIAlertController。
            let report = try JSONDecoder().decode(ResetPanelReport.self,
                from: Data(app.staticTexts["fixture-reset-report"].label.utf8))
            XCTAssertEqual(report.systemAlerts, 0, "不能退回UIAlertController")
            XCTAssertEqual(report.insideSheet, 1, "原生CompactForm面板必须属于当前sheet")
            XCTAssertEqual(report.panelWidth, report.expectedWidth, accuracy: 1)
            XCTAssertGreaterThan(report.panelHeight, 100)
            XCTAssertGreaterThanOrEqual(report.panelX, report.sheetX)
            XCTAssertGreaterThanOrEqual(report.panelY, report.sheetY)
            XCTAssertLessThanOrEqual(report.panelX + report.panelWidth, report.sheetX + report.sheetWidth + 1)
            XCTAssertLessThanOrEqual(report.panelY + report.panelHeight, report.sheetY + report.sheetHeight + 1)

            app.buttons["打开音效"].tap()
            XCTAssertTrue(reset.waitForExistence(timeout: 3))
            reset.tap()
            XCTAssertTrue(confirmation.waitForExistence(timeout: 3))
            restore.tap()
            expectAbsent(confirmation)
            app.buttons["完成音效调节"].tap()
            expectLabel(app.staticTexts["fixture-gain"], "0 dB")
            expectLabel(app.staticTexts["fixture-balance"], "居中")
            expectLabel(app.staticTexts["fixture-speed"], "1.25x")
            expectLabel(app.staticTexts["fixture-enabled"], "音效开启")
        }
    }

    private struct ResetPanelReport: Decodable {
        let systemAlerts, insideSheet, expectedWidth: Double
        let panelX, panelY, panelWidth, panelHeight: Double
        let sheetX, sheetY, sheetWidth, sheetHeight: Double
    }

    @MainActor
    private func attachResetDiagnostics(_ app: XCUIApplication, name: String) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = name + "-accessibility"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
    }

    @MainActor
    func testGainThumbSnapsToZeroAndCanDragAwayAgain() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--audio-effects", "--slider-geometry"]
        app.launch()
        defer { app.terminate() }
        let slider = app.sliders["增益"]
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        for _ in 0..<4 where !slider.isHittable { app.scrollViews.firstMatch.swipeUp() }
        XCTAssertTrue(slider.isHittable)

        app.buttons["capture-gain-geometry"].tap()
        let geometry = app.staticTexts["gain-geometry"]
        let measured = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS '|'"), object: geometry)
        XCTAssertEqual(XCTWaiter.wait(for: [measured], timeout: 3), .completed)
        let points = geometry.label.split(separator: "|").compactMap { Double($0) }
        XCTAssertEqual(points.count, 3)
        guard points.count == 3 else { return }
        // 系统版本会改变拇指尺寸，触摸坐标必须来自运行时几何。
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: points[0], dy: points[1]))
        let zero = origin.withOffset(CGVector(dx: points[2], dy: points[1]))
        start.press(forDuration: 0.1, thenDragTo: zero.withOffset(CGVector(dx: 3, dy: 0)))
        expectValue(slider, "0 dB")
        zero.press(forDuration: 0.1, thenDragTo: zero.withOffset(CGVector(dx: 24, dy: 0)))
        let positive = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH '+'"), object: slider)
        XCTAssertEqual(XCTWaiter.wait(for: [positive], timeout: 3), .completed, "离开磁吸范围后必须继续跟随手指")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "audio-effects-real-gain-drag"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testPendingGainConfirmationOnlyAppearsOnBasicPage() {
        let app = XCUIApplication()
        app.launchArguments = ["--audio-effects"]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["基础调节"].waitForExistence(timeout: 5))
        for page in ["音量阈值", "场景效果", "均衡调节"] {
            app.buttons[page].tap()
            XCTAssertFalse(app.buttons["确认"].exists)
            XCTAssertFalse(app.staticTexts["应用音量提升"].exists)
        }
        app.buttons["基础调节"].tap()
        let confirm = app.buttons["确认"]
        for _ in 0..<4 where !confirm.isHittable { app.scrollViews.firstMatch.swipeUp() }
        XCTAssertTrue(confirm.isHittable)
        XCTAssertGreaterThanOrEqual(confirm.frame.height, 44, "可见底色缩小后仍需保留44点触摸区域")
        XCTAssertFalse(app.buttons["确认应用"].exists)
        confirm.tap()
        expectAbsent(confirm)
    }

    private func expectValue(_ element: XCUIElement, _ value: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 3), .completed, file: file, line: line)
    }

    private func expectAbsent(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 3), .completed, file: file, line: line)
    }

    private func expectLabel(_ element: XCUIElement, _ label: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 3), .completed, file: file, line: line)
    }
}
