import XCTest
import SwiftUI
@testable import Neiro

@MainActor
final class ResumePromptCoordinatorTests: XCTestCase {
    private func checkpoint(position: Double = 90) -> PlaybackCheckpointRecord {
        PlaybackCheckpointRecord(workID: 12, trackHash: "track",
                                 trackTitle: "track", position: position, duration: 600,
                                 queueIndex: 0, updatedAt: Date(timeIntervalSince1970: 0))
    }

    func testPlayingSkipsLookupAndDoesNotConsumeFingerprint() async {
        let coordinator = ResumePromptCoordinator()
        var queries = 0
        var presentations = 0
        let shown = await coordinator.requestPrompt(
            workID: 12, isEligible: { false },
            fetchCheckpoint: { queries += 1; return self.checkpoint() },
            present: { _ in presentations += 1; return true }
        )
        XCTAssertFalse(shown)
        XCTAssertEqual(queries, 0)
        XCTAssertEqual(presentations, 0)
        XCTAssertTrue(coordinator.lastPositions.isEmpty)
    }

    func testPlaybackStartingDuringLookupDoesNotConsumePromptAndPauseAllowsRetry() async {
        let coordinator = ResumePromptCoordinator()
        var isPlaying = false
        var presentations = 0
        let shown = await coordinator.requestPrompt(
            workID: 12, isEligible: { !isPlaying },
            fetchCheckpoint: {
                await Task.yield()
                isPlaying = true
                return self.checkpoint()
            },
            present: { _ in presentations += 1; return true }
        )
        XCTAssertFalse(shown)
        XCTAssertEqual(presentations, 0)
        XCTAssertTrue(coordinator.shouldPrompt(workID: 12, trackHash: "track", position: 90))

        isPlaying = false
        let shownAfterPause = await coordinator.requestPrompt(
            workID: 12, isEligible: { !isPlaying },
            fetchCheckpoint: { self.checkpoint() },
            present: { _ in presentations += 1; return true }
        )
        XCTAssertTrue(shownAfterPause)
        XCTAssertEqual(presentations, 1)
        XCTAssertFalse(coordinator.shouldPrompt(workID: 12, trackHash: "track", position: 90))
    }

    func testCancellationBeforeLookupSkipsRequest() async {
        let coordinator = ResumePromptCoordinator()
        var queries = 0
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await coordinator.requestPrompt(
                workID: 12, isEligible: { true },
                fetchCheckpoint: { queries += 1; return self.checkpoint() },
                present: { _ in XCTFail("取消任务不能呈现"); return true }
            )
        }
        let shown = await task.value
        XCTAssertFalse(shown)
        XCTAssertEqual(queries, 0)
        XCTAssertTrue(coordinator.lastPositions.isEmpty)
    }

    func testCancellationDuringLookupDoesNotClaimFingerprint() async {
        let coordinator = ResumePromptCoordinator()
        let task = Task { @MainActor in
            await coordinator.requestPrompt(
                workID: 12, isEligible: { true },
                fetchCheckpoint: {
                    await Task.yield()
                    withUnsafeCurrentTask { $0?.cancel() }
                    return self.checkpoint()
                },
                present: { _ in XCTFail("查找期间取消也不能呈现"); return true }
            )
        }
        let shown = await task.value
        XCTAssertFalse(shown)
        XCTAssertTrue(coordinator.lastPositions.isEmpty)
    }

    func testDisablingSettingDuringLookupPreservesFingerprint() async {
        let coordinator = ResumePromptCoordinator()
        var enabled = true
        let shown = await coordinator.requestPrompt(
            workID: 12, isEligible: { enabled },
            fetchCheckpoint: {
                await Task.yield()
                enabled = false
                return self.checkpoint()
            },
            present: { _ in XCTFail("设置关闭不能呈现"); return true }
        )
        XCTAssertFalse(shown)
        XCTAssertTrue(coordinator.lastPositions.isEmpty)
    }

    func testRejectedPresentationDoesNotClaimAndActualPresentationSuppressesDuplicate() async {
        let coordinator = ResumePromptCoordinator()
        let rejected = await coordinator.requestPrompt(
            workID: 12, isEligible: { true }, fetchCheckpoint: { self.checkpoint() },
            present: { _ in false }
        )
        XCTAssertFalse(rejected)
        XCTAssertTrue(coordinator.lastPositions.isEmpty)
        var count = 0
        for _ in 0..<2 {
            await coordinator.requestPrompt(
                workID: 12, isEligible: { true }, fetchCheckpoint: { self.checkpoint() },
                present: { _ in count += 1; return true }
            )
        }
        XCTAssertEqual(count, 1)
        XCTAssertFalse(coordinator.shouldPrompt(workID: 12, trackHash: "track", position: 119))
        XCTAssertTrue(coordinator.shouldPrompt(workID: 12, trackHash: "track", position: 120))
    }

    func testDistinctScopeKeysIsolateResumeSuppressionForSameWorkID() async {
        let coordinator = ResumePromptCoordinator()
        await coordinator.requestPrompt(
            scopeKey: "selfhosted_A",
            workID: 12,
            isEligible: { true },
            fetchCheckpoint: { self.checkpoint() },
            present: { _ in true }
        )
        XCTAssertFalse(coordinator.shouldPrompt(scopeKey: "selfhosted_A", workID: 12, trackHash: "track", position: 105))
        XCTAssertTrue(coordinator.shouldPrompt(scopeKey: "selfhosted_B", workID: 12, trackHash: "track", position: 105))
    }

    func testDismissingOwnedPromptDoesNotDismissReplacementPanel() {
        let panel = FloatingPanelCoordinator()
        panel.present(Text("resume"))
        let ownedID = panel.currentPresentationID!
        panel.dismiss(ifCurrent: ownedID)
        XCTAssertFalse(panel.isPresented)
        panel.present(Text("replacement"))
        let replacementID = panel.currentPresentationID
        panel.dismiss(ifCurrent: ownedID)
        XCTAssertTrue(panel.isPresented)
        XCTAssertEqual(panel.currentPresentationID, replacementID)
    }
}
