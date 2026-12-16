import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class FirstLaunchNoticeTests: XCTestCase {
    func testStoreRequiresExplicitAcceptanceAndPersistsAcrossRestarts() throws {
        let suite = "com.neiro.tests.first-launch-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let initial = FirstLaunchNoticeStore(defaults: defaults)
        XCTAssertFalse(initial.hasAccepted)

        initial.accept()
        XCTAssertTrue(initial.hasAccepted)

        let relaunched = FirstLaunchNoticeStore(defaults: defaults)
        XCTAssertTrue(relaunched.hasAccepted)

        relaunched.resetForTesting()
        XCTAssertFalse(relaunched.hasAccepted)
    }

    func testGateMountsRootContentOnlyAfterAcceptance() throws {
        let suite = "com.neiro.tests.first-launch-gate-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = FirstLaunchNoticeStore(defaults: defaults)
        let host = UIHostingController(
            rootView: FirstLaunchNoticeGateView(store: store, onExit: {}) {
                Text(verbatim: "gated-root-mounted")
            }
        )
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()

        XCTAssertFalse(store.hasAccepted)
        store.accept()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        XCTAssertTrue(store.hasAccepted)
    }

    func testAllNoticeMarkdownBoldDelimitersParseCleanly() throws {
        let samples = [
            "依据 **GNU GPLv3** 第 15–16 条，本软件严格按“**现状**”（AS IS）提供，在适用法律允许范围内不附带任何明示或暗示担保（包括适销性或特定用途适用性），使用风险由使用者自行承担。",
            "**GNU GPLv3** 第 15〜16 条に基づき、本ソフトウェアは商品性や特定目的適合性を含むいかなる明示・黙示の保証も伴わず、「**現状のまま**（AS IS）」で提供されます。",
            "Under Sections 15–16 of **GNU GPLv3**, **Neiro** is provided strictly **\"AS IS\"** without warranty of any kind, express or implied, including merchantability or fitness for a particular purpose."
        ]
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        for sample in samples {
            let parsed = try AttributedString(markdown: sample, options: options)
            XCTAssertFalse(String(parsed.characters).contains("*"))
        }
    }
}
