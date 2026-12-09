import UIKit
import XCTest
@testable import Neiro

@MainActor
final class SettingsSymbolTests: XCTestCase {
    func testCatalogResolvesActualOutlineSystemImagesAndNonemptyLabels() throws {
        for entry in SettingsSymbol.allCases {
            // title 是 LocalizedStringKey：既不是 Equatable，也没有 String 的方法，
            // 断言一律取解析后的文本。
            let label = entry.localizedTitle
            let image = try XCTUnwrap(UIImage(systemName: entry.systemName), "Missing symbol for \(label)")
            XCTAssertTrue(image.isSymbolImage)
            XCTAssertFalse(entry.systemName.split(separator: ".").contains("fill"), label)
            XCTAssertFalse(label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    func testPreferenceRowsKeepDistinctSymbolsFromBackgroundPrivacy() {
        let entries: [SettingsSymbol] = [.resumePrompt, .homeRanking, .appearance, .blocklist]
        var symbols: Set<String> = [SettingsSymbol.backgroundPrivacy.systemName]
        for entry in entries {
            XCTAssertTrue(symbols.insert(entry.systemName).inserted, entry.localizedTitle)
        }
    }

    func testProgressAndAppearanceDoNotReuseTheirRelatedSettingsSymbols() {
        XCTAssertNotEqual(SettingsSymbol.progress.systemName, "chart.bar")
        XCTAssertNotEqual(SettingsSymbol.appearance.systemName, "circle.lefthalf.filled")
        XCTAssertNotEqual(SettingsSymbol.darkMode.systemName, SettingsSymbol.lightMode.systemName)
        XCTAssertNotEqual(SettingsSymbol.clipboardDetection.systemName, "doc.on.clipboard")
        XCTAssertNotEqual(SettingsSymbol.hideWorkSubtitles.systemName, "captions.bubble")
    }

    func testAppearanceLabelsMatchTheExistingModeModel() {
        // 比较解析后的文本：LocalizedStringKey 本身不是 Equatable。
        XCTAssertEqual(SettingsSymbol.darkMode.localizedTitle,
                       NeiroLocalization.string(AppColorMode.dark.localizationKey))
        XCTAssertEqual(SettingsSymbol.lightMode.localizedTitle,
                       NeiroLocalization.string(AppColorMode.light.localizationKey))
    }

    func testAllSettingsSymbolsHaveUniqueOutlineSystemNames() {
        var seenSymbols: Set<String> = []
        for entry in SettingsSymbol.allCases {
            XCTAssertFalse(entry.systemName.split(separator: ".").contains("fill"),
                           "\(entry) contains .fill variant: \(entry.systemName)")
            XCTAssertTrue(seenSymbols.insert(entry.systemName).inserted,
                          "Duplicate symbol \(entry.systemName) found in \(entry)")
        }
    }
}
