import SwiftUI
import XCTest
@testable import Neiro

@MainActor
final class SettingsPresentationTests: XCTestCase {
    func testReopeningAfterChildPageDismissalStartsWithFreshRoot() throws {
        let presentation = SettingsPresentation()
        presentation.present()
        let first = try XCTUnwrap(presentation.request)
        first.path.append("preferences")
        first.path.append("audioType")
        first.floatingPanel.present(Text("child panel"))

        // 系统 Sheet 先清绑定，完成退出后再回调 onDismiss。
        presentation.request = nil
        XCTAssertEqual(first.path.count, 2, "退出转场期间保持原子页，不突然跳回设置首页")
        presentation.didDismiss()
        XCTAssertTrue(first.path.isEmpty)
        XCTAssertFalse(first.floatingPanel.isPresented)

        presentation.present()
        let second = try XCTUnwrap(presentation.request)
        XCTAssertNotEqual(first.id, second.id, "新的 SwiftUI 身份必须同时清除布尔 destination 的子树状态")
        XCTAssertTrue(second.path.isEmpty)
        XCTAssertFalse(second.floatingPanel.isPresented)
    }

    func testRepeatedEntryCannotReplaceActiveNavigationAndBackStillPopsNormally() throws {
        let presentation = SettingsPresentation()
        presentation.present()
        let session = try XCTUnwrap(presentation.request)
        session.path.append("preferences")
        presentation.present()
        XCTAssertTrue(presentation.request === session)
        XCTAssertEqual(session.path.count, 1)
        session.path.removeLast()
        XCTAssertTrue(session.path.isEmpty)
        XCTAssertEqual(presentation.request?.id, session.id)
    }

    func testOpenDuringDismissalCannotBeClearedByOldCompletion() throws {
        let presentation = SettingsPresentation()
        presentation.present()
        let firstID = try XCTUnwrap(presentation.request).id
        presentation.request = nil
        presentation.present()
        XCTAssertNil(presentation.request, "旧 Sheet 完成退出前不建立第二个会话")
        presentation.didDismiss()
        presentation.present()
        XCTAssertNotEqual(presentation.request?.id, firstID)
    }
}
