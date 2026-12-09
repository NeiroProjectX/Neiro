import XCTest
import CoreGraphics

final class WorkMenuTouchTests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor
    func testDragStartingInsideProductionCardThenTapAndLongPressRemainResponsive() {
        for appearance in ["light", "dark"] {
            let app = launchFixture(appearance: appearance)
            defer { app.terminate() }
            let card = app.buttons["work-card-101"]
            XCTAssertTrue(card.waitForExistence(timeout: 5))
            let initialY = card.frame.minY
            // 从真实卡片封面内部起拖；网格中线可能落在两列间隙，无法覆盖手势竞争。
            let start = card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -140)))
            XCTAssertLessThan(card.frame.minY, initialY - 30)
            expectLabel(app.staticTexts["open-count"], "打开次数：0")
            XCTAssertFalse(app.buttons["复制标题"].firstMatch.exists)
            app.scrollViews["fixture-grid"].swipeDown()
            card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).press(forDuration: 0.1)
            XCTAssertTrue(app.staticTexts["fixture-detail"].waitForExistence(timeout: 3))
            app.buttons["fixture-detail-back"].tap()
            expectLabel(app.staticTexts["open-count"], "打开次数：1")
            card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).press(forDuration: 0.7)
            let menu = app.buttons["复制标题"].firstMatch
            XCTAssertTrue(menu.waitForExistence(timeout: 3))
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.12)).tap()
            expectAbsent(menu)
            expectLabel(app.staticTexts["open-count"], "打开次数：1")
            card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).press(forDuration: 0.2)
            XCTAssertTrue(app.staticTexts["fixture-detail"].waitForExistence(timeout: 3))
            app.buttons["fixture-detail-back"].tap()
            expectLabel(app.staticTexts["open-count"], "打开次数：2")
            expectLabel(app.staticTexts["action-count"], "动作次数：0")
            attachScreenshot(app, name: "production-card-touch-recovery-\(appearance)")
        }
    }

    @MainActor
    func testInitialShortTapEntersDetailWithoutFirstOpeningMenu() {
        let app = launchFixture()
        defer { app.terminate() }
        let card = app.buttons["work-card-101"]
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        card.tap()
        XCTAssertTrue(app.staticTexts["fixture-detail"].waitForExistence(timeout: 3))
        expectLabel(app.staticTexts["fixture-detail"], "作品详情 101")
        app.buttons["fixture-detail-back"].tap()
        expectLabel(app.staticTexts["open-count"], "打开次数：1")
        expectLabel(app.staticTexts["action-count"], "动作次数：0")
    }

    @MainActor
    func testRealLongPressOpensMenuWithoutTapAndShortTapOpensExactlyOnce() {
        let app = launchFixture(appearance: "dark")
        defer { app.terminate() }
        let card = app.buttons["work-card-101"]
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        card.press(forDuration: 0.7)
        let menu = app.buttons["复制标题"].firstMatch
        let shown = menu.waitForExistence(timeout: 3)
        attachScreenshot(app, name: "work-card-real-long-press")
        XCTAssertTrue(shown, "真实长按必须通过触摸入口显示作品菜单")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.12)).tap()
        expectAbsent(menu)
        expectLabel(app.staticTexts["open-count"], "打开次数：0")
        card.tap()
        XCTAssertTrue(app.staticTexts["fixture-detail"].waitForExistence(timeout: 3))
        expectLabel(app.staticTexts["fixture-detail"], "作品详情 101")
        app.buttons["fixture-detail-back"].tap()
        expectLabel(app.staticTexts["open-count"], "打开次数：1")
        attachScreenshot(app, name: "work-card-single-tap")
        tapMenuAction(app, identifier: "work-card-101", action: "复制标题")
        expectLabel(app.staticTexts["action-count"], "动作次数：1")
        expectLabel(app.staticTexts["open-count"], "打开次数：1")
    }

    @MainActor
    func testWorkMenuOpensExistingFloatingPanelAndCardWorksAfterClosingIt() {
        let app = launchFixture()
        defer { app.terminate() }
        tapMenuAction(app, identifier: "work-card-101", action: "标记进度")
        XCTAssertTrue(app.staticTexts["需要登录"].waitForExistence(timeout: 3))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.8)).tap()
        expectAbsent(app.staticTexts["需要登录"])
        expectLabel(app.staticTexts["action-count"], "动作次数：1")
        expectLabel(app.staticTexts["open-count"], "打开次数：0")
        app.buttons["work-card-101"].tap()
        XCTAssertTrue(app.staticTexts["fixture-detail"].waitForExistence(timeout: 3))
        app.buttons["fixture-detail-back"].tap()
        expectLabel(app.staticTexts["open-count"], "打开次数：1")
        attachScreenshot(app, name: "work-menu-panel-dismiss-and-navigation")
    }

    @MainActor
    func testRealVerticalListDragDoesNotActivateCard() {
        let app = launchFixture()
        defer { app.terminate() }
        let card = app.buttons["work-card-101"]
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        let originalY = card.frame.minY
        let grid = app.scrollViews["fixture-grid"]
        let start = grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        let end = grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        start.press(forDuration: 0.05, thenDragTo: end)
        XCTAssertLessThan(card.frame.minY, originalY - 30, "必须实际滚动，而非只验证没有弹菜单")
        expectLabel(app.staticTexts["open-count"], "打开次数：0")
        XCTAssertFalse(app.buttons["复制标题"].firstMatch.waitForExistence(timeout: 0.8))
        attachScreenshot(app, name: "work-card-vertical-scroll")
    }

    @MainActor
    func testRealMetadataDragScrollsHorizontallyWithoutActivatingCard() throws {
        let app = launchFixture()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["work-card-101"].waitForExistence(timeout: 5))
        let before = try metadataGeometry(app)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: before[0] + before[2] * 0.85, dy: before[1] + before[3] * 0.5))
        let end = origin.withOffset(CGVector(dx: before[0] + before[2] * 0.15, dy: before[1] + before[3] * 0.5))
        start.press(forDuration: 0.05, thenDragTo: end)
        let after = try metadataGeometry(app)
        XCTAssertGreaterThan(after[4], before[4] + 20, "必须实际移动生产元数据 UIScrollView")
        expectLabel(app.staticTexts["open-count"], "打开次数：0")
        XCTAssertFalse(app.buttons["复制标题"].firstMatch.waitForExistence(timeout: 0.8))
        attachScreenshot(app, name: "work-card-metadata-scroll")
    }

    @MainActor
    func testDisabledCardIgnoresRealLongPressAndTap() {
        let app = launchFixture()
        defer { app.terminate() }
        let card = app.buttons["work-card-102"]
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        let point = card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        point.press(forDuration: 0.7)
        XCTAssertFalse(app.buttons["复制标题"].firstMatch.waitForExistence(timeout: 0.8))
        point.tap()
        expectLabel(app.staticTexts["open-count"], "打开次数：0")
        expectLabel(app.staticTexts["action-count"], "动作次数：0")
        attachScreenshot(app, name: "work-card-disabled")
    }

    @MainActor
    func testDisabledWorkMenuActionCannotExecute() {
        let app = launchFixture()
        defer { app.terminate() }
        let card = app.buttons["work-card-103"]
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        card.press(forDuration: 0.7)
        let favourite = app.buttons["收藏作品"].firstMatch
        XCTAssertTrue(favourite.waitForExistence(timeout: 3))
        XCTAssertFalse(favourite.isEnabled)
        favourite.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.12)).tap()
        expectAbsent(favourite)
        expectLabel(app.staticTexts["action-count"], "动作次数：0")
        expectLabel(app.staticTexts["open-count"], "打开次数：0")
    }

    @MainActor
    func testRealFileRowLongPressAndTapRemainExclusive() {
        let app = launchFixture(appearance: "dark")
        defer { app.terminate() }
        app.buttons["fixture-files"].tap()
        let expectedFilename = app.staticTexts["fixture-file-expected"].label
        XCTAssertTrue(expectedFilename.hasPrefix("fixture-note-"))
        assertSimpleSource(app, identifier: "file-node-fixture-note", action: "复制文件名",
                           expectedPreview: expectedFilename, screenshot: "file-real-long-press-dark")
        tapMenuAction(app, identifier: "file-node-fixture-note", action: "复制文件名")
        app.buttons["capture-clipboard"].tap()
        expectLabel(app.staticTexts["clipboard-value"], expectedFilename)
        expectLabel(app.staticTexts["open-count"], "打开次数：1")
    }

    @MainActor
    func testRealTagLongPressAndTapRemainExclusive() {
        let app = launchFixture(appearance: "dark")
        defer { app.terminate() }
        app.buttons["fixture-tags"].tap()
        assertSimpleSource(app, identifier: "fixture-tag-source", action: "屏蔽标签",
                           expectedPreview: "交互测试标签", screenshot: "tag-real-long-press-dark")
        assertBlockAction(app, identifier: "fixture-tag-source", action: "屏蔽标签", rule: "tag|9001|交互测试标签")
    }

    @MainActor
    func testRealCircleLongPressAndTapRemainExclusiveAndUpdatesBlocklist() {
        let app = launchFixture()
        defer { app.terminate() }
        app.buttons["fixture-circles"].tap()
        assertSimpleSource(app, identifier: "fixture-circle-source", action: "屏蔽社团",
                           expectedPreview: "交互测试社团", screenshot: "circle-real-long-press-light")
        assertBlockAction(app, identifier: "fixture-circle-source", action: "屏蔽社团", rule: "circle|9002|交互测试社团")
    }

    @MainActor
    func testRealVoiceActorLongPressAndTapRemainExclusiveAndUpdatesBlocklist() {
        let app = launchFixture()
        defer { app.terminate() }
        app.buttons["fixture-voice-actors"].tap()
        assertSimpleSource(app, identifier: "fixture-voice-actor-source", action: "屏蔽声优",
                           expectedPreview: "交互测试声优", screenshot: "voice-actor-real-long-press-light")
        assertBlockAction(app, identifier: "fixture-voice-actor-source", action: "屏蔽声优", rule: "voiceActor|fixture-voice-actor|交互测试声优")
    }

    @MainActor
    func testProductionTitleMenuShowsFullTitleAndBothCopyActionsInDarkMode() {
        let app = launchFixture(appearance: "dark")
        defer { app.terminate() }
        app.buttons["fixture-titles"].tap()
        let expectedTitle = app.staticTexts["fixture-title-expected"].label
        let expectedRJ = app.staticTexts["fixture-rj-expected"].label
        let source = app.descendants(matching: .any)["fixture-title-source"].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 3))
        source.press(forDuration: 0.7)

        let preview = app.staticTexts["neiro-menu-name-preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 3), "A copy menu without the operated title is incomplete.")
        expectLabel(preview, expectedTitle)
        let copyTitle = app.buttons["复制标题"].firstMatch
        let copyRJ = app.buttons["复制 RJ 号"].firstMatch
        XCTAssertTrue(copyTitle.waitForExistence(timeout: 3))
        XCTAssertTrue(copyRJ.exists)
        XCTAssertGreaterThanOrEqual(copyTitle.frame.height, 44 - 0.5)
        XCTAssertGreaterThanOrEqual(copyRJ.frame.height, 44 - 0.5)
        XCTAssertEqual(copyTitle.frame.maxY, copyRJ.frame.minY, accuracy: 1,
                       "Two copy actions must form one continuous group.")
        attachScreenshot(app, name: "production-title-full-preview-dark")

        app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.12)).tap()
        expectAbsent(preview)
        source.tap()
        XCTAssertFalse(preview.exists, "A short tap must not turn into a long-press menu after cancellation.")
        expectLabel(app.staticTexts["open-count"], "打开次数：0")
        tapMenuAction(app, identifier: "fixture-title-source", action: "复制标题")
        app.buttons["capture-clipboard"].tap()
        expectLabel(app.staticTexts["clipboard-value"], expectedTitle)
        tapMenuAction(app, identifier: "fixture-title-source", action: "复制 RJ 号")
        app.buttons["capture-clipboard"].tap()
        expectLabel(app.staticTexts["clipboard-value"], expectedRJ)
    }

    @MainActor
    private func launchFixture(appearance: String = "light") -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.neiro.interaction-harness")
        app.launchArguments = ["--\(appearance)"]
        app.launch()
        XCTAssertTrue(app.staticTexts["open-count"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["fixture-artwork-ready"].waitForExistence(timeout: 5))
        return app
    }

    @MainActor
    private func metadataGeometry(_ app: XCUIApplication) throws -> [CGFloat] {
        let label = app.staticTexts["metadata-geometry"]
        let previous = label.label
        app.buttons["capture-metadata"].tap()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@ AND label CONTAINS '|'", previous), object: label)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 3), .completed)
        let values = label.label.split(separator: "|").compactMap { Double($0).map { CGFloat($0) } }
        XCTAssertEqual(values.count, 6, label.label)
        return try XCTUnwrap(values.count == 6 ? Array(values.suffix(5)) : nil, label.label)
    }

    @MainActor
    private func assertSimpleSource(_ app: XCUIApplication, identifier: String, action: String,
                                    expectedPreview: String, screenshot: String) {
        let source = app.descendants(matching: .any)[identifier].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        source.press(forDuration: 0.7)
        let option = app.buttons[action].firstMatch
        let shown = option.waitForExistence(timeout: 3)
        attachScreenshot(app, name: screenshot)
        XCTAssertTrue(shown, "实际生产源长按后应出现对应动作")
        let preview = app.staticTexts["neiro-menu-name-preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 3), "A block or file action must retain the full operated name.")
        expectLabel(preview, expectedPreview)
        XCTAssertTrue(app.frame.insetBy(dx: -0.5, dy: -0.5).contains(preview.frame))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.12)).tap()
        expectAbsent(option)
        expectLabel(app.staticTexts["open-count"], "打开次数：0")
        source.tap()
        expectLabel(app.staticTexts["open-count"], "打开次数：1")
    }

    @MainActor
    private func tapMenuAction(_ app: XCUIApplication, identifier: String, action: String) {
        let source = app.descendants(matching: .any)[identifier].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        source.press(forDuration: 0.7)
        let option = app.buttons[action].firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 3))
        option.tap()
        expectAbsent(option)
    }

    @MainActor
    private func assertBlockAction(_ app: XCUIApplication, identifier: String, action: String, rule: String) {
        expectLabel(app.staticTexts["blocklist-count"], "屏蔽规则：0")
        tapMenuAction(app, identifier: identifier, action: action)
        expectLabel(app.staticTexts["blocklist-count"], "屏蔽规则：1")
        expectLabel(app.staticTexts["blocklist-rules"], rule)
        expectLabel(app.staticTexts["open-count"], "打开次数：1")
        attachScreenshot(app, name: "\(identifier)-blocked")
    }

    private func expectLabel(_ element: XCUIElement, _ label: String) {
        let matched = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [matched], timeout: 3), .completed)
    }

    private func expectAbsent(_ element: XCUIElement) {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 3), .completed)
    }

    @MainActor
    private func attachScreenshot(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
