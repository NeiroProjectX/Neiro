import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class PlayerTransitionGeometryTests: XCTestCase {
    func testRootTransitionRetainsExistingGeometryAndFixedFullScreenCanvas() throws {
        let size = CGSize(width: 390, height: 800)
        let mini = try geometry(size: size, progress: 0)
        let middle = try geometry(size: size, progress: 0.5)
        let expanded = try geometry(size: size, progress: 1)
        // 整卡保持全屏尺寸，仅顶部按行程 728->0 做 1:1 位移；高度全程 792，不做卷帘压缩。
        let fullHeight = size.height - MiniPlayer.bottomSpacing
        XCTAssertEqual(mini.cardFrame, CGRect(x: 10, y: 728, width: 370, height: fullHeight))
        XCTAssertEqual(middle.cardFrame, CGRect(x: 10, y: 364, width: 370, height: fullHeight))
        XCTAssertEqual(expanded.cardFrame, CGRect(x: 10, y: 0, width: 370, height: fullHeight))
        XCTAssertEqual(mini.fullSize, expanded.fullSize)
        XCTAssertEqual(middle.fullSize, expanded.fullSize)
        XCTAssertEqual(expanded.verticalTravelDistance, 728)
    }

    func testModalAndRootUseIdenticalGeometryForMatchingSourceFrames() throws {
        let size = CGSize(width: 390, height: 800)
        let windowCanvas = CGRect(origin: CGPoint(x: 40, y: 47), size: size)
        let source = CGRect(x: 50, y: 775, width: 370, height: 64)
        for progress in stride(from: CGFloat(0), through: 1, by: 0.1) {
            let root = try geometry(size: size, progress: progress)
            let modal = try XCTUnwrap(PlayerTransitionGeometry(canvasSize: size,
                                                               canvasWindowFrame: windowCanvas,
                                                               source: .opening(source), progress: progress))
            XCTAssertEqual(modal.cardFrame, root.cardFrame)
            XCTAssertEqual(modal.fullSize, root.fullSize)
        }
    }

    func testCenteredSheetSourceConvertsFromItsActualWindowPosition() throws {
        let size = CGSize(width: 1024, height: 1320)
        let canvas = CGRect(origin: CGPoint(x: 0, y: 24), size: size)
        let source = CGRect(x: 260, y: 970, width: 504, height: 64)
        let mini = try XCTUnwrap(PlayerTransitionGeometry(canvasSize: size, canvasWindowFrame: canvas,
                                                          source: .opening(source), progress: 0))
        let middle = try XCTUnwrap(PlayerTransitionGeometry(canvasSize: size, canvasWindowFrame: canvas,
                                                            source: .opening(source), progress: 0.5))
        // 居中 sheet 来源同样保持整卡全屏尺寸：宽度取画布满宽，高度只由画布决定。
        let fullHeight = size.height - MiniPlayer.bottomSpacing
        XCTAssertEqual(mini.cardFrame, CGRect(x: 260, y: 946, width: 1004, height: fullHeight))
        XCTAssertEqual(middle.cardFrame, CGRect(x: 135, y: 473, width: 1004, height: fullHeight))
        XCTAssertEqual(middle.fullSize, CGSize(width: 1004, height: 1312))
        XCTAssertEqual(middle.verticalTravelDistance, 946)
    }

    func testModalWaitsForValidCanvasAndRejectsInvalidSource() {
        let size = CGSize(width: 390, height: 800)
        let source = CGRect(x: 10, y: 700, width: 370, height: 64)
        XCTAssertNil(PlayerTransitionGeometry(canvasSize: size, canvasWindowFrame: nil,
                                               source: .opening(source), progress: 0))
        XCTAssertNil(PlayerTransitionGeometry(canvasSize: size, canvasWindowFrame: CGRect(origin: .zero, size: size),
                                               source: .opening(.zero), progress: 0))
        XCTAssertNil(PlayerTransitionGeometry(canvasSize: .zero, canvasWindowFrame: nil,
                                               source: .root, progress: 0))
    }

    func testUnavailableReturnSourceFadesWithoutInventingAMiniPlayerPosition() throws {
        let size = CGSize(width: 800, height: 390)
        let canvas = CGRect(origin: .zero, size: size)
        let oldPortraitFrame = CGRect(x: 10, y: 728, width: 370, height: 64)
        let fullSize = CGSize(width: size.width - 20, height: size.height - MiniPlayer.bottomSpacing)
        // 来源不可用时不猜 Mini 落点：origin 取 full，无向下行程，行程按整屏高度供手势映射。
        for source in [CGRect?.none, oldPortraitFrame] {
            for progress in [CGFloat(0), 0.5, 1] {
                let geometry = try XCTUnwrap(PlayerTransitionGeometry(canvasSize: size, canvasWindowFrame: canvas,
                                                                       source: .returning(source), progress: progress))
                XCTAssertEqual(geometry.mode, .fadeOnly)
                XCTAssertEqual(geometry.fullSize, fullSize)
                // Mini 落点等于 origin（此处即 full），卡片全程保持全屏尺寸。
                XCTAssertEqual(geometry.miniFrame, CGRect(origin: CGPoint(x: 10, y: 0), size: fullSize))
                XCTAssertEqual(geometry.verticalTravelDistance, geometry.fullSize.height)
                // 整卡只做纵向位移：顶部 = full.minY + (1 - p) * verticalTravelDistance，高度恒为 fullSize.height。
                XCTAssertEqual(geometry.cardFrame,
                               CGRect(x: 10, y: (1 - progress) * geometry.verticalTravelDistance,
                                      width: fullSize.width, height: fullSize.height))
            }
        }
        XCTAssertNil(PlayerTransitionGeometry(canvasSize: size, canvasWindowFrame: canvas,
                                               source: .opening(oldPortraitFrame), progress: 0))
    }

    func testEverySourceRejectsNonFiniteAndUndersizedCanvasBeforeConstructingRects() {
        let invalidSizes = [
            CGSize.zero,
            CGSize(width: -1, height: 800), CGSize(width: 390, height: -1),
            CGSize(width: 0, height: 800), CGSize(width: 390, height: 0),
            CGSize(width: 0.001, height: 800), CGSize(width: 20, height: 800),
            CGSize(width: 390, height: 0.001), CGSize(width: 390, height: MiniPlayer.bottomSpacing),
            CGSize(width: 390, height: MiniPlayer.occupiedHeight.nextDown),
            CGSize(width: CGFloat.nan, height: 800), CGSize(width: 390, height: CGFloat.nan),
            CGSize(width: CGFloat.infinity, height: 800), CGSize(width: 390, height: CGFloat.infinity),
            CGSize(width: -CGFloat.infinity, height: 800), CGSize(width: 390, height: -CGFloat.infinity)
        ]
        let source = CGRect(x: 10, y: 700, width: 370, height: 64)
        let sources: [PlayerTransitionGeometry.Source] = [.root, .opening(source), .returning(source), .returning(nil)]
        let windowFrame = CGRect(x: 0, y: 0, width: 390, height: 800)
        for size in invalidSizes {
            for source in sources {
                for progress in [CGFloat(0), 0.5, 1] {
                    XCTAssertNil(PlayerTransitionGeometry(canvasSize: size, canvasWindowFrame: windowFrame,
                                                         source: source, progress: progress), "Invalid canvas: \(size)")
                }
            }
        }
    }

    func testSmallestUsableHeightRetainsMatchingRootAndModalGeometry() throws {
        let size = CGSize(width: 21, height: MiniPlayer.occupiedHeight)
        let windowFrame = CGRect(origin: .zero, size: size)
        let source = CGRect(x: 10, y: 0, width: 1, height: MiniPlayer.visualHeight)
        for progress in [CGFloat(0), 0.5, 1] {
            let root = try geometry(size: size, progress: progress)
            // 卡片恒为可用的最大全屏尺寸；顶部按 (1 - p) * 行程整体下移，只有 p = 1 才停在 Mini 位。
            XCTAssertEqual(root.cardFrame.size, CGSize(width: size.width - 20,
                                                       height: size.height - MiniPlayer.bottomSpacing))
            XCTAssertEqual(root.cardFrame.origin,
                           CGPoint(x: source.minX, y: (1 - progress) * root.verticalTravelDistance))
            XCTAssertEqual(root.fullSize, root.cardFrame.size)
            XCTAssertEqual(root.verticalTravelDistance, size.height - MiniPlayer.bottomSpacing)
            for kind in [PlayerTransitionGeometry.Source.opening(source), .returning(source)] {
                let modal = try XCTUnwrap(PlayerTransitionGeometry(canvasSize: size, canvasWindowFrame: windowFrame,
                                                                   source: kind, progress: progress))
                XCTAssertEqual(modal.cardFrame, root.cardFrame)
                XCTAssertEqual(modal.fullSize, root.fullSize)
                XCTAssertEqual(modal.verticalTravelDistance, root.verticalTravelDistance)
            }
        }
    }

    func testSourceAboveCanvasKeepsMeasuredAnchorAndUsableDismissDistance() async throws {
        let size = CGSize(width: 390, height: 800)
        let source = CGRect(x: 10, y: -20, width: 370, height: 64)
        let geometry = try XCTUnwrap(PlayerTransitionGeometry(
            canvasSize: size, canvasWindowFrame: CGRect(origin: .zero, size: size),
            source: .opening(source), progress: 0))
        XCTAssertEqual(geometry.mode, .anchored)
        // 无向下行程时实测锚点作为回程落点保留，卡片按整屏高度整体下移（p = 0 时顶部落在下沿）。
        XCTAssertEqual(geometry.miniFrame, source)
        XCTAssertEqual(geometry.cardFrame.origin, CGPoint(x: source.minX, y: geometry.verticalTravelDistance))
        XCTAssertEqual(geometry.cardFrame.height, geometry.fullSize.height)
        XCTAssertEqual(geometry.verticalTravelDistance, geometry.fullSize.height)

        let coordinator = PlayerPresentationCoordinator()
        coordinator.reduceMotion = true
        coordinator.expand()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while (coordinator.phase != .expanded || coordinator.isAnimating) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(coordinator.phase, .expanded)
        coordinator.updateVerticalDrag(effectiveY: 100, screenHeight: geometry.verticalTravelDistance)
        XCTAssertLessThan(coordinator.cardProgress, 1)
        coordinator.endVerticalDrag(effectiveY: 100, screenHeight: geometry.verticalTravelDistance,
                                    effectivePredictedY: 100)
        XCTAssertEqual(coordinator.phase, .dismissingVertical)
        coordinator.resetAfterPlaybackStopped()
    }

    func testRectValidationRejectsNegativeRawDimensions() {
        XCTAssertFalse(PlayerTransitionGeometry.isValid(CGRect(x: 10, y: 10, width: -20, height: 64)))
        XCTAssertFalse(PlayerTransitionGeometry.isValid(CGRect(x: 10, y: 10, width: 20, height: -64)))
    }

    func testCanvasReadyArrivesOncePerActualAppearance() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let laidOut = expectation(description: "Canvas was laid out in its window")
        let ready = expectation(description: "Canvas appearance completed")
        let readyAgain = expectation(description: "Canvas appeared again after another controller")
        var receivedFrame: CGRect?
        var readyCount = 0
        let observer = PlayerTransitionCanvasObserver(onFrame: { frame in
            if receivedFrame == nil { laidOut.fulfill() }
            receivedFrame = frame
        }, onReady: {
            XCTAssertNotNil(receivedFrame)
            readyCount += 1
            if readyCount == 1 { ready.fulfill() }
            else if readyCount == 2 { readyAgain.fulfill() }
            else { XCTFail("Readiness was delivered more than once for an appearance") }
        })
        let host = UIHostingController(rootView: observer)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        await fulfillment(of: [laidOut, ready], timeout: 3)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        await Task.yield()
        XCTAssertEqual(readyCount, 1)
        let coveringController = UIViewController()
        coveringController.modalPresentationStyle = .fullScreen
        await withCheckedContinuation { continuation in
            host.present(coveringController, animated: false) { continuation.resume() }
        }
        await withCheckedContinuation { continuation in
            coveringController.dismiss(animated: false) { continuation.resume() }
        }
        await fulfillment(of: [readyAgain], timeout: 3)
        XCTAssertEqual(readyCount, 2)
    }

    func testSourceAnchorReadsCurrentWindowPositionAfterSheetMoves() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.frame = CGRect(x: 0, y: 0, width: 1024, height: 1366)
        window.rootViewController = root
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let sheet = UIView(frame: CGRect(x: 200, y: 400, width: 624, height: 700))
        let mini = UIView(frame: CGRect(x: 10, y: 620, width: 604, height: 64))
        root.view.addSubview(sheet)
        sheet.addSubview(mini)
        let anchor = PlayerTransitionSourceAnchor()
        anchor.view = mini
        let initial = try XCTUnwrap(anchor.windowFrame)
        sheet.frame.origin.y += 80
        XCTAssertEqual(anchor.windowFrame, initial.offsetBy(dx: 0, dy: 80))
    }

    func testTransparentCoverOverSheetBecomesReadyAndKeepsParentSheet() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let sheetReady = expectation(description: "Parent sheet appeared")
        let sourceReady = expectation(description: "MiniPlayer source has a window frame")
        let coverReady = expectation(description: "Transparent player canvas is ready")
        let coverClosed = expectation(description: "Player cover dismissed")
        let resizedCanvas = expectation(description: "Cover canvas received the resized window")
        let sourceAnchor = PlayerTransitionSourceAnchor()
        let presentation = ModalPlayerPresentation(sourceFrameProvider: { sourceAnchor.windowFrame })
        var didReportSheet = false
        var didReportSource = false
        var originalCanvasSize: CGSize?
        var awaitingResize = false
        var canvasFrame: CGRect?
        let probe = PlayerTransitionSheetProbe(
            presentation: presentation,
            sourceAnchor: sourceAnchor,
            onSheetReady: {
                if !didReportSheet {
                    didReportSheet = true
                    sheetReady.fulfill()
                }
            },
            onSourceReady: { frame in
                presentation.sourceDidLayout(frame, hasCurrentTrack: true)
                if !didReportSource {
                    didReportSource = true
                    sourceReady.fulfill()
                }
            },
            onFrame: { frame in
                canvasFrame = frame
                if awaitingResize, frame.size != originalCanvasSize {
                    awaitingResize = false
                    resizedCanvas.fulfill()
                }
            },
            onReady: {
                XCTAssertNotNil(canvasFrame)
                presentation.coverDidAppear(hasCurrentTrack: true)
                coverReady.fulfill()
            },
            onDismiss: { coverClosed.fulfill() })
        let host = UIHostingController(rootView: probe)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        await fulfillment(of: [sheetReady, sourceReady], timeout: 3)
        let parentSheet = try XCTUnwrap(host.presentedViewController)
        presentation.present(hasCurrentTrack: true, sourceFrame: try XCTUnwrap(sourceAnchor.windowFrame))
        await fulfillment(of: [coverReady], timeout: 3)
        XCTAssertTrue(presentation.isPresented)
        XCTAssertNotEqual(presentation.coordinator.phase, .mini)
        XCTAssertTrue(host.presentedViewController === parentSheet)
        XCTAssertNotNil(sourceAnchor.windowFrame)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while presentation.coordinator.phase != .expanded && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(presentation.coordinator.phase, .expanded)
        originalCanvasSize = try XCTUnwrap(canvasFrame).size
        awaitingResize = true
        window.frame = CGRect(x: 0, y: 0, width: 800, height: 390)
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        await fulfillment(of: [resizedCanvas], timeout: 3)
        let resizedFrame = try XCTUnwrap(canvasFrame)
        let currentSource = try XCTUnwrap(sourceAnchor.windowFrame)
        let returning = try XCTUnwrap(PlayerTransitionGeometry(canvasSize: resizedFrame.size,
                                                               canvasWindowFrame: resizedFrame,
                                                               source: presentation.transitionSource, progress: 0))
        XCTAssertEqual(returning.fullSize, CGSize(width: resizedFrame.width - 20,
                                                 height: resizedFrame.height - MiniPlayer.bottomSpacing))
        if currentSource.intersects(resizedFrame) {
            XCTAssertEqual(returning.mode, .anchored)
            // 收起落点：卡片顶部与实测来源顶部对齐，尺寸保持画布全屏大小。
            XCTAssertEqual(returning.cardFrame.origin,
                           currentSource.offsetBy(dx: -resizedFrame.minX, dy: -resizedFrame.minY).origin)
            XCTAssertEqual(returning.cardFrame.size, returning.fullSize)
        } else {
            XCTAssertEqual(returning.mode, .fadeOnly)
        }
        presentation.dismissCover()
        await fulfillment(of: [coverClosed], timeout: 3)
        XCTAssertTrue(host.presentedViewController === parentSheet)
        XCTAssertNil(parentSheet.presentedViewController)
    }

    private func geometry(size: CGSize, progress: CGFloat) throws -> PlayerTransitionGeometry {
        try XCTUnwrap(PlayerTransitionGeometry(canvasSize: size, canvasWindowFrame: nil,
                                               source: .root, progress: progress))
    }
}

private struct PlayerTransitionSheetProbe: View {
    let presentation: ModalPlayerPresentation
    let sourceAnchor: PlayerTransitionSourceAnchor
    let onSheetReady: () -> Void
    let onSourceReady: (CGRect) -> Void
    let onFrame: (CGRect) -> Void
    let onReady: () -> Void
    let onDismiss: () -> Void
    @State private var showSheet = false

    var body: some View {
        Color.clear
            .sheet(isPresented: $showSheet) {
                VStack {
                    Spacer()
                    Color.clear
                        .frame(height: MiniPlayer.visualHeight)
                        .background(PlayerTransitionSourceReader(anchor: sourceAnchor, onReady: onSourceReady))
                }
                    .padding(.horizontal, 10)
                    .padding(.bottom, MiniPlayer.bottomSpacing)
                    .onAppear(perform: onSheetReady)
                    .fullScreenCover(isPresented: Binding(
                        get: { presentation.isPresented },
                        set: { if !$0 { presentation.dismissCover() } }
                    ), onDismiss: {
                        presentation.coverDidDismiss()
                        onDismiss()
                    }) {
                        PlayerTransitionCanvasObserver(onFrame: onFrame, onReady: onReady)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .opacity(0)
                            .presentationBackground(.clear)
                    }
            }
            .task { showSheet = true }
    }
}
