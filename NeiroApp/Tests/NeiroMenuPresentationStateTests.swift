import XCTest
@testable import Neiro

@MainActor
final class NeiroMenuPresentationStateTests: XCTestCase {
    func testSelectionWaitsForDismissalAndRunsOnlyOnce() throws {
        var menu = NeiroMenuPresentationState()
        var selections: [String] = []
        menu.present()
        let generation = menu.generation

        XCTAssertTrue(menu.dismiss(generation: generation) { selections.append("share") })
        XCTAssertTrue(selections.isEmpty, "Sharing must wait until the menu has closed.")
        XCTAssertFalse(menu.dismiss(generation: generation) { selections.append("copy") })

        let completion = try XCTUnwrap(menu.complete(generation: generation, cancelled: false))
        completion.action?()
        XCTAssertFalse(completion.isPresented)
        XCTAssertNil(menu.complete(generation: generation, cancelled: false))
        XCTAssertEqual(selections, ["share"])
    }

    func testCancelledDismissalAllowsAnotherSelectionWithoutRunningCancelledAction() throws {
        var menu = NeiroMenuPresentationState()
        var selections: [String] = []
        menu.present()
        let cancelledGeneration = menu.generation
        menu.dismiss(generation: cancelledGeneration) { selections.append("cancelled") }

        let cancellation = try XCTUnwrap(menu.complete(generation: cancelledGeneration, cancelled: true))
        XCTAssertTrue(cancellation.isPresented)
        XCTAssertNil(cancellation.action)
        XCTAssertFalse(menu.isDismissing)

        let retryGeneration = menu.generation
        XCTAssertFalse(menu.dismiss(generation: cancelledGeneration) { selections.append("stale row") })
        XCTAssertTrue(menu.dismiss(generation: retryGeneration) { selections.append("retry") })
        XCTAssertNil(menu.complete(generation: cancelledGeneration, cancelled: false))
        menu.complete(generation: retryGeneration, cancelled: false)?.action?()
        XCTAssertEqual(selections, ["retry"])
    }

    func testReopeningWaitsForDismissalAndOldCallbackCannotRunNewSelection() {
        var menu = NeiroMenuPresentationState()
        var selections: [String] = []
        menu.present()
        let previousGeneration = menu.generation
        menu.dismiss(generation: previousGeneration)

        XCTAssertFalse(menu.present(), "Do not start a second presentation during dismissal.")
        menu.complete(generation: previousGeneration, cancelled: false)?.action?()
        XCTAssertTrue(menu.present())
        let currentGeneration = menu.generation
        menu.dismiss(generation: currentGeneration) { selections.append("current") }

        XCTAssertNil(menu.complete(generation: previousGeneration, cancelled: false))
        XCTAssertTrue(selections.isEmpty)
        menu.complete(generation: currentGeneration, cancelled: false)?.action?()
        XCTAssertEqual(selections, ["current"])
    }

    func testRemovingSourceDropsItsPendingActionAndCannotAffectAReplacement() {
        var menu = NeiroMenuPresentationState()
        var selections: [String] = []
        menu.present()
        let removedGeneration = menu.generation
        menu.dismiss(generation: removedGeneration) { selections.append("removed") }
        menu.invalidate()

        XCTAssertNil(menu.complete(generation: removedGeneration, cancelled: false))
        XCTAssertFalse(menu.isPresented)
        menu.present()
        let replacementGeneration = menu.generation
        menu.dismiss(generation: replacementGeneration) { selections.append("replacement") }
        XCTAssertNil(menu.complete(generation: removedGeneration, cancelled: true))
        menu.complete(generation: replacementGeneration, cancelled: false)?.action?()
        XCTAssertEqual(selections, ["replacement"])
    }

    func testOutsideDismissalDoesNotInventAnActionAndRepeatedPresentationIsHarmless() {
        var menu = NeiroMenuPresentationState()
        menu.present()
        let generation = menu.generation
        XCTAssertTrue(menu.present())
        XCTAssertEqual(menu.generation, generation)
        menu.dismiss(generation: generation)
        let completion = menu.complete(generation: generation, cancelled: false)
        XCTAssertNotNil(completion)
        XCTAssertNil(completion?.action)
        XCTAssertFalse(menu.isPresented)
    }

    func testSystemDismissalBeforeBindingUpdateDoesNotLeaveMenuClosing() throws {
        var menu = NeiroMenuPresentationState()
        menu.present()
        let generation = menu.generation

        let completion = try XCTUnwrap(menu.complete(generation: generation, cancelled: false))
        XCTAssertFalse(completion.isPresented)
        XCTAssertNil(completion.action)
        XCTAssertFalse(menu.dismiss(generation: generation), "The late binding update cannot restart dismissal.")
        XCTAssertFalse(menu.isDismissing)
        XCTAssertTrue(menu.present(), "A completed system dismissal must allow reopening.")
        XCTAssertNil(menu.complete(generation: generation, cancelled: false))
        XCTAssertTrue(menu.isPresented)
    }

    func testSystemCancellationBeforeBindingUpdateKeepsRestoredMenuUsable() throws {
        var menu = NeiroMenuPresentationState()
        var selections = 0
        menu.present()
        let cancelledGeneration = menu.generation

        let completion = try XCTUnwrap(menu.complete(generation: cancelledGeneration, cancelled: true))
        XCTAssertTrue(completion.isPresented)
        XCTAssertFalse(menu.dismiss(generation: cancelledGeneration), "The late binding update belongs to the cancelled transition.")
        XCTAssertTrue(menu.isPresented)
        let restoredGeneration = menu.generation
        XCTAssertTrue(menu.dismiss(generation: restoredGeneration) { selections += 1 })
        XCTAssertNil(menu.complete(generation: cancelledGeneration, cancelled: false))
        menu.complete(generation: restoredGeneration, cancelled: false)?.action?()
        XCTAssertEqual(selections, 1)
    }
}
