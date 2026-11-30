import SwiftUI
import XCTest
@testable import Neiro

@MainActor
final class FloatingPanelLifecycleTests: XCTestCase {
    func testOutsideTapDismissesAnOptedInPanel() {
        let coordinator = FloatingPanelCoordinator()
        coordinator.present(Text("Confirmation"), dismissOnOutsideTap: true)
        coordinator.dismissFromOutsideTap()
        XCTAssertFalse(coordinator.isPresented)
        XCTAssertNil(coordinator.currentPresentationID)
    }

    func testOutsideTapDismissesAnEditingPanelByDefault() {
        let coordinator = FloatingPanelCoordinator()
        coordinator.present(Text("Editing"))
        coordinator.dismissFromOutsideTap()
        XCTAssertFalse(coordinator.isPresented)
        XCTAssertNil(coordinator.currentPresentationID)
    }

    func testExplicitlyNoncancellablePanelIgnoresOutsideTapAndCallback() {
        let coordinator = FloatingPanelCoordinator()
        var cancellations = 0
        coordinator.present(Text("Required task"), dismissOnOutsideTap: false)
        let id = coordinator.currentPresentationID
        coordinator.dismissFromOutsideTap(onCancel: { cancellations += 1 })
        XCTAssertTrue(coordinator.isPresented)
        XCTAssertEqual(coordinator.currentPresentationID, id)
        XCTAssertEqual(cancellations, 0)
    }

    func testOutsideTapUsesCurrentCardCancellationWithoutAlsoDismissing() {
        let coordinator = FloatingPanelCoordinator()
        var cancellations = 0
        coordinator.present(Text("Nested confirmation"))
        let id = coordinator.currentPresentationID
        coordinator.dismissFromOutsideTap(ifCurrent: id, onCancel: { cancellations += 1 })
        XCTAssertEqual(cancellations, 1)
        XCTAssertTrue(coordinator.isPresented, "A nested cancel may return to the previous card.")
        XCTAssertEqual(coordinator.currentPresentationID, id)
    }

    func testStaleOutsideTapCannotInvokeOldCancellationOnReplacementPanel() throws {
        let coordinator = FloatingPanelCoordinator()
        var cancellations = 0
        coordinator.present(Text("Old"))
        let oldID = try XCTUnwrap(coordinator.currentPresentationID)
        coordinator.present(Text("New"))
        coordinator.dismissFromOutsideTap(ifCurrent: oldID, onCancel: { cancellations += 1 })
        XCTAssertEqual(cancellations, 0)
        XCTAssertTrue(coordinator.isPresented)
        XCTAssertNotEqual(coordinator.currentPresentationID, oldID)
    }

    func testRepeatedOutsideTapDoesNotCancelAnAlreadyDismissedPanel() {
        let coordinator = FloatingPanelCoordinator()
        var cancellations = 0
        coordinator.present(Text("Editing"))
        let cancel = {
            cancellations += 1
            coordinator.dismiss()
        }
        coordinator.dismissFromOutsideTap(onCancel: cancel)
        coordinator.dismissFromOutsideTap(onCancel: cancel)
        XCTAssertEqual(cancellations, 1)
        XCTAssertFalse(coordinator.isPresented)
    }

    func testDismissCallbackRunsAfterContentHasBeenReleased() async throws {
        let coordinator = FloatingPanelCoordinator()
        var completed = false
        let dismissed = expectation(description: "Dismiss callback follows content release")
        coordinator.present(Text("Menu"))
        coordinator.dismiss(onDismiss: {
            XCTAssertNil(coordinator.content)
            XCTAssertFalse(coordinator.isPresented)
            completed = true
            dismissed.fulfill()
        })
        XCTAssertFalse(completed)
        await fulfillment(of: [dismissed], timeout: 2)
        XCTAssertTrue(completed)
    }

    func testNewPanelSuppressesOldDismissCallback() async throws {
        let coordinator = FloatingPanelCoordinator()
        var completed = false
        coordinator.present(Text("Old"))
        coordinator.dismiss(onDismiss: { completed = true })
        coordinator.present(Text("New"))
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertFalse(completed)
        XCTAssertTrue(coordinator.isPresented)
        XCTAssertNotNil(coordinator.content)
    }

    func testStaleOwnerCannotCloseReplacementPanel() throws {
        let coordinator = FloatingPanelCoordinator()
        coordinator.present(Text("First"))
        let firstID = try XCTUnwrap(coordinator.currentPresentationID)
        coordinator.present(Text("Second"))
        coordinator.dismiss(ifCurrent: firstID)
        XCTAssertTrue(coordinator.isPresented)
        XCTAssertNotEqual(coordinator.currentPresentationID, firstID)
    }

    func testMatchingOwnerCanDismissItsOwnPanel() throws {
        let coordinator = FloatingPanelCoordinator()
        coordinator.present(Text("Only"))
        let id = try XCTUnwrap(coordinator.currentPresentationID)
        coordinator.dismiss(ifCurrent: id)
        XCTAssertFalse(coordinator.isPresented)
        XCTAssertNil(coordinator.currentPresentationID)
    }
}
