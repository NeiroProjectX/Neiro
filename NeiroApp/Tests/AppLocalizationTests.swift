import Foundation
import XCTest

/// 界面语言与本地化资源的结构校验。
/// 语言解析策略：默认跟随系统，App 内可在偏好设定中固定；作品原文与站点内容不参与本地化。
final class AppLocalizationTests: XCTestCase {
    /// 三个语言目录都必须随包分发，开发语言保持简体中文。
    private let supported: Set<String> = ["zh-Hans", "ja", "en"]

    func testAppBundleDeclaresItsActualLocalizations() {
        let bundle = Bundle.main
        XCTAssertEqual(bundle.bundleIdentifier, "com.neiro.app")
        XCTAssertEqual(bundle.developmentLocalization, "zh-Hans")
        // Base 是否出现在 localizations 取决于打包方式，因此只断言三种语言都已随包分发，
        // 且不存在未预期的额外语言。
        let published = Set(bundle.localizations.filter { $0 != "Base" })
        XCTAssertTrue(supported.isSubset(of: published),
                      "Missing localisations: \(supported.subtracting(published))")
        XCTAssertTrue(published.isSubset(of: supported),
                      "Unexpected localisations: \(published.subtracting(supported))")
    }

    /// 每个语言都要有可加载的 Localizable.strings；简体中文回退为原文本身。
    func testEachDeclaredLanguageShipsItsStringsTable() throws {
        let bundle = Bundle.main
        for localization in supported {
            let resource = try XCTUnwrap(bundle.url(forResource: "Localizable",
                                                    withExtension: "strings",
                                                    subdirectory: nil,
                                                    localization: localization),
                                         "Missing Localizable.strings for \(localization)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: resource.path),
                          "Localizable.strings for \(localization) is not on disk")
        }
        // 简体中文以中文原文为键，缺失键必须回落为原文。
        // 注意：不能用 Bundle.main.localizedString，它跟随进程语言（CI 模拟器可能是英文），
        // 必须显式指定 zh-Hans 这份表来断言。
        let zhBundle = try XCTUnwrap(localizationBundle(for: "zh-Hans"),
                                     "zh-Hans.lproj is not in the bundle")
        for key in ["设置", "睡眠定时", "关于 Neiro", "关闭"] {
            XCTAssertEqual(zhBundle.localizedString(forKey: key,
                                                    value: "__MISSING_LOCALIZATION__",
                                                    table: "Localizable"),
                           key,
                           "zh-Hans should fall back to the Chinese source text for \(key)")
        }
    }

    /// 英文、日文表必须真正翻译了同一批键，且英文的两份拷贝不得漂移。
    func testTranslatedTablesResolveNonChineseValues() throws {
        for (localization, samples) in [("ja", ["设置": "設定", "确认": "確定", "取消": "キャンセル"]),
                                        ("en", ["设置": "Settings", "确认": "Confirm", "取消": "Cancel"])] {
            let table = try XCTUnwrap(tablePath(for: localization),
                                      "Missing strings table for \(localization)")
            let entries = try loadStrings(at: table)
            for (key, expected) in samples {
                XCTAssertEqual(entries[key], expected, "\(localization) resolved \(key) incorrectly")
            }
        }
        let baseKeys = Set(try loadStrings(at: try XCTUnwrap(tablePath(for: "Base"))).keys)
        let enKeys = Set(try loadStrings(at: try XCTUnwrap(tablePath(for: "en"))).keys)
        let jaKeys = Set(try loadStrings(at: try XCTUnwrap(tablePath(for: "ja"))).keys)
        XCTAssertFalse(baseKeys.isEmpty, "The English table shipped empty")
        XCTAssertEqual(baseKeys, enKeys, "Base and en tables have drifted apart")
        XCTAssertEqual(baseKeys, jaKeys, "English and Japanese tables have drifted apart")
    }

    /// 中文偏好解析到简体中文，日文偏好解析到日文；不再把所有偏好都压到中文。
    func testPreferredLocalizationsFollowTheRequestedLanguage() {
        let available = Bundle.main.localizations
        XCTAssertEqual(Bundle.preferredLocalizations(from: available, forPreferences: ["zh-Hans"]).first,
                       "zh-Hans")
        XCTAssertEqual(Bundle.preferredLocalizations(from: available, forPreferences: ["ja-JP"]).first,
                       "ja")
        XCTAssertEqual(Bundle.preferredLocalizations(from: available, forPreferences: ["en-US"]).first,
                       "en")
    }

    // MARK: - Helpers

    private func tablePath(for localization: String) -> URL? {
        Bundle.main.url(forResource: "Localizable",
                        withExtension: "strings",
                        subdirectory: nil,
                        localization: localization)
    }

    /// 单独加载某个语言的 .lproj，使断言不受进程语言影响。
    private func localizationBundle(for localization: String) -> Bundle? {
        guard let path = Bundle.main.path(forResource: localization, ofType: "lproj") else { return nil }
        return Bundle(path: path)
    }

    /// 读取 .strings 表为键值字典。
    /// Xcode 打包会把 .strings 编译为二进制 plist，NSDictionary 可同时兼容二进制 plist 与 UTF-8 文本格式。
    private func loadStrings(at url: URL) throws -> [String: String] {
        try XCTUnwrap(
            NSDictionary(contentsOf: url) as? [String: String],
            "Unable to load strings table at \(url.path)"
        )
    }
}
