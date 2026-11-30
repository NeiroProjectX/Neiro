import XCTest

final class VideoPreviewTouchTests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor
    func testWideVideoNativeFullscreenPreservesPlayback() throws {
        try verifyNativeFullscreen(rotatedPortrait: false)
    }

    @MainActor
    func testRotatedVideoNativeFullscreenPreservesPlayback() throws {
        try verifyNativeFullscreen(rotatedPortrait: true)
    }

    @MainActor
    private func verifyNativeFullscreen(rotatedPortrait: Bool) throws {
        let app = launch(rotatedPortrait: rotatedPortrait)
        defer { attach(app, name: rotatedPortrait ? "video-portrait-fullscreen" : "video-landscape-fullscreen"); app.terminate() }
        let before = try waitForReport(app, id: "video-runtime-report") {
            $0.phase == "inline" && $0.time > 0
        }
        XCTAssertFalse(app.buttons["video-preview-fullscreen"].exists)
        nativeFullscreenButton(app, exiting: false).tap()
        let fullscreen = try waitForReport(app, id: "video-runtime-report") {
            $0.phase == "fullscreen" && $0.time > before.time
        }
        XCTAssertEqual(fullscreen.itemID, before.itemID)
        XCTAssertEqual(fullscreen.error, "")

        nativeFullscreenButton(app, exiting: true).tap()
        let restored = try waitForReport(app, id: "video-runtime-report") {
            $0.phase == "inline"
        }
        XCTAssertEqual(restored.itemID, before.itemID)
        try closePreview(app)
    }

    @MainActor
    private func launch(rotatedPortrait: Bool) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["--video-preview", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        if rotatedPortrait { app.launchArguments.append("--video-portrait") }
        app.launch()
        let open = app.buttons["video-open"]
        XCTAssertTrue(open.waitForExistence(timeout: 10), app.debugDescription)
        open.tap()
        XCTAssertTrue(app.staticTexts["video-runtime-report"].waitForExistence(timeout: 5), app.debugDescription)
        return app
    }

    @MainActor
    private func nativeFullscreenButton(_ app: XCUIApplication, exiting: Bool) -> XCUIElement {
        let predicate = exiting
            ? NSPredicate(format: "label MATCHES[c] '.*(full ?screen|全屏).*|^(Done|Close|Minimize)$'")
            : NSPredicate(format: "label MATCHES[c] '.*(full ?screen|全屏).*'")
        let button = app.buttons.matching(predicate).firstMatch
        if !button.exists {
            // AVKit hides its controls during playback; a real video tap reveals them again.
            let video = app.otherElements.matching(NSPredicate(format: "label IN %@", ["Video", "视频"])).firstMatch
            XCTAssertTrue(video.waitForExistence(timeout: 5), app.debugDescription)
            XCTAssertTrue(video.isHittable, app.debugDescription)
            video.tap()
        }
        XCTAssertTrue(button.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(button.isHittable, app.debugDescription)
        return button
    }

    @MainActor
    private func closePreview(_ app: XCUIApplication) throws {
        app.buttons["video-preview-close"].tap()
        _ = try waitForReport(app, id: "video-root-report") { !$0.itemPresent }
    }

    @MainActor
    private func waitForReport(_ app: XCUIApplication, id: String,
                               condition: @escaping (Report) -> Bool) throws -> Report {
        let element = app.staticTexts[id]
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { object, _ in
            guard let element = object as? XCUIElement, element.exists,
                  let report = try? JSONDecoder().decode(Report.self, from: Data(element.label.utf8)) else { return false }
            return condition(report)
        }, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 8), .completed,
                       "实际 AVKit/窗口状态未达到预期：\(element.exists ? element.label : app.debugDescription)")
        return try JSONDecoder().decode(Report.self, from: Data(element.label.utf8))
    }

    @MainActor
    private func attach(_ app: XCUIApplication, name: String) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = name + "-accessibility"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
    }

    private struct Report: Decodable {
        let phase, itemID, error: String
        let time: Double
        let itemPresent: Bool
    }
}
