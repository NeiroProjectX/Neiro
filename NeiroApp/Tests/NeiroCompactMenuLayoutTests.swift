import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class NeiroCompactMenuLayoutTests: XCTestCase {
    func testFirstHostingMeasurementIncludesAllRowsWithoutAStateUpdate() {
        for count in [3, 4, 10] {
            let host = UIHostingController(rootView:
                NeiroCompactMenuContent(maximumWidth: 320, maximumHeight: 600) {
                    ForEach(0..<count, id: \.self) { index in
                        NeiroMenuButton("选项 \(index)") { }
                    }
                }
                .dynamicTypeSize(.large)
            )
            let measured = host.sizeThatFits(in: CGSize(width: 320, height: 844))
            XCTAssertGreaterThanOrEqual(measured.height, CGFloat(count) * 44)
            XCTAssertLessThanOrEqual(measured.height, CGFloat(count) * 44 + 24)
            XCTAssertGreaterThanOrEqual(measured.width, 140 - 0.5)
            XCTAssertLessThan(measured.width, 188, "Short labels must not retain the old fixed blank column.")
        }
    }

    func testRealOverlayShowsEveryRowWhenThreeFourOrTenItemsFit() async throws {
        for count in [3, 4, 10] {
            let snapshot = try await presentMenu(titles: (1...count).map { "选项 \($0)" })
            XCTAssertEqual(snapshot.rows.count, count)
            XCTAssertGreaterThanOrEqual(snapshot.menuBounds.width, 140 - 0.5)
            XCTAssertGreaterThanOrEqual(snapshot.menuBounds.height,
                                       snapshot.rows.reduce(0) { $0 + $1.height } - 0.5)
            for row in snapshot.rows {
                XCTAssertGreaterThanOrEqual(row.height, 44 - 0.5)
                XCTAssertGreaterThanOrEqual(row.minY, snapshot.menuBounds.minY - 0.5)
                XCTAssertLessThanOrEqual(row.maxY, snapshot.menuBounds.maxY + 0.5,
                                        "All \(count) rows must be visible without scrolling.")
            }
        }
    }

    func testWrappedLargeTextContributesItsFullHeightToTheOverlay() async throws {
        let titles = ["完整显示较长的播放列表操作选项", "继续查看当前作品的详细信息"]
        let snapshot = try await presentMenu(titles: titles, width: 320, dynamicType: .accessibility3)
        XCTAssertLessThanOrEqual(snapshot.menuBounds.width, 320 + 0.5)
        XCTAssertGreaterThan(snapshot.rows[0].height, 44)
        XCTAssertGreaterThanOrEqual(snapshot.menuBounds.height,
                                   snapshot.rows.reduce(0) { $0 + $1.height } - 0.5)
        XCTAssertLessThanOrEqual(try XCTUnwrap(snapshot.rows.last).maxY,
                                snapshot.menuBounds.maxY + 0.5)
    }

    func testRealOverlayScrollsOnlyAfterContentExceedsAvailableSpaceAndReachesLastRow() async throws {
        let snapshot = try await presentMenu(titles: (1...24).map { "选项 \($0)" }, height: 480)
        let scrollBounds = try XCTUnwrap(snapshot.scrollBounds)
        let lastRowAfterScroll = try XCTUnwrap(snapshot.lastRowAfterScroll)
        XCTAssertGreaterThan(snapshot.menuBounds.height, 88, "Available space must not collapse to one row.")
        XCTAssertLessThan(snapshot.menuBounds.height, snapshot.rows.reduce(0) { $0 + $1.height })
        XCTAssertGreaterThan(try XCTUnwrap(snapshot.scrollContentHeight), scrollBounds.height)
        XCTAssertLessThanOrEqual(lastRowAfterScroll.maxY, scrollBounds.maxY + 0.5)
        XCTAssertGreaterThanOrEqual(lastRowAfterScroll.minY, scrollBounds.minY - 0.5)
    }

    func testOptionalFilenamePreviewRemainsSeparateAndHasNoSystemPopoverShell() async throws {
        let filename = String(repeating: "完整文件名与原始章节信息", count: 5) + ".mp3"
        let snapshot = try await presentMenu(titles: ["复制文件名"], preview: AnyView(
            Text(filename).font(.subheadline).padding(16).fixedSize(horizontal: false, vertical: true)
        ))
        let preview = try XCTUnwrap(snapshot.previewBounds)
        XCTAssertGreaterThan(preview.height, 44)
        XCTAssertLessThanOrEqual(preview.maxY, snapshot.menuBounds.minY - 7.5)
        XCTAssertEqual(preview.maxX, snapshot.menuBounds.maxX, accuracy: 0.5)
        XCTAssertEqual(NativePanelMetrics.menuCornerRadius, 8)
    }

    func testContextFilenameExpandsAtSourceAndCentersCopyButton() async throws {
        let filename = String(repeating: "完整文件名与原始章节信息", count: 6) + ".mp3"
        let snapshot = try await presentMenu(titles: ["复制文件名"], preview: AnyView(
            NeiroMenuNamePreview(filename)
        ), presentationStyle: .text, appearance: .compactActions, sourceTop: 260)
        let preview = try XCTUnwrap(snapshot.previewBounds)
        XCTAssertTrue(preview.intersects(snapshot.sourceBounds), "Filename must expand over the original row.")
        XCTAssertEqual(preview.midY, snapshot.sourceBounds.midY, accuracy: 0.5)
        XCTAssertEqual(preview.midX, snapshot.menuBounds.midX, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(snapshot.menuBounds.minY - preview.maxY, 7.5)
        XCTAssertEqual(snapshot.menuBounds.height, 44, accuracy: 0.5, "A single compact action must not gain extra exterior padding.")
        XCTAssertEqual(try XCTUnwrap(snapshot.rows.first).height, 44, accuracy: 0.5)
    }

    func testCompactActionGroupHasOneContinuousSurfaceAndFullHitRows() async throws {
        XCTAssertFalse(UIAccessibility.isReduceTransparencyEnabled, "Run material checks with normal system transparency.")
        for titles in [["屏蔽标签"], ["复制标题", "复制 RJ 号"]] {
            let ready = expectation(description: "Compact surface rendered")
            let host = UIHostingController(rootView:
                NeiroCompactMenuContent(maximumWidth: 180, verticalPadding: 0) {
                    ForEach(titles, id: \.self) { title in
                        // `NeiroMenuButton` 的标题是 `LocalizedStringKey`（界面文案统一走本地化键），
                        // 而这里的标题来自 `[String]`：不能把数组改成 `[LocalizedStringKey]`，
                        // 因为 `LocalizedStringKey` 不是 `Hashable`，`ForEach(id: \.self)` 用不了。
                        NeiroMenuButton(LocalizedStringKey(title), systemImage: "doc.on.doc", centersLabel: true) {}
                    }
                }
                .modifier(NeiroMenuContainerSurface())
                .environment(\.neiroMenuAppearance, .compactActions)
                .environment(\.colorScheme, .light)
                .dynamicTypeSize(.large)
                .onAppear { ready.fulfill() }
            )
            host.safeAreaRegions = []
            host.overrideUserInterfaceStyle = .light
            host.view.backgroundColor = .clear
            let measured = host.sizeThatFits(in: CGSize(width: 180, height: 1_000))
            XCTAssertEqual(measured.height, CGFloat(titles.count * 44), accuracy: 0.5,
                           "Every action retains a complete 44-point hit row.")
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: measured)
            window.backgroundColor = .black
            window.rootViewController = host
            window.isHidden = false
            defer { window.isHidden = true; window.rootViewController = nil }
            host.view.frame = window.bounds
            host.view.layoutIfNeeded()
            await fulfillment(of: [ready], timeout: 3)
            // 系统玻璃须在真实窗口中合成；以黑底对比检测缺口，避免把透明材质当作不透明形状。
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let screenshot = UIGraphicsImageRenderer(size: measured, format: format).image { _ in
                XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
            }
            let attachment = XCTAttachment(image: screenshot)
            attachment.name = "Compact surface \(titles.count) rows"
            attachment.lifetime = .keepAlways
            add(attachment)
            let image = try XCTUnwrap(screenshot.cgImage)
            XCTAssertEqual(image.height, titles.count * 44)
            var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
            try pixels.withUnsafeMutableBytes { memory in
                let context = try XCTUnwrap(CGContext(data: memory.baseAddress, width: image.width, height: image.height,
                    bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            func brightness(x: Int, y: Int) -> Int {
                let offset = (y * image.width + x) * 4
                return (Int(pixels[offset]) + Int(pixels[offset + 1]) + Int(pixels[offset + 2])) / 3
            }
            // 两条无文字的纵向采样线覆盖每一行；中间缺带必须在像素检查中失败。
            for y in 1..<(image.height - 1) {
                XCTAssertGreaterThan(brightness(x: 12, y: y), 10, "Left surface gap at row \(y)")
                XCTAssertGreaterThan(brightness(x: image.width - 13, y: y), 10, "Right surface gap at row \(y)")
            }
            if titles.count > 1 {
                let seam = brightness(x: 3, y: 44)
                XCTAssertGreaterThan(seam, 10, "An interior row boundary must retain its surface.")
                XCTAssertGreaterThan(seam, brightness(x: 3, y: 0) + 10,
                                     "An interior row boundary must not create another rounded corner.")
            }
        }
    }
    func testTwoCompactCopyActionsShareAdjacentFullWidthRows() async throws {
        let snapshot = try await presentMenu(titles: ["复制标题", "复制 RJ 号"],
            preview: AnyView(NeiroMenuNamePreview("完整作品标题")),
            presentationStyle: .text, appearance: .compactActions, sourceTop: 260)
        XCTAssertEqual(snapshot.rows.count, 2)
        let first = try XCTUnwrap(snapshot.rows.first)
        let last = try XCTUnwrap(snapshot.rows.last)
        XCTAssertEqual(first.height, 44, accuracy: 0.5)
        XCTAssertEqual(last.height, 44, accuracy: 0.5)
        XCTAssertEqual(first.maxY, last.minY, accuracy: 0.5)
        XCTAssertEqual(first.minY, snapshot.menuBounds.minY, accuracy: 0.5)
        XCTAssertEqual(last.maxY, snapshot.menuBounds.maxY, accuracy: 0.5)
        XCTAssertEqual(first.width, snapshot.menuBounds.width, accuracy: 0.5)
        XCTAssertEqual(last.width, snapshot.menuBounds.width, accuracy: 0.5)
    }

    func testTextPreviewAnchorsToItsLabelInsideAWiderHitRow() async throws {
        let snapshot = try await presentMenu(titles: ["复制文件名"],
            preview: AnyView(NeiroMenuNamePreview("原位置的完整文件名.mp3")),
            presentationStyle: .text, appearance: .compactActions, sourceTop: 260, sourceTextWidth: 120)
        let preview = try XCTUnwrap(snapshot.previewBounds)
        XCTAssertEqual(snapshot.sourceBounds.width, 120, accuracy: 0.5,
                       "The 300-point hit row must not replace the narrower text anchor.")
        XCTAssertEqual(preview.midY, snapshot.sourceBounds.midY, accuracy: 0.5)
        XCTAssertEqual(preview.midX, snapshot.menuBounds.midX, accuracy: 0.5)
    }

    func testTextAndWorkPresentationsUseDifferentPageBackdrops() async throws {
        for style in [NeiroMenuPresentationStyle.text, .work] {
            _ = try await presentMenu(titles: ["复制标题"],
                preview: AnyView(NeiroMenuNamePreview("仍能辨认的来源名称")),
                presentationStyle: style, sourceTop: 260,
                inspect: { _, menu, _ in
                    let backdrop = try XCTUnwrap(menu.transitionSurfaces?.backdrop)
                    if style == .text {
                        XCTAssertNil(backdrop.pageImage, "Text operations must leave the underlying page readable.")
                        XCTAssertEqual(try XCTUnwrap(backdrop.backgroundColor).cgColor.alpha, 0.14, accuracy: 0.005)
                    } else {
                        XCTAssertNotNil(backdrop.pageImage, "A work preview must retain the captured page blur.")
                        XCTAssertEqual(backdrop.backgroundColor?.cgColor.alpha, 0)
                        XCTAssertGreaterThanOrEqual(menu.menuFrame.width, 230)
                        XCTAssertLessThanOrEqual(menu.menuFrame.width, 320)
                    }
                })
        }
    }

    func testLongContextFilenameAndLargeTextStayInsideAvailableViewport() async throws {
        let filename = String(repeating: "很长的文件夹完整名称和章节标题", count: 50)
        _ = try await presentMenu(titles: ["复制文件名"], width: 320, height: 480,
            dynamicType: .accessibility3, preview: AnyView(
                NeiroMenuNamePreview(filename)
            ), presentationStyle: .text, appearance: .compactActions, sourceTop: 320,
            inspect: { _, menu, _ in
                let preview = try XCTUnwrap(menu.previewFrame)
                let safe = menu.view.bounds.inset(by: menu.view.safeAreaInsets).insetBy(dx: 12, dy: 12)
                XCTAssertTrue(safe.insetBy(dx: -0.5, dy: -0.5).contains(preview))
                XCTAssertTrue(safe.insetBy(dx: -0.5, dy: -0.5).contains(menu.menuFrame))
                XCTAssertEqual(preview.midX, menu.menuFrame.midX, accuracy: 0.5)
                let scrolls = self.scrollViews(in: menu.view)
                let overflowing = try XCTUnwrap(scrolls.first { $0.contentSize.height > $0.bounds.height + 1 })
                let bottom = overflowing.contentSize.height - overflowing.bounds.height
                overflowing.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
                XCTAssertEqual(overflowing.contentOffset.y, bottom, accuracy: 0.5)
            })
    }

    func testPlainContextListRetainsStandardMenuPadding() async throws {
        let snapshot = try await presentMenu(titles: ["收藏", "标记", "加入播放列表"], presentationStyle: .work)
        XCTAssertGreaterThanOrEqual(snapshot.menuBounds.height,
                                   snapshot.rows.reduce(0) { $0 + $1.height } + 11.5)
    }

    func testClickMenuOpensCloseToItsSourceWithoutOverlappingIt() {
        let anchor = CGRect(x: 170, y: 90, width: 44, height: 44)
        let placement = NeiroAnchoredMenuPlacement(anchor: anchor, bounds: CGRect(x: 12, y: 60, width: 366, height: 720))
        let frame = placement.frame(for: CGSize(width: 180, height: 300))
        XCTAssertEqual(frame.minY - anchor.maxY, 2, accuracy: 0.01)
        XCTAssertFalse(frame.intersects(anchor))
    }

    func testActionExecutesOnceAfterActualOverlayDismissal() async throws {
        var calls = 0
        _ = try await presentMenu(titles: ["复制链接"], inspect: { host, menu, _ in
            let finished = self.expectation(description: "Action delivered after overlay dismissal")
            XCTAssertTrue(menu.view.isUserInteractionEnabled)
            menu.onAction? {
                XCTAssertNil(host.presentedViewController)
                calls += 1
                finished.fulfill()
            }
            menu.onAction? { calls += 100 }
            await self.fulfillment(of: [finished], timeout: 3)
        })
        XCTAssertEqual(calls, 1)
    }

    func testRemovingSourceSuppressesActionAlreadyWaitingForDismissal() async throws {
        var calls = 0
        _ = try await presentMenu(titles: ["复制链接"], inspect: { host, menu, _ in
            let disappeared = self.expectation(description: "Old overlay disappeared")
            let original = menu.onDisappear
            menu.onDisappear = { original?(); disappeared.fulfill() }
            menu.onAction? { calls += 1 }
            host.rootView = AnyView(Color.clear)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            await self.fulfillment(of: [disappeared], timeout: 3)
        })
        XCTAssertEqual(calls, 0)
    }

    func testOverlayRepositionsWithinAChangedLandscapeViewport() async throws {
        _ = try await presentMenu(titles: (1...10).map { "选项 \($0)" }, inspect: { host, menu, window in
            window.frame.size = CGSize(width: 844, height: 390)
            host.view.frame = window.bounds
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            menu.view.frame = window.bounds
            menu.view.setNeedsLayout()
            menu.view.layoutIfNeeded()
            XCTAssertGreaterThanOrEqual(menu.menuFrame.minX, 0)
            XCTAssertGreaterThanOrEqual(menu.menuFrame.minY, 0)
            XCTAssertLessThanOrEqual(menu.menuFrame.maxX, menu.view.bounds.maxX)
            XCTAssertLessThanOrEqual(menu.menuFrame.maxY, menu.view.bounds.maxY)
            XCTAssertLessThan(menu.menuFrame.height, 10 * 44)
        })
    }

    func testPlacementKeepsCornersInsideBoundsAndUsesSpaceAboveBottomSource() {
        let bounds = CGRect(x: 12, y: 60, width: 296, height: 700)
        for anchor in [CGRect(x: 0, y: 70, width: 44, height: 44),
                       CGRect(x: 280, y: 70, width: 44, height: 44),
                       CGRect(x: 280, y: 710, width: 44, height: 44)] {
            let placement = NeiroAnchoredMenuPlacement(anchor: anchor, bounds: bounds)
            let frame = placement.frame(for: CGSize(width: 200, height: 180))
            XCTAssertTrue(bounds.contains(frame))
            if anchor.minY > bounds.midY { XCTAssertLessThan(frame.maxY, anchor.minY) }
            else { XCTAssertGreaterThan(frame.minY, anchor.maxY) }
        }
    }

    func testCenteredShareRowsAlignRenderedSymbolAndTextInk() async throws {
        for (title, symbol) in [("分享链接", "square.and.arrow.up"), ("复制链接", "doc.on.doc")] {
            let ready = expectation(description: "Centered label rendered")
            let host = UIHostingController(rootView:
                NeiroMenuButton(LocalizedStringKey(title), systemImage: symbol, centersLabel: true) {}
                    .frame(width: 320, height: 64)
                    .background(Color.white)
                    .environment(\.colorScheme, .light)
                    .dynamicTypeSize(.large)
                    .onAppear { ready.fulfill() }
            )
            host.safeAreaRegions = []
            host.overrideUserInterfaceStyle = .light
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 320, height: 64)
            window.rootViewController = host
            window.isHidden = false
            defer { window.isHidden = true; window.rootViewController = nil }
            host.view.frame = window.bounds
            host.view.layoutIfNeeded()
            await fulfillment(of: [ready], timeout: 3)
            let image = UIGraphicsImageRenderer(size: host.view.bounds.size).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = "Centered share label \(title)"
            attachment.lifetime = .keepAlways
            add(attachment)
            let ink = try labelInk(in: image)
            XCTAssertEqual(ink.combined.midX, 160, accuracy: 3, "The rendered icon/text group must be centered.")
            XCTAssertEqual(ink.symbol.midY, ink.text.midY, accuracy: 3, "Compare glyph ink, not only layout frames.")
        }
    }

    private func labelInk(in image: UIImage) throws -> (combined: CGRect, symbol: CGRect, text: CGRect) {
        let cgImage = try XCTUnwrap(image.cgImage)
        let width = cgImage.width
        let height = cgImage.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        try bytes.withUnsafeMutableBytes { memory in
            let context = try XCTUnwrap(CGContext(data: memory.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        }
        var pixels: [(x: Int, y: Int)] = []
        var columns = Set<Int>()
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                if bytes[offset] < 100, bytes[offset + 1] < 100,
                   bytes[offset + 2] < 100, bytes[offset + 3] > 200 {
                    pixels.append((x, y))
                    columns.insert(x)
                }
            }
        }
        let left = try XCTUnwrap(columns.min())
        let right = try XCTUnwrap(columns.max())
        var longestGap = (start: left, length: 0)
        var gapStart = left
        for x in left...right {
            if columns.contains(x) {
                if x - gapStart > longestGap.length { longestGap = (gapStart, x - gapStart) }
                gapStart = x + 1
            }
        }
        XCTAssertGreaterThan(longestGap.length, Int(5 * image.scale))
        let split = longestGap.start + longestGap.length / 2
        func bounds(_ points: [(x: Int, y: Int)]) throws -> CGRect {
            let minX = try XCTUnwrap(points.map(\.x).min())
            let maxX = try XCTUnwrap(points.map(\.x).max())
            let minY = try XCTUnwrap(points.map(\.y).min())
            let maxY = try XCTUnwrap(points.map(\.y).max())
            return CGRect(x: CGFloat(minX) / image.scale, y: CGFloat(minY) / image.scale,
                          width: CGFloat(maxX - minX + 1) / image.scale, height: CGFloat(maxY - minY + 1) / image.scale)
        }
        return try (bounds(pixels), bounds(pixels.filter { $0.x < split }), bounds(pixels.filter { $0.x > split }))
    }

    private func presentMenu(titles: [String], width: CGFloat = 390, height: CGFloat = 844,
                             dynamicType: DynamicTypeSize = .large, preview: AnyView? = nil,
                             presentationStyle: NeiroMenuPresentationStyle = .anchored, appearance: NeiroMenuAppearance = .standard,
                             sourceTop: CGFloat = 20, sourceTextWidth: CGFloat? = nil,
                             inspect: ((UIHostingController<AnyView>, NeiroAnchoredMenuController, UIWindow) async throws -> Void)? = nil) async throws -> MenuLayoutSnapshot {
        let appeared = expectation(description: "The production menu finished appearing")
        let mounted = expectation(description: "Source page mounted")
        let recorder = MenuLayoutRecorder(onSourceAppear: { mounted.fulfill() }, onAppear: { appeared.fulfill() })
        XCTAssertFalse(UIAccessibility.isReduceMotionEnabled, "Run these dismissal timing checks with normal system animation.")
        XCTAssertFalse(UIAccessibility.isReduceTransparencyEnabled, "Run material checks with normal system transparency.")
        let host = UIHostingController(rootView: AnyView(MenuLayoutProbe(titles: titles, recorder: recorder, preview: preview,
            presentationStyle: presentationStyle, appearance: appearance, sourceTop: sourceTop,
            sourceTextWidth: sourceTextWidth)
            .dynamicTypeSize(dynamicType)))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: width, height: height)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            host.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        await fulfillment(of: [mounted], timeout: 3)
        var captured = false
        _ = UIGraphicsImageRenderer(size: host.view.bounds.size).image { _ in
            captured = host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        XCTAssertTrue(captured, "The source page must finish drawing before requesting a work snapshot.")
        try XCTUnwrap(recorder.presentSource)()
        await fulfillment(of: [appeared], timeout: 5)

        let overlay = try XCTUnwrap(host.presentedViewController as? NeiroAnchoredMenuController)
        XCTAssertEqual(overlay.modalPresentationStyle, presentationStyle == .anchored ? UIModalPresentationStyle.overFullScreen : UIModalPresentationStyle.custom)
        XCTAssertNil(overlay.popoverPresentationController)
        overlay.view.layoutIfNeeded()
        let menuView = overlay.menuContentView
        let menuBounds = menuView.convert(menuView.bounds, to: window)
        let rowViews = try titles.indices.map { index in
            try XCTUnwrap(recorder.row(at: index, in: menuView), "Missing rendered row \(index)")
        }
        let rows = rowViews.map { $0.convert($0.bounds, to: window) }
        let scrollView = scrollAncestor(of: try XCTUnwrap(rowViews.first), within: menuView)
        var lastRowAfterScroll: CGRect?
        if let scrollView, scrollView.contentSize.height > scrollView.bounds.height {
            let bottom = scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
            scrollView.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
            scrollView.layoutIfNeeded()
            if let lastRow = rowViews.last {
                lastRowAfterScroll = lastRow.convert(lastRow.bounds, to: window)
            }
        }
        let image = UIGraphicsImageRenderer(size: window.bounds.size).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "Anchored menu \(titles.count) rows"
        attachment.lifetime = .keepAlways
        add(attachment)
        let source = try XCTUnwrap(overlay.transitionSourceView)
        let snapshot = MenuLayoutSnapshot(menuBounds: menuBounds, rows: rows,
                                  scrollBounds: scrollView.map { $0.convert($0.bounds, to: window) },
                                  scrollContentHeight: scrollView?.contentSize.height,
                                  lastRowAfterScroll: lastRowAfterScroll,
                                  previewBounds: overlay.previewFrame.map { overlay.view.convert($0, to: window) },
                                  sourceBounds: source.convert(source.bounds, to: window))
        try await inspect?(host, overlay, window)
        return snapshot
    }

    private func scrollAncestor(of view: UIView, within root: UIView) -> UIScrollView? {
        var ancestor = view.superview
        while let current = ancestor, current !== root {
            if let scrollView = current as? UIScrollView { return scrollView }
            ancestor = current.superview
        }
        return nil
    }

    private func scrollViews(in view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews(in: $0) }
    }
}

private struct MenuLayoutSnapshot {
    let menuBounds: CGRect
    let rows: [CGRect]
    let scrollBounds: CGRect?
    let scrollContentHeight: CGFloat?
    let lastRowAfterScroll: CGRect?
    let previewBounds: CGRect?
    let sourceBounds: CGRect
}

@MainActor
private final class MenuLayoutRecorder {
    private final class RowReference {
        weak var view: UIView?
        init(_ view: UIView) { self.view = view }
    }

    private var rows: [Int: [RowReference]] = [:]
    private var didAppear = false
    private let onAppear: () -> Void

    private let onSourceAppear: () -> Void
    private(set) var presentSource: (() -> Void)?

    init(onSourceAppear: @escaping () -> Void, onAppear: @escaping () -> Void) {
        self.onSourceAppear = onSourceAppear
        self.onAppear = onAppear
    }

    func sourceAppeared(present: @escaping () -> Void) {
        guard presentSource == nil else { return }
        presentSource = present
        onSourceAppear()
    }

    func record(_ view: UIView, at index: Int) {
        rows[index, default: []].append(RowReference(view))
    }

    func appeared() {
        guard !didAppear else { return }
        didAppear = true
        onAppear()
    }

    func row(at index: Int, in root: UIView) -> UIView? {
        rows[index]?.compactMap(\.view).first { view in
            guard view.window != nil, !view.bounds.isEmpty, view.isDescendant(of: root) else { return false }
            var ancestor: UIView? = view
            while let current = ancestor, current !== root {
                if current.isHidden || current.alpha == 0 { return false }
                ancestor = current.superview
            }
            return true
        }
    }
}

@MainActor
private struct MenuLayoutProbe: View {
    let titles: [String]
    let recorder: MenuLayoutRecorder
    var preview: AnyView? = nil
    var presentationStyle = NeiroMenuPresentationStyle.anchored
    var appearance = NeiroMenuAppearance.standard
    var sourceTop: CGFloat = 20
    var sourceTextWidth: CGFloat? = nil
    @State private var isPresented = false

    var body: some View {
        VStack {
            Button { isPresented = true } label: {
                Text("菜单")
                    .frame(width: sourceTextWidth ?? 44, height: 44)
                    .neiroMenuSourceAnchor()
                    .frame(width: sourceTextWidth == nil ? 44 : 300, alignment: .leading)
            }
                .neiroCompactPopover(isPresented: $isPresented, preview: preview,
                                     presentationStyle: presentationStyle, appearance: appearance) {
                    ForEach(Array(titles.enumerated()), id: \.offset) { index, title in
                        NeiroMenuButton(LocalizedStringKey(title), systemImage: "doc.on.doc", centersLabel: appearance == .compactActions) { }
                            .background(MenuRowProbe(index: index, recorder: recorder))
                            .background {
                                if index == 0 { MenuAppearanceProbe(onAppear: recorder.appeared) }
                            }
                    }
                }
            Spacer()
        }
        .padding(.top, sourceTop)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            let binding = $isPresented
            recorder.sourceAppeared { binding.wrappedValue = true }
        }
    }
}

@MainActor
private struct MenuRowProbe: UIViewRepresentable {
    let index: Int
    let recorder: MenuLayoutRecorder

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        recorder.record(view, at: index)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
}

@MainActor
private struct MenuAppearanceProbe: UIViewControllerRepresentable {
    let onAppear: () -> Void

    func makeUIViewController(context: Context) -> AppearanceController {
        let controller = AppearanceController()
        controller.onAppear = onAppear
        controller.view.isUserInteractionEnabled = false
        controller.view.backgroundColor = .clear
        return controller
    }

    func updateUIViewController(_ controller: AppearanceController, context: Context) {
        controller.onAppear = onAppear
    }

    final class AppearanceController: UIViewController {
        var onAppear: (() -> Void)?
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            onAppear?()
        }
    }
}
