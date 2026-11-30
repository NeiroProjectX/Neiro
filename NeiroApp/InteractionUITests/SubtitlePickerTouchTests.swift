import XCTest
import CoreGraphics

final class SubtitlePickerTouchTests: XCTestCase {
    private let fixtureFolder = "Neiro Subtitle Picker Tests"
    private let zipName = "RJ01619315.zip"
    private let textName = "picker-control.txt"
    private let importedProof = "packages=1;assets=2;entries=2;verified=2;source="

    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor
    func testDiagnosticAItemOpen() { diagnoseZIP(configuration: "A") }

    @MainActor
    func testDiagnosticBDataAndArchivesOpen() { diagnoseZIP(configuration: "B") }

    @MainActor
    func testDiagnosticCItemCopy() { diagnoseZIP(configuration: "C") }

    @MainActor
    func testDiagnosticDDataAndArchivesCopy() { diagnoseZIP(configuration: "D") }

    @MainActor
    func testLocalZIPCanBeTappedInsideSettingsSheetAndActuallyImported() {
        let app = launchFixture()
        defer { attachState(app, name: "zip-final"); app.terminate() }
        openSettings(app)
        openPicker(app)
        let file = locateFile(zipName, in: app)
        attachState(app, name: "zip-before-real-tap")
        XCTAssertTrue(file.isEnabled, "The real ZIP row is disabled in UIDocumentPicker.")
        XCTAssertTrue(file.isHittable, "The real ZIP row cannot receive a system touch.")
        file.tap()
        confirmSelectionIfNeeded(app)
        expectImport(app, name: "zip-import-committed")
    }

    @MainActor
    func testRecentZIPCanBeSelectedIntoFreshLibrary() {
        seedRecentZIPThroughBrowse()
        let app = launchFixture()
        defer { attachState(app, name: "recents-zip-final"); app.terminate() }
        // A new process creates a new library directory; assert it is empty before selection.
        openSettings(app)
        openPicker(app)
        let recents = matchingElement(in: app, types: [.button], names: ["Recents", "最近项目"])
        expectHittable(recents, app: app, name: "recents-tab")
        tapNavigation(recents, step: "recents-for-zip-selection")
        let title = systemPickerNavigationBar(app).staticTexts.matching(
            NSPredicate(format: "label IN %@", ["Recents", "最近项目"])).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10), "The system Files picker did not show Recents.")
        XCTAssertTrue(recents.isSelected, "The real Recents tab is not selected.")
        // Do not use locateFile here: a missing recent must not navigate back to Browse.
        let file = matchingElement(in: app, types: [.cell, .button, .staticText],
                                   names: [zipName, (zipName as NSString).deletingPathExtension])
        expectHittable(file, app: app, name: "recents-zip-row", timeout: 20)
        attachState(app, name: "recents-zip-before-real-tap")
        XCTAssertTrue(file.isEnabled, "The recent ZIP is disabled in the real system Files picker.")
        file.tap()
        confirmSelectionIfNeeded(app)
        expectImport(app, name: "recents-zip-import-committed")
        expectLabel(app.staticTexts["subtitle-picker-import-proof"], importedProof + zipName,
                    app: app, name: "recents-zip-exact-source-and-assets")
    }

    @MainActor
    func testCancelThenReopenSystemPickerStillAllowsRealZIPSelection() {
        let app = launchFixture()
        defer { attachState(app, name: "cancel-reopen-final"); app.terminate() }
        openSettings(app)
        openPicker(app)
        let fileBeforeCancel = locateFile(zipName, in: app)
        expectHittable(fileBeforeCancel, app: app, name: "files-directory-before-cancel")
        cancelPicker(app)
        let importButton = app.buttons["subtitles.import"]
        expectHittable(importButton, app: app, name: "system-picker-cancelled")
        expectLabel(app.staticTexts["subtitle-picker-import-proof"],
                    "packages=0;assets=0;entries=0;verified=0;source=",
                    app: app, name: "cancel-did-not-import")
        openPicker(app)
        let file = locateFile(zipName, in: app)
        attachState(app, name: "zip-after-reopen-before-tap")
        XCTAssertTrue(file.isEnabled)
        XCTAssertTrue(file.isHittable)
        file.tap()
        confirmSelectionIfNeeded(app)
        expectImport(app, name: "zip-import-after-reopen")
    }

    /// A TXT tap must reach the same backend and be rejected as a non-archive.
    @MainActor
    func testPlainTextTouchControlReachesRealUnsupportedArchiveError() {
        let app = launchFixture()
        defer { attachState(app, name: "txt-control-final"); app.terminate() }
        openSettings(app)
        openPicker(app)
        let file = locateFile(textName, in: app)
        attachState(app, name: "txt-control-before-real-tap")
        XCTAssertTrue(file.isEnabled, "TXT is also disabled; this is not a ZIP-only selection failure.")
        XCTAssertTrue(file.isHittable)
        file.tap()
        confirmSelectionIfNeeded(app)
        let error = app.staticTexts["subtitle-picker-backend-error"]
        let reachedBackend = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND label CONTAINS %@", "暂不支持此压缩格式"),
            object: error)
        let result = XCTWaiter.wait(for: [reachedBackend], timeout: 25)
        attachState(app, name: "txt-control-backend-result")
        XCTAssertEqual(result, .completed,
                       "TXT selection did not reach the real archive backend; observed: \(observedLabel(error))")
        expectLabel(app.staticTexts["subtitle-picker-import-proof"],
                    "packages=0;assets=0;entries=0;verified=0;source=",
                    app: app, name: "txt-control-created-no-assets")
    }

    @MainActor
    private func launchFixture(configuration: String = "production") -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.neiro.interaction-harness")
        app.launchArguments = ["--subtitle-picker", "--subtitle-picker-mode=\(configuration)",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let opener = app.buttons["subtitle-picker-open-settings"]
        expectHittable(opener, app: app, name: "fixture-launched")
        expectLabel(app.staticTexts["subtitle-picker-capabilities"],
                    "sharing=0;inplace=0;player=none", app: app, name: "fixture-capability-parity")
        return app
    }

    @MainActor
    private func seedRecentZIPThroughBrowse() {
        let app = launchFixture()
        defer { attachState(app, name: "recents-seed-final"); app.terminate() }
        openSettings(app)
        openPicker(app)
        let browse = matchingElement(in: app, types: [.button], names: ["Browse", "浏览"])
        expectHittable(browse, app: app, name: "browse-tab-for-recents-seed")
        tapNavigation(browse, step: "browse-for-recents-seed")
        let file = locateFile(zipName, in: app)
        XCTAssertTrue(browse.isSelected, "The initial real ZIP import must come from Browse.")
        expectHittable(file, app: app, name: "recents-seed-zip-row")
        XCTAssertTrue(file.isEnabled)
        file.tap()
        confirmSelectionIfNeeded(app)
        expectImport(app, name: "recents-seed-real-import")
    }

    /// Independent diagnostic cases record all four real outcomes even when opening is blocked.
    /// Only the production regression above treats successful import as the pass condition.
    @MainActor
    private func diagnoseZIP(configuration: String) {
        let app = launchFixture(configuration: configuration)
        defer { attachState(app, name: "matrix-\(configuration)-final"); app.terminate() }
        let configurationLabel = observedLabel(app.staticTexts["subtitle-picker-mode"])
        openSettings(app)
        openPicker(app)
        let file = locateFile(zipName, in: app)
        let enabled = file.isEnabled
        let hittable = file.isHittable
        attachState(app, name: "matrix-\(configuration)-before-real-tap")
        if hittable {
            file.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            confirmSelectionIfNeeded(app)
        }
        let proof = app.staticTexts["subtitle-picker-import-proof"]
        let imported = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND label BEGINSWITH %@", importedProof), object: proof)
        let reachedStore = hittable && XCTWaiter.wait(for: [imported], timeout: 15) == .completed
        let report = "SUBTITLE_PICKER_DIAGNOSTIC \(configurationLabel);"
            + "rowEnabled=\(enabled);rowHittable=\(hittable);realTap=\(hittable);imported=\(reachedStore);"
            + "proof=\(observedLabel(proof));error=\(observedLabel(app.staticTexts["subtitle-picker-backend-error"]))"
        print(report)
        let attachment = XCTAttachment(string: report)
        attachment.name = "matrix-\(configuration)-real-import-result"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func openSettings(_ app: XCUIApplication) {
        app.buttons["subtitle-picker-open-settings"].tap()
        expectHittable(app.buttons["subtitles.import"], app: app, name: "production-library-in-settings-sheet")
        expectLabel(app.staticTexts["subtitle-picker-import-proof"],
                    "packages=0;assets=0;entries=0;verified=0;source=",
                    app: app, name: "fresh-real-library")
    }

    @MainActor
    private func openPicker(_ app: XCUIApplication) {
        app.buttons["subtitles.import"].tap()
        // Files remembers the last directory, whose navigation bar may have no Cancel button.
        let appeared = systemPickerNavigationBar(app).waitForExistence(timeout: 15)
        attachState(app, name: "system-files-picker-opened")
        XCTAssertTrue(appeared, "Production import did not present the real system Files picker.")
    }

    @MainActor
    private func systemPickerNavigationBar(_ app: XCUIApplication) -> XCUIElement {
        app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
    }

    @MainActor
    private func cancelPicker(_ app: XCUIApplication) {
        let cancel = matchingElement(in: app, types: [.button], names: ["Cancel", "取消", "Close", "关闭"])
        if !cancel.exists || !cancel.isHittable {
            let recents = matchingElement(in: app, types: [.button], names: ["Recents", "最近项目"])
            if recents.exists && recents.isHittable { tapNavigation(recents, step: "recents-before-cancel") }
        }
        for _ in 0..<3 {
            if cancel.exists && cancel.isHittable { break }
            let back = systemPickerNavigationBar(app).buttons["BackButton"]
            guard back.exists && back.isHittable else { break }
            tapNavigation(back, step: "parent-before-cancel")
        }
        expectHittable(cancel, app: app, name: "system-picker-cancel-button")
        attachState(app, name: "system-picker-before-cancel")
        cancel.tap()
        let dismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: systemPickerNavigationBar(app))
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 10), .completed,
                       "System picker remained presented after the real Cancel tap.")
    }

    @MainActor
    private func locateFile(_ name: String, in app: XCUIApplication) -> XCUIElement {
        let baseName = (name as NSString).deletingPathExtension
        let file = matchingElement(in: app, types: [.cell, .button, .staticText], names: [name, baseName])
        if file.waitForExistence(timeout: 1) { return file }

        let folder = matchingElement(in: app, types: [.cell, .button, .staticText], names: [fixtureFolder])
        let downloads = matchingElement(in: app, types: [.cell, .button, .staticText],
                                        names: ["Downloads", "下载项", "下载"])
        let local = matchingElement(in: app, types: [.cell, .button, .staticText],
                                    names: ["On My iPhone", "On My iPad", "我的 iPhone", "我的 iPad",
                                            "我的 iPhone 上", "我的 iPad 上", "在我的 iPhone 上", "在我的 iPad 上"])
        if !folder.exists && !downloads.exists && !local.exists {
            let browseTab = matchingElement(in: app, types: [.button], names: ["Browse", "浏览"])
            if browseTab.exists && browseTab.isHittable { tapNavigation(browseTab, step: "browse-tab") }
            for _ in 0..<3 {
                if folder.exists || downloads.exists || local.exists { break }
                let back = app.navigationBars.buttons.matching(
                    NSPredicate(format: "label IN %@", ["Browse", "浏览", "Locations", "位置", "Back", "返回"])).firstMatch
                guard back.exists && back.isHittable else { break }
                tapNavigation(back, step: "browse-back")
            }
        }
        if !folder.exists && !downloads.exists {
            expectHittable(local, app: app, name: "files-local-location")
            tapNavigation(local, step: "local-provider")
        }
        if !folder.exists {
            expectHittable(downloads, app: app, name: "files-downloads-folder")
            tapNavigation(downloads, step: "downloads")
        }
        expectHittable(folder, app: app, name: "files-fixture-folder")
        tapNavigation(folder, step: "fixture-directory")
        let found = file.waitForExistence(timeout: 15)
        attachState(app, name: "files-item-\(baseName)")
        XCTAssertTrue(found, "Seeded file \(name) was not enumerated by the real local File Provider.")
        return file
    }

    @MainActor
    private func matchingElement(in app: XCUIApplication, types: [XCUIElement.ElementType],
                                 names: [String]) -> XCUIElement {
        let predicates = names.flatMap { name in
            [NSPredicate(format: "label == %@ OR identifier == %@", name, name),
             NSPredicate(format: "label BEGINSWITH %@", name + ",")]
        }
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSCompoundPredicate(orPredicateWithSubpredicates: predicates),
            NSPredicate(format: "elementType IN %@", types.map { NSNumber(value: $0.rawValue) })
        ])
        // Keep this query dynamic while Files navigates, without matching an underlying image.
        return app.descendants(matching: .any).matching(predicate).firstMatch
    }

    @MainActor
    private func confirmSelectionIfNeeded(_ app: XCUIApplication) {
        let open = matchingElement(in: app, types: [.button], names: ["Open", "打开", "Import", "导入"])
        if open.waitForExistence(timeout: 2), open.isHittable, open.isEnabled {
            attachState(app, name: "system-selection-requires-open")
            open.tap()
        }
    }

    @MainActor
    private func expectHittable(_ element: XCUIElement, app: XCUIApplication, name: String, timeout: TimeInterval = 12) {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND hittable == true"), object: element)
        let result = XCTWaiter.wait(for: [expectation], timeout: timeout)
        if result != .completed { attachState(app, name: name + "-missing") }
        XCTAssertEqual(result, .completed, "Expected a hittable control at \(name).")
    }

    @MainActor
    private func expectImport(_ app: XCUIApplication, name: String) {
        let proof = app.staticTexts["subtitle-picker-import-proof"]
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND label BEGINSWITH %@", importedProof), object: proof)
        let result = XCTWaiter.wait(for: [expectation], timeout: 25)
        attachState(app, name: name)
        XCTAssertEqual(result, .completed, "Real fixture assets were not committed: \(observedLabel(proof)).")
    }

    @MainActor
    private func tapNavigation(_ element: XCUIElement, step: String) {
        let trace = "SUBTITLE_PICKER_NAVIGATION step=\(step);label=\(element.label);identifier=\(element.identifier)"
        print(trace)
        let attachment = XCTAttachment(string: trace)
        attachment.name = "files-navigation-\(step)"
        attachment.lifetime = .keepAlways
        add(attachment)
        element.tap()
    }

    @MainActor
    private func expectLabel(_ element: XCUIElement, _ expected: String, app: XCUIApplication,
                             name: String, timeout: TimeInterval = 10) {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND label == %@", expected), object: element)
        let result = XCTWaiter.wait(for: [expectation], timeout: timeout)
        attachState(app, name: name)
        XCTAssertEqual(result, .completed, "Expected \(expected); observed \(observedLabel(element)).")
    }

    @MainActor
    private func observedLabel(_ element: XCUIElement) -> String {
        element.exists ? element.label : "<not-visible>"
    }

    @MainActor
    private func attachState(_ app: XCUIApplication, name: String) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let hierarchy = XCTAttachment(string: "state=\(app.state.rawValue)\n\(app.debugDescription)")
        hierarchy.name = name + "-accessibility"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
    }
}
