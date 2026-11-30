import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class AudioEffectsPanelLayoutTests: XCTestCase {
    func testBasicPageRendersAtPhoneWidthsAndAccessibilitySize() async throws {
        try await verify(.basic)
    }

    func testEqualizerPageRendersAtPhoneWidthsAndAccessibilitySize() async throws {
        try await verify(.equalizer)
    }

    func testDynamicsPageRendersAtPhoneWidthsAndAccessibilitySize() async throws {
        try await verify(.dynamics)
    }

    func testScenePageRendersAtPhoneWidthsAndAccessibilitySize() async throws {
        try await verify(.scene)
    }

    private struct Profile {
        let name: String
        let size: CGSize
        let textSize: DynamicTypeSize
    }

    private func verify(_ page: AudioEffectsPage) async throws {
        let profiles = [
            Profile(name: "390-normal", size: CGSize(width: 390, height: 844), textSize: .large),
            Profile(name: "320-normal", size: CGSize(width: 320, height: 640), textSize: .large),
            Profile(name: "390-accessibility3", size: CGSize(width: 390, height: 844), textSize: .accessibility3)
        ]
        for profile in profiles {
            try await render(page, profile: profile)
        }
    }

    private func render(_ page: AudioEffectsPage, profile: Profile) async throws {
        let graph = AudioEffectGraph()
        graph.setEnabled(true)
        graph.setGainDB(6)
        graph.setEQPreset(.vocalEnhance)
        graph.setVolumeThresholdEnabled(true)
        graph.setSceneMode(.bathroom)
        graph.setOrbitEnabled(true)
        let player = AudioPlayerService(systemIntegrationEnabled: false, audioEffects: graph)
        let content = AudioEffectsView(player: player, initialPage: page)
            .environment(\.dynamicTypeSize, profile.textSize)
            .environment(\.colorScheme, .light)
        let host = UIHostingController(rootView: content)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: profile.size)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = host
        window.isHidden = false
        defer {
            player.stopPlayback()
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.frame = window.bounds
        let scroll = try await mountedScroll(in: host.view)
        XCTAssertFalse(scroll.showsVerticalScrollIndicator, "音效面板应使用整页滚动，不显示额外竖向滚动条")
        _ = try await renderedImage(of: window)
        let top = -scroll.adjustedContentInset.top
        let bottom = max(top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
        let step = max(1, scroll.bounds.height * 0.7)
        let count = Int(ceil((bottom - top) / step)) + 1
        XCTAssertLessThanOrEqual(count, 16, "异常内容高度：\(page) / \(profile.name)")
        guard count <= 16 else { throw LayoutFailure.excessiveHeight }

        // 逐屏滚动并保留重叠区域，截图包含大字号页面中间与底部的真实控件。
        for index in 0..<count {
            // 内容高度会在首屏异步布局后变化（本地化后的换行、图片与标签），因此每一屏都按
            // **当前**高度重新钳制。沿用循环外算出的 bottom，最后一屏会被系统钳回，
            // 断言看到的就成了"偏移被改"而不是真实渲染结果。
            let currentBottom = max(top, scroll.contentSize.height - scroll.bounds.height
                                        + scroll.adjustedContentInset.bottom)
            let offset = min(currentBottom, top + CGFloat(index) * step)
            scroll.setContentOffset(CGPoint(x: -scroll.adjustedContentInset.left, y: offset), animated: false)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            let image = try await renderedImage(of: window)
            let png = try XCTUnwrap(image.pngData())
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = "audio-effects-\(page)-\(profile.name)-\(index + 1)"
            attachment.lifetime = .keepAlways
            add(attachment)
            XCTAssertEqual(image.size.width, profile.size.width, accuracy: 0.5)
            // 断言对象是"钳制后的目标"，不是"请求值"：渲染这一步本身会让内容继续异步布局，
            // 内容高度变小（占位被真实文本/图片替换）时系统会把偏移钳回当前上限。
            // 未发生钳制时这里仍是精确比较，仍然能发现"滚动没生效"；能发现"内容高度与本用例
            // 的假设不符"的是上面 count <= 16 的那条断言。
            let maxOffset = max(top, scroll.contentSize.height - scroll.bounds.height
                                    + scroll.adjustedContentInset.bottom)
            XCTAssertEqual(scroll.contentOffset.y, min(offset, maxOffset), accuracy: 1)
            assertHorizontalBounds(scroll, context: "\(page) / \(profile.name) / \(index + 1)")
        }
    }

    private func mountedScroll(in root: UIView) async throws -> UIScrollView {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < deadline {
            root.setNeedsLayout()
            root.layoutIfNeeded()
            let candidates = descendants(of: root).compactMap { $0 as? UIScrollView }
                .filter { $0.bounds.width > 200 && $0.bounds.height > 200 && $0.contentSize.height > 100 }
            if let scroll = candidates.max(by: { $0.bounds.height < $1.bounds.height }) {
                return scroll
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("真实音效面板没有挂载可测量的滚动内容")
        throw LayoutFailure.notMounted
    }

    private func renderedImage(of window: UIWindow) async throws -> UIImage {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        while ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            var complete = false
            let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
                complete = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            if complete { return image }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("音效面板未完成实际窗口绘制，不能用空截图通过测试")
        throw LayoutFailure.incompleteFrame
    }

    private func assertHorizontalBounds(_ scroll: UIScrollView, context: String) {
        let insets = scroll.adjustedContentInset
        let availableWidth = scroll.bounds.width - insets.left - insets.right
        XCTAssertGreaterThan(scroll.contentSize.width, 0, context)
        XCTAssertLessThanOrEqual(scroll.contentSize.width, availableWidth + 1, context)
        let visible = scroll.bounds.inset(by: insets)
        for view in descendants(of: scroll) where view is UILabel || view is UIControl {
            guard !view.isHidden, view.alpha > 0.01, !view.bounds.isEmpty else { continue }
            let frame = view.convert(view.bounds, to: scroll)
            guard frame.intersects(visible) else { continue }
            XCTAssertGreaterThanOrEqual(frame.minX, visible.minX - 1, "\(context): \(type(of: view)) 左侧溢出")
            XCTAssertLessThanOrEqual(frame.maxX, visible.maxX + 1, "\(context): \(type(of: view)) 右侧溢出")
        }
    }

    private func descendants(of root: UIView) -> [UIView] {
        root.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private enum LayoutFailure: Error { case notMounted, incompleteFrame, excessiveHeight }
}
