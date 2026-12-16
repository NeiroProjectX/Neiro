import UIKit
import XCTest
@testable import Neiro

@MainActor
final class ClipboardFeedbackLayoutTests: XCTestCase {
    func testNewClipboardIdentityClearsAlreadyPrefetchedWork() throws {
        let coordinator = ClipboardWorkCoordinator()
        coordinator.present(work: try Work(id: 101, title: "Old", sourceId: "RJ00000101"))
        coordinator.present(match: RJMatchResult(id: 102, rjCode: "RJ00000102", rawMatched: "RJ00000102"))
        XCTAssertEqual(coordinator.detectedMatch?.id, 102)
        XCTAssertNil(coordinator.detectedWork)
        coordinator.dismiss()
    }

    func testUnchangedClipboardChangeCountIsSkippedAcrossCoordinatorRestarts() throws {
        let suite = "com.neiro.tests.clipboard-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let firstLaunch = ClipboardWorkCoordinator(defaults: defaults)
        XCTAssertTrue(firstLaunch.shouldReadClipboard(forChangeCount: 17))
        XCTAssertFalse(firstLaunch.shouldReadClipboard(forChangeCount: 17))

        let coldRelaunch = ClipboardWorkCoordinator(defaults: defaults)
        XCTAssertFalse(coldRelaunch.shouldReadClipboard(forChangeCount: 17))
        XCTAssertTrue(coldRelaunch.shouldReadClipboard(forChangeCount: 18))
    }

    func testCenteredSheetFeedbackStaysAbovePlayerWhenSheetMovesAndResizes() throws {
        try withWindow { window, root in
            let sheet = UIView()
            sheet.translatesAutoresizingMaskIntoConstraints = false
            root.view.addSubview(sheet)
            let left = sheet.leadingAnchor.constraint(equalTo: root.view.leadingAnchor, constant: 200)
            let top = sheet.topAnchor.constraint(equalTo: root.view.topAnchor, constant: 300)
            let width = sheet.widthAnchor.constraint(equalToConstant: 624)
            let height = sheet.heightAnchor.constraint(equalToConstant: 820)
            NSLayoutConstraint.activate([left, top, width, height])
            let bubble = makeBubble(in: window)
            bubble.position(in: sheet, playerClearance: MiniPlayer.occupiedHeight)
            window.layoutIfNeeded()
            assertPosition(of: bubble, above: sheet, clearance: MiniPlayer.occupiedHeight, in: window)

            left.constant = 120
            top.constant = 180
            width.constant = 700
            height.constant = 960
            window.setNeedsLayout()
            window.layoutIfNeeded()
            assertPosition(of: bubble, above: sheet, clearance: MiniPlayer.occupiedHeight, in: window)
            XCTAssertFalse(bubble.isUserInteractionEnabled)
        }
    }

    func testRepeatedFeedbackReplacesOldHostConstraintsAndRemovesPlayerClearance() throws {
        try withWindow { window, root in
            let sheet = UIView(frame: CGRect(x: 200, y: 300, width: 624, height: 820))
            root.view.addSubview(sheet)
            let bubble = makeBubble(in: window)
            bubble.position(in: sheet, playerClearance: MiniPlayer.occupiedHeight)
            window.layoutIfNeeded()

            // 前一条提示仍在窗口中时 sheet 已退出，下一次复制需重新定位。
            sheet.removeFromSuperview()
            window.layoutIfNeeded()
            XCTAssertTrue(bubble.superview === window)
            bubble.position(in: root.view, playerClearance: 0)
            window.setNeedsLayout()
            window.layoutIfNeeded()
            assertPosition(of: bubble, above: root.view, clearance: 0, in: window)
            XCTAssertFalse(bubble.hasAmbiguousLayout)
        }
    }

    private func assertPosition(of bubble: UIView, above host: UIView, clearance: CGFloat,
                                in window: UIWindow, file: StaticString = #filePath, line: UInt = #line) {
        let safeFrame = host.convert(host.safeAreaLayoutGuide.layoutFrame, to: window)
        XCTAssertEqual(bubble.frame.midX, safeFrame.midX, accuracy: 0.5, file: file, line: line)
        XCTAssertEqual(bubble.frame.maxY, safeFrame.maxY - clearance - 24,
                       accuracy: 0.5, file: file, line: line)
        XCTAssertLessThanOrEqual(bubble.frame.width, min(320, safeFrame.width - 32) + 0.5,
                                file: file, line: line)
    }

    private func makeBubble(in window: UIWindow) -> ClipboardFeedbackBubble {
        let bubble = ClipboardFeedbackBubble(frame: .zero)
        bubble.translatesAutoresizingMaskIntoConstraints = false
        bubble.text = "已复制标题"
        window.addSubview(bubble)
        return bubble
    }

    private func withWindow(_ body: (UIWindow, UIViewController) throws -> Void) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.frame = CGRect(x: 0, y: 0, width: 1024, height: 1366)
        window.rootViewController = root
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        root.view.frame = window.bounds
        root.view.layoutIfNeeded()
        try body(window, root)
    }
}
