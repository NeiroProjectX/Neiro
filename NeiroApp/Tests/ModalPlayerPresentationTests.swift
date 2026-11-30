import XCTest
@testable import Neiro

@MainActor
final class ModalPlayerPresentationTests: XCTestCase {
    private let sourceFrame = CGRect(x: 10, y: 700, width: 370, height: 64)

    func testSharingRetainsStoppedPlayerUntilShareSheetHasActuallyDismissed() async throws {
        let presentation = try await expandedPresentation()
        var children = PlayerChildPresentations()
        children.shareURL = try XCTUnwrap(URL(string: "https://www.asmr.one/work/RJ123456"))
        presentation.setChildPresented(children.isPresented)
        presentation.playbackStopped()
        XCTAssertTrue(presentation.isPresented)
        XCTAssertTrue(presentation.isDismissing)
        XCTAssertTrue(presentation.childPresented)

        children.shareURL = nil
        XCTAssertTrue(presentation.isPresented, "绑定先清空不能提前拆除仍在退出的分享 sheet")
        presentation.setChildPresented(children.isPresented)
        XCTAssertFalse(presentation.isPresented)
        presentation.coverDidDismiss()
    }

    func testMiniInteractionAndAccessibilityStayBlockedUntilModalCoverIsGone() {
        let presentation = ModalPlayerPresentation()
        func miniAllowed() -> Bool {
            presentation.coordinator.allowsMiniPlayerInteraction(blocked: presentation.isPresented || presentation.isDismissing)
        }
        XCTAssertTrue(miniAllowed())
        XCTAssertFalse(presentation.coordinator.allowsMiniPlayerInteraction(blocked: true), "浮层或键盘遮挡")
        presentation.present(hasCurrentTrack: true, sourceFrame: sourceFrame)
        XCTAssertEqual(presentation.coordinator.phase, .mini)
        XCTAssertFalse(miniAllowed(), "透明 cover 正在建立时来源副本不可再激活")
        presentation.coverDidAppear(hasCurrentTrack: true)
        XCTAssertFalse(miniAllowed())
        presentation.playbackStopped()
        XCTAssertFalse(miniAllowed(), "源 mini 渐显后仍需等真实 cover 退出")
        presentation.coverDidDismiss()
        XCTAssertTrue(miniAllowed())
    }

    func testActivationWaitsForValidSourceInsteadOfGuessingAnOrigin() {
        let presentation = ModalPlayerPresentation()
        presentation.present(hasCurrentTrack: true, sourceFrame: nil)
        XCTAssertFalse(presentation.isPresented)
        XCTAssertTrue(presentation.isWaitingForSourceFrame)
        presentation.sourceDidLayout(.zero, hasCurrentTrack: true)
        XCTAssertFalse(presentation.isPresented)
        presentation.sourceDidLayout(sourceFrame, hasCurrentTrack: true)
        XCTAssertTrue(presentation.isPresented)
        XCTAssertEqual(presentation.sourceWindowFrame, sourceFrame)
        XCTAssertEqual(presentation.coordinator.phase, .mini)
        presentation.playbackStopped()
    }

    func testOpeningFrameFreezesOnlyUntilExpansionCompletes() async throws {
        let presentation = ModalPlayerPresentation()
        presentation.coordinator.reduceMotion = true
        presentation.present(hasCurrentTrack: true, sourceFrame: sourceFrame)
        presentation.coverDidAppear(hasCurrentTrack: true)
        let moved = sourceFrame.offsetBy(dx: 20, dy: 100)
        presentation.sourceDidLayout(moved, hasCurrentTrack: true)
        presentation.present(hasCurrentTrack: true, sourceFrame: sourceFrame.offsetBy(dx: 30, dy: 200))
        XCTAssertEqual(presentation.sourceWindowFrame, sourceFrame)
        XCTAssertEqual(presentation.latestReturnWindowFrame, moved)
        try await waitForPhase(.expanded, in: presentation)
        XCTAssertEqual(presentation.sourceWindowFrame, moved)
        presentation.playbackStopped()
        presentation.coverDidDismiss()
        XCTAssertNil(presentation.sourceWindowFrame)
    }

    func testRotationUsesCurrentSourceForDragAndCollapseWithoutWaitingForLayoutCallback() async throws {
        var currentFrame: CGRect? = sourceFrame
        let presentation = ModalPlayerPresentation(sourceFrameProvider: { currentFrame })
        presentation.coordinator.reduceMotion = true
        presentation.present(hasCurrentTrack: true, sourceFrame: sourceFrame)
        presentation.coverDidAppear(hasCurrentTrack: true)
        try await waitForPhase(.expanded, in: presentation)

        let landscape = CGRect(x: 10, y: 318, width: 780, height: 64)
        currentFrame = landscape
        presentation.coordinator.updateVerticalDrag(effectiveY: 80, screenHeight: 390)
        XCTAssertEqual(presentation.sourceWindowFrame, landscape)
        presentation.coordinator.collapse()
        let destination = try XCTUnwrap(PlayerTransitionGeometry(
            canvasSize: CGSize(width: 800, height: 390),
            canvasWindowFrame: CGRect(x: 0, y: 0, width: 800, height: 390),
            source: presentation.transitionSource, progress: 0))
        // 落点卡片保持画布全屏尺寸，顶部对准横屏 Mini 来源；卷帘压缩会留下 382 与 64 的高度差。
        XCTAssertEqual(destination.cardFrame, CGRect(x: 10, y: 318, width: 780,
                                                     height: 390 - MiniPlayer.bottomSpacing))
        try await waitForPhase(.mini, in: presentation)
        presentation.playerPhaseChanged()
        XCTAssertTrue(presentation.isDismissing)
        XCTAssertEqual(presentation.sourceWindowFrame, landscape)
        presentation.coverDidDismiss()
    }

    func testChildReturnAndPendingDismissalKeepReceivingRealLayoutUpdates() async throws {
        let presentation = try await expandedPresentation()
        presentation.setChildPresented(true)
        let movedSheet = CGRect(x: 160, y: 430, width: 480, height: 64)
        presentation.sourceDidLayout(movedSheet, hasCurrentTrack: true)
        presentation.setChildPresented(false)
        XCTAssertEqual(presentation.sourceWindowFrame, movedSheet)
        presentation.dismissCover()
        let movedAgain = movedSheet.offsetBy(dx: 12, dy: 36)
        presentation.sourceDidLayout(movedAgain, hasCurrentTrack: true)
        XCTAssertEqual(presentation.sourceWindowFrame, movedAgain)
        presentation.coverDidDismiss()
    }

    func testStopCancelsActivationWaitingForSourceLayout() {
        let presentation = ModalPlayerPresentation()
        presentation.present(hasCurrentTrack: true, sourceFrame: nil)
        presentation.playbackStopped()
        presentation.sourceDidLayout(sourceFrame, hasCurrentTrack: true)
        XCTAssertFalse(presentation.isPresented)
        XCTAssertFalse(presentation.isWaitingForSourceFrame)
    }
    func testPresentationRequiresTrackAndWaitsForCoverBeforeExpanding() {
        let presentation = ModalPlayerPresentation()
        presentation.present(hasCurrentTrack: false, sourceFrame: sourceFrame)
        XCTAssertFalse(presentation.isPresented)

        presentation.present(hasCurrentTrack: true, sourceFrame: sourceFrame)
        XCTAssertTrue(presentation.isPresented)
        XCTAssertEqual(presentation.coordinator.phase, .mini)
        presentation.coverDidAppear(hasCurrentTrack: true)
        XCTAssertEqual(presentation.coordinator.phase, .expanding)
        presentation.playbackStopped()
    }

    func testRepeatedActivationKeepsOnePresentationAndCoordinator() {
        let presentation = ModalPlayerPresentation()
        let coordinator = presentation.coordinator
        presentation.present(hasCurrentTrack: true, sourceFrame: sourceFrame)
        presentation.coverDidAppear(hasCurrentTrack: true)
        presentation.present(hasCurrentTrack: true, sourceFrame: sourceFrame)
        presentation.coverDidAppear(hasCurrentTrack: true)

        XCTAssertTrue(presentation.isPresented)
        XCTAssertTrue(presentation.coordinator === coordinator)
        XCTAssertEqual(coordinator.phase, .expanding)
        presentation.playbackStopped()
    }

    func testDismissalBlocksReentryUntilSystemCoverFinishes() {
        let presentation = ModalPlayerPresentation()
        presentation.present(hasCurrentTrack: true, sourceFrame: sourceFrame)
        presentation.dismissCover()
        presentation.present(hasCurrentTrack: true, sourceFrame: sourceFrame)
        XCTAssertFalse(presentation.isPresented)
        XCTAssertTrue(presentation.isDismissing)

        presentation.coverDidDismiss()
        presentation.present(hasCurrentTrack: true, sourceFrame: sourceFrame)
        XCTAssertTrue(presentation.isPresented)
        XCTAssertFalse(presentation.isDismissing)
        XCTAssertEqual(presentation.coordinator.phase, .mini)
        presentation.playbackStopped()
    }

    func testStopBeforeCoverAppearsCannotActivateLate() {
        let presentation = ModalPlayerPresentation()
        presentation.present(hasCurrentTrack: true, sourceFrame: sourceFrame)
        presentation.playbackStopped()
        presentation.coverDidAppear(hasCurrentTrack: true)
        XCTAssertFalse(presentation.isPresented)
        XCTAssertEqual(presentation.coordinator.phase, .mini)
    }

    func testStopDuringExpansionCancelsItsDelayedCompletion() async throws {
        let presentation = ModalPlayerPresentation()
        presentation.coordinator.reduceMotion = true
        presentation.present(hasCurrentTrack: true, sourceFrame: sourceFrame)
        presentation.coverDidAppear(hasCurrentTrack: true)
        presentation.playbackStopped()
        try await Task.sleep(for: .milliseconds(260))
        XCTAssertFalse(presentation.isPresented)
        XCTAssertEqual(presentation.coordinator.phase, .mini)
        XCTAssertEqual(presentation.coordinator.cardProgress, 0)
    }

    func testLyricsDismissalReturnsToPlayerBeforeClosingCover() async throws {
        let presentation = try await expandedPresentation()
        presentation.coordinator.openLyrics()
        try await waitForPhase(.lyricsFullscreen, in: presentation)
        presentation.coordinator.dismissPlayer()
        presentation.playerPhaseChanged()
        XCTAssertTrue(presentation.isPresented)
        try await waitForPhase(.expanded, in: presentation)
        presentation.playerPhaseChanged()
        XCTAssertTrue(presentation.isPresented)

        presentation.coordinator.dismissPlayer()
        presentation.playerPhaseChanged()
        XCTAssertTrue(presentation.isPresented)
        try await waitForPhase(.mini, in: presentation)
        presentation.playerPhaseChanged()
        XCTAssertFalse(presentation.isPresented)
    }

    func testVerticalDragCancellationKeepsCoverAndCompletedDragClosesIt() async throws {
        let presentation = try await expandedPresentation()
        let coordinator = presentation.coordinator
        coordinator.updateVerticalDrag(effectiveY: 35, screenHeight: 800)
        coordinator.endVerticalDrag(effectiveY: 35, screenHeight: 800, effectivePredictedY: 40)
        presentation.playerPhaseChanged()
        XCTAssertTrue(presentation.isPresented)
        XCTAssertEqual(coordinator.phase, .expanded)
        XCTAssertEqual(coordinator.cardProgress, 1)

        coordinator.updateVerticalDrag(effectiveY: 120, screenHeight: 800)
        coordinator.endVerticalDrag(effectiveY: 120, screenHeight: 800, effectivePredictedY: 150)
        try await waitForPhase(.mini, in: presentation)
        presentation.playerPhaseChanged()
        XCTAssertFalse(presentation.isPresented)
    }

    func testHorizontalDismissalClosesOnlyItsCover() async throws {
        let parent = try await expandedPresentation()
        let child = try await expandedPresentation()
        child.coordinator.updateHorizontalDrag(dragWidth: 90, screenWidth: 390)
        child.coordinator.endHorizontalDrag(dragWidth: 90, screenWidth: 390, predictedWidth: 120)
        try await waitForPhase(.mini, in: child)
        child.playerPhaseChanged()
        child.coverDidDismiss()

        XCTAssertFalse(child.isPresented)
        XCTAssertTrue(parent.isPresented)
        XCTAssertEqual(parent.coordinator.phase, .expanded)
        XCTAssertEqual(parent.coordinator.cardProgress, 1)
        parent.playbackStopped()
    }

    func testNestedPlayerDoesNotResetParentLyricsContext() async throws {
        let parent = try await expandedPresentation()
        parent.coordinator.openLyrics()
        try await waitForPhase(.lyricsFullscreen, in: parent)
        let child = try await expandedPresentation()
        XCTAssertFalse(parent.coordinator === child.coordinator)

        child.coordinator.collapse()
        try await waitForPhase(.mini, in: child)
        child.playerPhaseChanged()
        child.coverDidDismiss()
        XCTAssertTrue(parent.isPresented)
        XCTAssertEqual(parent.coordinator.phase, .lyricsFullscreen)
        XCTAssertEqual(parent.coordinator.lyricsPresentationProgress, 0)
        parent.playbackStopped()
    }

    func testStopPreservesChildDetailUntilUserClosesIt() async throws {
        let presentation = try await expandedPresentation()
        presentation.setChildPresented(true)
        presentation.playbackStopped()
        presentation.playerPhaseChanged()
        XCTAssertTrue(presentation.isPresented)
        XCTAssertTrue(presentation.childPresented)
        XCTAssertTrue(presentation.isDismissing)
        XCTAssertEqual(presentation.coordinator.phase, .mini)

        presentation.coverDidAppear(hasCurrentTrack: false)
        XCTAssertTrue(presentation.isPresented)
        presentation.setChildPresented(false)
        XCTAssertFalse(presentation.isPresented)
    }

    func testRestartInsideRetainedDetailCancelsDeferredDismissal() async throws {
        let presentation = try await expandedPresentation()
        presentation.setChildPresented(true)
        presentation.playbackStopped()
        presentation.playbackBecameAvailable()
        XCTAssertTrue(presentation.isPresented)
        XCTAssertFalse(presentation.isDismissing)
        let resized = try XCTUnwrap(PlayerTransitionGeometry(
            canvasSize: CGSize(width: 800, height: 390),
            canvasWindowFrame: CGRect(x: 0, y: 0, width: 800, height: 390),
            source: presentation.transitionSource, progress: presentation.coordinator.cardProgress))
        XCTAssertEqual(resized.mode, .fadeOnly)
        XCTAssertTrue(presentation.childPresented)
        try await waitForPhase(.expanded, in: presentation)

        presentation.setChildPresented(false)
        presentation.coverDidAppear(hasCurrentTrack: true)
        XCTAssertTrue(presentation.isPresented)
        XCTAssertEqual(presentation.coordinator.phase, .expanded)
        presentation.playbackStopped()
    }

    private func expandedPresentation() async throws -> ModalPlayerPresentation {
        let presentation = ModalPlayerPresentation()
        presentation.coordinator.reduceMotion = true
        presentation.present(hasCurrentTrack: true, sourceFrame: sourceFrame)
        presentation.coverDidAppear(hasCurrentTrack: true)
        try await waitForPhase(.expanded, in: presentation)
        return presentation
    }

    private func waitForPhase(_ phase: PlayerPresentationPhase, in presentation: ModalPlayerPresentation,
                              file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while presentation.coordinator.phase != phase && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(presentation.coordinator.phase, phase, file: file, line: line)
    }
}
