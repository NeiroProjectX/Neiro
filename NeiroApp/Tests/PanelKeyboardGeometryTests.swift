import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class PanelKeyboardGeometryTests: XCTestCase {
    func testCenteredSheetUsesWindowCoordinatesBeforeTestingIntersection() throws {
        try withWindow { window, root in
            let host = UIView(frame: CGRect(x: 200, y: 400, width: 624, height: 700))
            root.view.addSubview(host)
            let keyboard = screenFrame(CGRect(x: 0, y: 800, width: 1024, height: 566), window: window)
            let info = try XCTUnwrap(KeyboardInfo(frameNotification(keyboard)))
            XCTAssertFalse(info.isHidden, "不能用700pt sheet高度判断屏幕y800的键盘已隐藏")
            let minY = try XCTUnwrap(PanelKeyboardGeometry.localMinY(screenFrame: info.endFrame, in: host))
            XCTAssertEqual(minY, 400, accuracy: 0.5)
            let placement = PanelPlacement.compute(keyboardMinYLocal: minY, hostHeight: 700,
                                                   safeAreaTop: 0, safeAreaBottom: 0)
            XCTAssertEqual(placement.visibleHeight, 376, accuracy: 0.5)
        }
    }

    func testSidewaysAndOffscreenKeyboardsDoNotMoveTheSheetButFloatingKeyboardDoes() throws {
        try withWindow { window, root in
            let host = UIView(frame: CGRect(x: 200, y: 400, width: 624, height: 700))
            root.view.addSubview(host)
            for rect in [CGRect(x: 900, y: 800, width: 100, height: 400),
                         CGRect(x: 0, y: 1366, width: 1024, height: 300)] {
                XCTAssertNil(PanelKeyboardGeometry.localMinY(screenFrame: screenFrame(rect, window: window), in: host))
            }
            let floating = screenFrame(CGRect(x: 650, y: 700, width: 250, height: 180), window: window)
            XCTAssertEqual(try XCTUnwrap(PanelKeyboardGeometry.localMinY(screenFrame: floating, in: host)),
                           300, accuracy: 0.5)
        }
    }

    func testHideNotificationWithoutFrameClearsTheObservedOcclusion() async throws {
        let root = UIViewController()
        let window = try makeWindow(root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let center = NotificationCenter()
        let observer = PanelKeyboardObserver.ObserverView(notificationCenter: center)
        observer.frame = CGRect(x: 200, y: 400, width: 624, height: 700)
        root.view.addSubview(observer)
        let appeared = expectation(description: "Keyboard overlaps sheet")
        let hidden = expectation(description: "Missing-frame hide notification clears keyboard")
        var hadKeyboard = false
        observer.onChange = { minY, _ in
            if let minY {
                XCTAssertEqual(minY, 400, accuracy: 0.5)
                hadKeyboard = true
                appeared.fulfill()
            } else if hadKeyboard {
                hidden.fulfill()
            }
        }
        center.post(frameNotification(screenFrame(CGRect(x: 0, y: 800, width: 1024, height: 566), window: window)))
        await fulfillment(of: [appeared], timeout: 2)
        center.post(name: UIResponder.keyboardWillHideNotification, object: nil)
        await fulfillment(of: [hidden], timeout: 2)
    }

    func testKeyboardCoveringTheWholeHostLeavesZeroVisibleHeight() {
        let placement = PanelPlacement.compute(keyboardMinYLocal: 0, hostHeight: 200,
                                               safeAreaTop: 0, safeAreaBottom: 0)
        XCTAssertEqual(placement.visibleHeight, 0)
    }

    private func frameNotification(_ frame: CGRect) -> Notification {
        Notification(name: UIResponder.keyboardWillChangeFrameNotification, userInfo: [
            UIResponder.keyboardFrameEndUserInfoKey: frame,
            UIResponder.keyboardAnimationDurationUserInfoKey: 0.25,
            UIResponder.keyboardAnimationCurveUserInfoKey: 0
        ])
    }

    private func screenFrame(_ frame: CGRect, window: UIWindow) -> CGRect {
        window.convert(frame, to: window.screen.coordinateSpace)
    }

    private func makeWindow(_ root: UIViewController) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 1024, height: 1366)
        window.rootViewController = root
        window.isHidden = false
        root.view.frame = window.bounds
        root.view.layoutIfNeeded()
        return window
    }

    private func withWindow(_ body: (UIWindow, UIViewController) throws -> Void) throws {
        let root = UIViewController()
        let window = try makeWindow(root)
        defer { window.isHidden = true; window.rootViewController = nil }
        try body(window, root)
    }
}
