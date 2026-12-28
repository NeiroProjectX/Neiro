import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class PlayerTransitionVisibilityTests: XCTestCase {
    private let steps: [CGFloat] = [0, 0.05, 0.1, 0.18, 0.3, 0.48, 1]
    private let canvas = CGSize(width: 390, height: 800)

    // 三条曲线（PlayerCardTransitionHost.swift）：backdrop = p、card = smoothstep(0.04, 0.48, p)、
    // mini = 1 - smoothstep(0.10, 0.40, p)，均乘 (1 - horizontal)；本用例守其呈现态一致性、可逆、端点、单调与值域。
    func testMiniAndCardOpacityUseOneSharedReversibleCurveInEveryPresentationPhase() {
        let coordinator = PlayerPresentationCoordinator()
        let expected = steps.map { PlayerTransitionVisibility(cardProgress: $0, horizontalProgress: 0).miniOpacity }
        for changePhase in [{}, { coordinator.expand() }, { coordinator.collapse() }, { coordinator.resetAfterPlaybackStopped() }] {
            changePhase()
            XCTAssertEqual(steps.map { coordinator.miniPlayerOpacity(cardProgress: $0, horizontalProgress: 0) }, expected)
            XCTAssertEqual(steps.reversed().map { coordinator.miniPlayerOpacity(cardProgress: $0, horizontalProgress: 0) },
                           Array(expected.reversed()))
        }
        let smoothstep: (CGFloat, CGFloat, CGFloat) -> CGFloat = { PlayerCardTransitionHost.smoothstep($0, $1, $2) }
        for p in steps {
            let visibility = PlayerTransitionVisibility(cardProgress: p, horizontalProgress: 0)
            XCTAssertEqual(visibility.backdropOpacity, p, accuracy: 0.0001)
            XCTAssertEqual(visibility.cardOpacity, smoothstep(0.04, 0.48, p), accuracy: 0.0001)
            XCTAssertEqual(visibility.miniOpacity, 1 - smoothstep(0.10, 0.40, p), accuracy: 0.0001)
            for value in [visibility.cardOpacity, visibility.backdropOpacity, visibility.miniOpacity] {
                XCTAssertGreaterThanOrEqual(value, 0)
                XCTAssertLessThanOrEqual(value, 1)
            }
        }
        // 端点精确：展开态（p = 1）卡片与底板全实、Mini 全隐；收起态（p = 0）两者全隐、Mini 全实。
        let expanded = PlayerTransitionVisibility(cardProgress: 1, horizontalProgress: 0)
        XCTAssertEqual(expanded.cardOpacity, 1, accuracy: 0.0001)
        XCTAssertEqual(expanded.backdropOpacity, 1, accuracy: 0.0001)
        XCTAssertEqual(expanded.miniOpacity, 0, accuracy: 0.0001)
        let collapsed = PlayerTransitionVisibility(cardProgress: 0, horizontalProgress: 0)
        XCTAssertEqual(collapsed.cardOpacity, 0, accuracy: 0.0001)
        XCTAssertEqual(collapsed.backdropOpacity, 0, accuracy: 0.0001)
        XCTAssertEqual(collapsed.miniOpacity, 1, accuracy: 0.0001)
        // 单调性：卡片与底板随 p 单调不减，Mini 随 p 单调不增。
        let ascending = stride(from: CGFloat(0), through: 1, by: 0.05).map {
            PlayerTransitionVisibility(cardProgress: $0, horizontalProgress: 0)
        }
        for (lower, upper) in zip(ascending, ascending.dropFirst()) {
            XCTAssertLessThanOrEqual(lower.cardOpacity, upper.cardOpacity + 0.0001)
            XCTAssertLessThanOrEqual(lower.backdropOpacity, upper.backdropOpacity + 0.0001)
            XCTAssertGreaterThanOrEqual(lower.miniOpacity, upper.miniOpacity - 0.0001)
        }
    }

    func testIntermediateFramesDoNotLeaveAnOpaquePlateOverRootOrModalMini() throws {
        for scheme in [ColorScheme.light, .dark] {
            for modal in [false, true] {
                for p in steps {
                    let geometry = try geometry(progress: p, modal: modal)
                    let image = try render(progress: p, geometry: geometry, scheme: scheme)
                    if p == 0 {
                        let mini = try pixel(image, at: CGPoint(x: geometry.miniFrame.midX, y: geometry.miniFrame.midY))
                        assertRGB(mini, equals: [0, 1, 0])
                        let aboveMini = try pixel(image, at: CGPoint(x: geometry.miniFrame.midX, y: geometry.miniFrame.minY - 10))
                        assertRGB(aboveMini, equals: [0, 0, 1])
                    } else {
                        let sampled = try pixel(image, at: CGPoint(x: geometry.cardFrame.midX, y: geometry.cardFrame.minY + 24))
                        let visibility = PlayerTransitionVisibility(cardProgress: p, horizontalProgress: 0)
                        let alpha = visibility.cardOpacity
                        let plate = visibility.backdropOpacity
                        let base: [CGFloat] = scheme == .light ? [1, 1, 1] : [0.16, 0.16, 0.17]
                        // 底板层走 backdropOpacity、卡片层走 cardOpacity，两层各有自己的 alpha；
                        // 红色内容、底板及阴影必须一起淡入，不能在半透明内容后留下实色底板。
                        let expected: [CGFloat] = [
                            alpha + (1 - alpha) * plate * base[0],
                            (1 - alpha) * plate * base[1],
                            (1 - alpha) * (plate * base[2] + 1 - plate)
                        ]
                        assertRGB(sampled, equals: expected)
                    }
                }
            }
        }
    }

    private func waitFor(_ expected: PlayerPresentationPhase, on coordinator: PlayerPresentationCoordinator,
                         timeout: Duration = .seconds(3)) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while (coordinator.phase != expected || coordinator.isAnimating) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(coordinator.phase, expected)
        XCTAssertFalse(coordinator.isAnimating)
    }

    func testCancelledDragAndInterruptedBounceKeepTheSameIntermediateVisibility() async throws {
        let coordinator = PlayerPresentationCoordinator()
        coordinator.reduceMotion = true
        coordinator.expand()
        try await waitFor(.expanded, on: coordinator)
        coordinator.updateVerticalDrag(effectiveY: 560, screenHeight: 800)
        XCTAssertEqual(coordinator.cardProgress, 0.3, accuracy: 0.0001)
        let before = coordinator.miniPlayerOpacity(cardProgress: 0.3, horizontalProgress: 0)
        coordinator.endVerticalDrag(effectiveY: 40, screenHeight: 800, effectivePredictedY: 40)
        XCTAssertTrue(coordinator.isBouncing)
        XCTAssertEqual(coordinator.miniPlayerOpacity(cardProgress: 0.3, horizontalProgress: 0), before)
        coordinator.updateVerticalDrag(effectiveY: 656, screenHeight: 800)
        XCTAssertFalse(coordinator.isBouncing)
        // Mini 淡入按 smoothstep(0.10, 0.40, p) 曲线取公式值。
        XCTAssertEqual(coordinator.miniPlayerOpacity(cardProgress: 0.18, horizontalProgress: 0),
                       1 - PlayerCardTransitionHost.smoothstep(0.10, 0.40, 0.18), accuracy: 0.0001)
        coordinator.cancelInteractiveGestureAndRestoreExpanded()
        for p in steps {
            XCTAssertEqual(coordinator.miniPlayerOpacity(cardProgress: p, horizontalProgress: 0),
                           PlayerTransitionVisibility(cardProgress: p, horizontalProgress: 0).miniOpacity)
        }
        coordinator.resetAfterPlaybackStopped()
    }

    func testHorizontalAndUnavailableSourceFadeLeaveNoBackdropAfterHandoff() throws {
        for p in steps {
            for horizontal in [CGFloat(0), 0.05, 0.14, 0.32, 0.5, 0.65, 0.78, 0.90, 1] {
                let anchored = PlayerTransitionVisibility(cardProgress: p, horizontalProgress: horizontal)
                let fading = PlayerTransitionVisibility(cardProgress: p, horizontalProgress: horizontal, mode: .fadeOnly)
                // 底板 = p * 横向掩码；Mini 同步取纵向临底与横向淡入的较大值，平滑交接不留空白。
                let horizontalMask = 1 - PlayerCardTransitionHost.smoothstep(0, 0.65, horizontal)
                let verticalMini = 1 - PlayerCardTransitionHost.smoothstep(0.10, 0.40, p)
                let horizontalMini = PlayerCardTransitionHost.smoothstep(0.14, 0.78, horizontal)
                XCTAssertEqual(anchored.backdropOpacity, p * horizontalMask, accuracy: 0.0001)
                XCTAssertEqual(anchored.miniOpacity, max(verticalMini, horizontalMini), accuracy: 0.0001)
                XCTAssertEqual(fading.cardOpacity, fading.backdropOpacity)
                if horizontal >= 0.65 {
                    XCTAssertEqual(anchored.backdropOpacity, 0)
                    XCTAssertGreaterThan(anchored.miniOpacity, 0.75)
                }
                if horizontal >= 0.90 {
                    // 横扫卡片退场完成：底板与卡片全隐，根页与模态 Mini 上方不再留实色板。
                    XCTAssertEqual(anchored.cardOpacity, 0)
                }
                if horizontal >= 0.78 {
                    XCTAssertEqual(anchored.miniOpacity, 1, accuracy: 0.0001)
                }
            }
        }
        let fading = try XCTUnwrap(PlayerTransitionGeometry(canvasSize: canvas,
            canvasWindowFrame: CGRect(origin: .zero, size: canvas), source: .returning(nil), progress: 0.1))
        let image = try render(progress: 0.1, geometry: fading, scheme: .light, showMini: false)
        assertRGB(try pixel(image, at: CGPoint(x: fading.cardFrame.midX, y: fading.cardFrame.minY + 24)),
                  equals: [0.19, 0.09, 0.90])
    }

    func testHorizontalSwipeCrossFadesMiniWithoutBlankGapAndReversesCleanly() {
        let coordinator = PlayerPresentationCoordinator()
        // 轻微左缘触碰不提前闪出 Mini 条。
        XCTAssertEqual(coordinator.miniPlayerOpacity(cardProgress: 1, horizontalProgress: 0.05), 0, accuracy: 0.0001)

        // 右滑过程中 Mini 单调柔和淡入，大卡完全隐去前已经开始显现。
        let samples = stride(from: CGFloat(0), through: 1, by: 0.04).map {
            (h: $0, vis: PlayerTransitionVisibility(cardProgress: 1, horizontalProgress: $0),
             coordOpacity: coordinator.miniPlayerOpacity(cardProgress: 1, horizontalProgress: $0))
        }
        for (lower, upper) in zip(samples, samples.dropFirst()) {
            XCTAssertLessThanOrEqual(lower.vis.miniOpacity, upper.vis.miniOpacity + 0.0001)
            XCTAssertEqual(upper.coordOpacity, upper.vis.miniOpacity, accuracy: 0.0001)
        }
        let handoff = PlayerTransitionVisibility(cardProgress: 1, horizontalProgress: 0.90)
        XCTAssertEqual(handoff.cardOpacity, 0, accuracy: 0.0001)
        XCTAssertEqual(handoff.miniOpacity, 1, accuracy: 0.0001)

        // 右滑中途归零可柔和退回全屏态；归位 .mini（cardProgress = 0, horizontalProgress = 0）时无跳变。
        XCTAssertEqual(coordinator.miniPlayerOpacity(cardProgress: 1, horizontalProgress: 1),
                       coordinator.miniPlayerOpacity(cardProgress: 0, horizontalProgress: 0),
                       accuracy: 0.0001)
    }

    // 跟手映射 cardProgress = 1 - effectiveY / travel；卡片透明度取 smoothstep(0.04, 0.48, p)。
    // 本用例守跟手位移 1:1、卡片全屏尺寸不变，以及松手前手势始终可用。
    func testDragKeepsFullScreenSizeAndHitTestingWhileFollowingTheFadeCurve() async throws {
        let coordinator = PlayerPresentationCoordinator()
        coordinator.reduceMotion = true
        coordinator.expand()
        try await waitFor(.expanded, on: coordinator)
        for modal in [false, true] {
            let expanded = try geometry(progress: 1, modal: modal)
            let travel = expanded.verticalTravelDistance
            for fraction in [CGFloat(0), 0.25, 0.6, 0.9, 1] {
                coordinator.updateVerticalDrag(effectiveY: travel * fraction, screenHeight: travel)
                let progress = coordinator.cardProgress
                let frame = try geometry(progress: progress, modal: modal)
                let visibility = PlayerTransitionVisibility(cardProgress: progress, horizontalProgress: 0)
                XCTAssertEqual(progress, 1 - fraction, accuracy: 0.0001)
                XCTAssertEqual(frame.cardFrame.minY, travel * fraction, accuracy: 0.0001)
                XCTAssertEqual(visibility.cardOpacity,
                               PlayerCardTransitionHost.smoothstep(0.04, 0.48, progress), accuracy: 0.0001)
                XCTAssertEqual(frame.fullSize, expanded.fullSize, "封面画布不可随收起缩小")
                XCTAssertTrue(coordinator.playerHitTestingEnabled, "未松手前不能因渐隐撤销手势")
            }
            coordinator.cancelInteractiveGestureAndRestoreExpanded()
        }
        coordinator.resetAfterPlaybackStopped()
    }

    private func geometry(progress: CGFloat, modal: Bool) throws -> PlayerTransitionGeometry {
        try XCTUnwrap(PlayerTransitionGeometry(canvasSize: canvas,
            canvasWindowFrame: CGRect(origin: .zero, size: canvas),
            source: modal ? .opening(CGRect(x: 30, y: 620, width: 330, height: 64)) : .root,
            progress: progress))
    }

    private func render(progress: CGFloat, geometry: PlayerTransitionGeometry,
                        scheme: ColorScheme, showMini: Bool = true) throws -> UIImage {
        let visibility = PlayerTransitionVisibility(cardProgress: progress, horizontalProgress: 0)
        let base = scheme == .light ? Color.white : Color(.sRGB, red: 0.16, green: 0.16, blue: 0.17, opacity: 1)
        let view = ZStack {
            Color(.sRGB, red: 0, green: 0, blue: 1, opacity: 1)
            base.opacity(visibility.backdropOpacity)
            PlayerTransitionCard(geometry: geometry, cardProgress: progress, horizontalProgress: 0,
                                 canvasWidth: canvas.width, background: base) { Color(.sRGB, red: 1, green: 0, blue: 0, opacity: 1) }
            if showMini {
                Color(.sRGB, red: 0, green: 1, blue: 0, opacity: 1)
                    .frame(width: geometry.miniFrame.width, height: geometry.miniFrame.height)
                    .position(x: geometry.miniFrame.midX, y: geometry.miniFrame.midY)
                    .opacity(visibility.miniOpacity)
            }
        }
        .frame(width: canvas.width, height: canvas.height)
        .environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        renderer.isOpaque = true
        return try XCTUnwrap(renderer.uiImage)
    }

    private func pixel(_ image: UIImage, at point: CGPoint) throws -> [CGFloat] {
        let crop = try XCTUnwrap(image.cgImage?.cropping(to: CGRect(x: point.x, y: point.y, width: 1, height: 1)))
        var rgba = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &rgba, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return rgba.prefix(3).map { CGFloat($0) / 255 }
    }

    private func assertRGB(_ actual: [CGFloat], equals expected: [CGFloat], file: StaticString = #filePath, line: UInt = #line) {
        for (value, expected) in zip(actual, expected) {
            XCTAssertEqual(value, expected, accuracy: 0.035, file: file, line: line)
        }
    }
}
