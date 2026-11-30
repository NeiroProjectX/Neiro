import XCTest

final class SubtitleLibraryTouchTests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor
    func testWorkFolderManagementDeletesOnlyThatWorksFiles() {
        let app = launch()
        defer { app.terminate() }
        expectLabel(app.staticTexts["subtitle-ui.library-state"], "works=2;entries=4;assets=4")
        let management = app.buttons["subtitles.manage-files"]
        XCTAssertTrue(management.waitForExistence(timeout: 5))
        management.tap()
        let folders = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND NOT (identifier BEGINSWITH %@)",
            "subtitles.work.", "subtitles.work.match."))
        XCTAssertTrue(folders.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(folders.count, 2, "管理入口必须先按作品收纳，不能直接平铺全库字幕。")
        let longWork = folders.matching(NSPredicate(format: "label CONTAINS %@", "合成作品甲")).firstMatch
        XCTAssertTrue(longWork.exists)
        XCTAssertLessThanOrEqual(longWork.frame.maxX, app.frame.maxX + 1)
        attach(app, name: "work-folders")
        longWork.tap()

        let manage = app.buttons["subtitles.files.manage"]
        XCTAssertTrue(manage.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["清空"].exists)
        manage.tap()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "subtitles.file.select."))
        XCTAssertEqual(rows.count, 2)
        app.buttons["subtitles.files.select-all"].tap()
        for row in rows.allElementsBoundByIndex {
            XCTAssertEqual(row.value as? String, "已选择")
        }
        attach(app, name: "managed-selection")
        app.buttons["subtitles.files.delete-selected"].tap()
        confirmDeletion(app, title: "删除字幕")
        expectLabel(app.staticTexts["subtitle-ui.library-state"], "works=1;entries=2;assets=2")
        attach(app, name: "scoped-deletion")
    }

    @MainActor
    func testReaderSwitchesBodyRawAndCompactEncodingMenu() {
        let app = launch("--subtitle-reader")
        defer { app.terminate() }
        let body = app.buttons["subtitles.mode.body"]
        let raw = app.buttons["subtitles.mode.raw"]
        XCTAssertTrue(body.waitForExistence(timeout: 5))
        let text = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "合成字幕第一行")).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        XCTAssertFalse(text.label.contains("-->"))
        let title = app.staticTexts["subtitles.file.title"]
        XCTAssertTrue(title.exists)
        XCTAssertGreaterThanOrEqual(title.frame.minX, app.frame.minX)
        XCTAssertLessThanOrEqual(title.frame.maxX, app.frame.maxX + 1)
        raw.tap()
        expectText(text, contains: "00:00:01,000 --> 00:00:03,000")
        body.tap()
        let encoding = app.descendants(matching: .any).matching(identifier: "subtitles.encoding").firstMatch
        XCTAssertTrue(encoding.isHittable)
        encoding.tap()
        let utf8 = app.buttons["UTF-8"].firstMatch
        XCTAssertTrue(utf8.waitForExistence(timeout: 3))
        attach(app, name: "compact-encoding-menu")
        utf8.tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: utf8)], timeout: 3), .completed)
        XCTAssertTrue(body.isHittable)
        attach(app, name: "reader-body")
    }

    @MainActor
    func testLongDiagnosticsPreviewCanDismissWithSheetDrag() {
        let app = launch("--subtitle-preview")
        defer { app.terminate() }
        let open = app.buttons["subtitle-ui.open-preview"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.tap()
        let preview = app.otherElements["subtitle-ui.preview-content"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        let diagnostics = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "解析提示")).firstMatch
        XCTAssertTrue(diagnostics.waitForExistence(timeout: 8), "合成长诊断必须确实解析完成。")
        diagnostics.tap()
        XCTAssertFalse(app.buttons["file-preview.close"].exists)
        attach(app, name: "long-diagnostics-preview")
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: preview.frame.midX, dy: max(app.frame.minY + 4, preview.frame.minY - 10)))
        let end = origin.withOffset(CGVector(dx: preview.frame.midX, dy: app.frame.maxY - 12))
        start.press(forDuration: 0.1, thenDragTo: end)
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: open)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed,
                       "诊断再多也必须能从系统拖动条关闭预览。")
        open.tap()
        XCTAssertTrue(preview.waitForExistence(timeout: 4), "关闭后仍可再次打开，不能留下卡死的呈现状态。")
    }

    @MainActor
    func testVerticalFileDragScrollsWithoutOpeningAReader() {
        let app = launch("--subtitle-scrolling")
        defer { app.terminate() }
        openPrimaryWorkFiles(app)
        let row = fileRow(app, name: "4-合成字幕0.lrc")
        XCTAssertTrue(row.isHittable)
        let before = row.frame
        let start = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: before.midX, dy: before.midY))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 8, dy: -180)))
        XCTAssertTrue(app.buttons["subtitles.files.manage"].isHittable)
        XCTAssertFalse(app.staticTexts["subtitles.file.title"].exists, "竖拖文件卡片不能触发字幕阅读导航。")
        XCTAssertTrue(row.exists)
        XCTAssertLessThan(row.frame.midY, before.midY - 40, "必须实际滚动文件列表，吞掉拖动事件不能通过。")
        attach(app, name: "vertical-file-scroll")
    }

    @MainActor
    func testFileSwipeDeleteAndCollapseDoNotNavigate() {
        let app = launch("--subtitle-scrolling")
        defer { app.terminate() }
        openPrimaryWorkFiles(app)
        let row = fileRow(app, name: "2-合成字幕0.lrc")
        let fileID = String(row.identifier.dropFirst("subtitle.swipe.".count))
        let card = app.descendants(matching: .any).matching(identifier: "subtitles.file.\(fileID)").firstMatch
        XCTAssertTrue(card.exists)
        let restingFrame = card.frame
        let delete = deleteButton(app, for: row)
        row.swipeLeft()
        XCTAssertLessThan(card.frame.maxX, restingFrame.maxX - 20, "左滑必须真正移开文件卡片。")
        XCTAssertTrue(delete.isHittable)
        attach(app, name: "file-swipe-delete")
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: restingFrame.midX - 30, dy: restingFrame.midY)).tap()
        let returnedToRest = XCTNSPredicateExpectation(
            predicate: NSPredicate { object, _ in
                guard let element = object as? XCUIElement else { return false }
                return abs(element.frame.maxX - restingFrame.maxX) <= 2
            }, object: card)
        XCTAssertEqual(XCTWaiter.wait(for: [returnedToRest], timeout: 2), .completed,
                       "轻点应让文件卡片回到收拢位置。")
        XCTAssertTrue(app.buttons["subtitles.files.manage"].isHittable)
        XCTAssertFalse(app.staticTexts["subtitles.file.title"].exists, "展开时轻点卡片只应收拢删除操作。")

        row.swipeLeft()
        XCTAssertLessThan(card.frame.maxX, restingFrame.maxX - 20)
        XCTAssertTrue(delete.isHittable)
        delete.tap()
        confirmDeletion(app, title: "删除字幕")
        expectLabel(app.staticTexts["subtitle-ui.library-state"], "works=2;entries=13;assets=13")
        XCTAssertFalse(app.staticTexts["subtitles.file.title"].exists)
    }

    @MainActor
    func testWorkFolderSwipeDeletionKeepsTheOtherWorksFiles() {
        let app = launch("--subtitle-scrolling")
        defer { app.terminate() }
        openFolders(app)
        let title = primaryWorkTitle(app)
        let row = swipeRow(app, id: String(title.identifier.dropFirst("subtitles.work.".count)))
        row.swipeLeft()
        let delete = deleteButton(app, for: row)
        XCTAssertTrue(delete.waitForExistence(timeout: 3))
        XCTAssertTrue(delete.isHittable)
        attach(app, name: "work-folder-swipe-delete")
        delete.tap()
        confirmDeletion(app, title: "删除作品字幕")
        expectLabel(app.staticTexts["subtitle-ui.library-state"], "works=1;entries=2;assets=2")
        XCTAssertFalse(title.exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "subtitles.work.", "合成作品乙")).firstMatch.exists)
        XCTAssertFalse(app.buttons["subtitles.files.manage"].exists, "删除作品夹不能打开它的文件页。")
        attach(app, name: "work-folder-scoped-deletion")
    }

    @MainActor
    private func openFolders(_ app: XCUIApplication) {
        expectLabel(app.staticTexts["subtitle-ui.library-state"], "works=2;entries=14;assets=14")
        let management = app.buttons["subtitles.manage-files"]
        XCTAssertTrue(management.waitForExistence(timeout: 5))
        management.tap()
        XCTAssertTrue(primaryWorkTitle(app).waitForExistence(timeout: 5))
    }

    @MainActor
    private func openPrimaryWorkFiles(_ app: XCUIApplication) {
        openFolders(app)
        primaryWorkTitle(app).tap()
        XCTAssertTrue(app.buttons["subtitles.files.manage"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func primaryWorkTitle(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@", "subtitles.work.", "合成作品甲")).firstMatch
    }

    @MainActor
    private func fileRow(_ app: XCUIApplication, name: String) -> XCUIElement {
        let title = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "subtitles.file.", name)).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 4))
        return swipeRow(app, id: String(title.identifier.dropFirst("subtitles.file.".count)))
    }

    @MainActor
    private func swipeRow(_ app: XCUIApplication, id: String) -> XCUIElement {
        let row = app.descendants(matching: .any).matching(identifier: "subtitle.swipe.\(id)").firstMatch
        XCTAssertTrue(row.exists)
        return row
    }

    @MainActor
    private func deleteButton(_ app: XCUIApplication, for row: XCUIElement) -> XCUIElement {
        let id = String(row.identifier.dropFirst("subtitle.swipe.".count))
        return app.buttons["subtitle.delete.\(id)"]
    }

    @MainActor
    private func confirmDeletion(_ app: XCUIApplication, title: String) {
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 4))
        let button = app.buttons.matching(NSPredicate(
            format: "label == %@ AND identifier != %@", "删除", "subtitles.files.delete-selected")).firstMatch
        XCTAssertTrue(button.isHittable)
        button.tap()
    }

    @MainActor
    private func launch(_ mode: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--subtitle-library"] + (mode.map { [$0] } ?? [])
        app.launch()
        return app
    }

    @MainActor
    private func attach(_ app: XCUIApplication, name: String) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "SubtitleUI-\(name)"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "SubtitleUI-\(name)-accessibility"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
    }

    private func expectLabel(_ element: XCUIElement, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let check = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [check], timeout: 5), .completed, file: file, line: line)
    }

    private func expectText(_ element: XCUIElement, contains text: String, file: StaticString = #filePath, line: UInt = #line) {
        let check = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", text), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [check], timeout: 3), .completed, file: file, line: line)
    }

}
