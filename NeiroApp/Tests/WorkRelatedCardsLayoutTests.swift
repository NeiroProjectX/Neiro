import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class WorkRelatedCardsLayoutTests: XCTestCase {
    func testRenderedNumberAndProgressBadgesNeverOverlapAtCardWidths() async throws {
        for width in [CGFloat(140), 156, 184, 280] {
            for size in [DynamicTypeSize.large, .accessibility3] {
                for progress in [ReviewProgress.replay, .listening] {
                    for sourceID in ["RJ01629442", "RJ016294420123456789"] {
                        let content = Color.white.overlay(alignment: .top) {
                            WorkCardTopBadges(displayID: sourceID, progress: progress)
                        }
                        .environment(\.dynamicTypeSize, size)
                        .ignoresSafeArea()
                        let host = UIHostingController(rootView: content)
                        let window = try makeWindow(host, size: CGSize(width: width, height: 80))
                        defer { window.isHidden = true; window.rootViewController = nil }
                        let image = try await render(window)
                        let spans = try badgeSpans(image)
                        let scale = image.scale
                        let gap = CGFloat(spans.progress.lowerBound - spans.number.upperBound - 1) / scale
                        XCTAssertGreaterThanOrEqual(gap, 7, "\(sourceID), \(progress), \(width), \(size)")
                        XCTAssertGreaterThanOrEqual(CGFloat(spans.number.lowerBound) / scale, 7)
                        XCTAssertLessThanOrEqual(CGFloat(spans.progress.upperBound + 1) / scale, width - 7)
                        XCTAssertGreaterThan(CGFloat(spans.progress.count) / scale, 40, "状态须完整显示")
                        if sourceID.count > 10, size == .accessibility3 {
                            attach(image, name: "work-badges-\(progress)-\(Int(width))-large-long-id")
                        }
                    }
                }
            }
        }
    }

    func testRelatedRowsUseLargerSpacedCardsAndFitSmallAccessibleViewports() async throws {
        let suite = "WorkRelatedCardsLayoutTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let blocklist = BlocklistStore(defaults: defaults)
        let works = try JSONDecoder().decode([Work].self, from: Data(#"[{"id":1,"source_id":"RJ01629442","title":"社团相关作品的完整测试标题","progress":"replay"},{"id":2,"source_id":"RJ01634555","title":"声优相关作品的完整测试标题","progress":"listening"}]"#.utf8))
        for width in [CGFloat(320), 390] {
            for size in [DynamicTypeSize.large, .accessibility3] {
                let host = UIHostingController(rootView:
                    RelatedWorksSection(title: "社团作品", works: works, coverURLs: [:], state: .loaded)
                        .environment(blocklist)
                        .environment(\.dynamicTypeSize, size)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .background(Color.white)
                        .ignoresSafeArea()
                )
                let window = try makeWindow(host, size: CGSize(width: width, height: 800))
                defer { window.isHidden = true; window.rootViewController = nil }
                let scroll = try await mountedHorizontalScroll(in: host.view)
                let image = try await render(window)
                let expectedWidth = size.isAccessibilitySize ? width - 40 : 184
                XCTAssertEqual(scroll.bounds.width, width, accuracy: 1)
                XCTAssertEqual(scroll.contentSize.width, expectedWidth * 2 + 16 + 40, accuracy: 2,
                               "相关卡片宽度与间距必须由实际横向布局计算")
                XCTAssertLessThanOrEqual(expectedWidth, width - 40)
                attach(image, name: "related-cards-\(Int(width))-\(size)")
            }
        }
    }

    private func makeWindow(_ root: UIViewController, size: CGSize) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = root
        window.isHidden = false
        root.view.frame = window.bounds
        root.view.setNeedsLayout()
        root.view.layoutIfNeeded()
        return window
    }

    private func mountedHorizontalScroll(in root: UIView) async throws -> UIScrollView {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            root.setNeedsLayout()
            root.layoutIfNeeded()
            let scrolls = descendants(root).compactMap { $0 as? UIScrollView }
            if let scroll = scrolls.first(where: { $0.bounds.height > 100 && $0.contentSize.width > $0.bounds.width }) {
                return scroll
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("相关作品横向卡片没有完成实际挂载")
        throw LayoutFailure.missingScroll
    }

    private func render(_ window: UIWindow) async throws -> UIImage {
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
        XCTFail("作品卡片未完成绘制")
        throw LayoutFailure.incompleteFrame
    }

    /// 在实际像素中区分灰黑编号底与彩色状态底，测量它们之间保留的空隙。
    private func badgeSpans(_ image: UIImage) throws -> (number: ClosedRange<Int>, progress: ClosedRange<Int>) {
        let source = try XCTUnwrap(image.cgImage)
        var pixels = [UInt8](repeating: 0, count: source.width * source.height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: source.width, height: source.height,
                                                bitsPerComponent: 8, bytesPerRow: source.width * 4,
                                                space: CGColorSpaceCreateDeviceRGB(),
                                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        }
        var number = [Int](), progress = [Int]()
        for y in 0..<source.height {
            for x in 0..<source.width {
                let offset = (y * source.width + x) * 4
                let r = Int(pixels[offset]), g = Int(pixels[offset + 1]), b = Int(pixels[offset + 2])
                if r < 150, abs(r - g) < 3, abs(g - b) < 3 { number.append(x) }
                if max(r, max(g, b)) - min(r, min(g, b)) > 45 { progress.append(x) }
            }
        }
        let numberMin = try XCTUnwrap(number.min(), "必须实际绘制作品编号")
        let numberMax = try XCTUnwrap(number.max())
        let progressMin = try XCTUnwrap(progress.min(), "必须实际绘制进度标记")
        let progressMax = try XCTUnwrap(progress.max())
        return (numberMin...numberMax, progressMin...progressMax)
    }

    private func attach(_ image: UIImage, name: String) {
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func descendants(_ root: UIView) -> [UIView] {
        root.subviews.flatMap { [$0] + descendants($0) }
    }

    private enum LayoutFailure: Error { case missingScroll, incompleteFrame }
}
