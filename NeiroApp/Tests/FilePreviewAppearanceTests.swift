import SwiftUI
import PDFKit
import XCTest
@testable import Neiro

@MainActor
final class FilePreviewAppearanceTests: XCTestCase {
    func testLongSubtitlePreviewKeepsScrollableContentInsideANarrowWindow() async throws {
        let title = "synthetic-" + String(repeating: "长字幕文件名称", count: 6) + ".srt"
        let node = try JSONDecoder().decode(TrackNode.self, from: JSONSerialization.data(withJSONObject: [
            "type": "text", "title": title, "hash": "synthetic-long-preview"
        ]))
        let malformed = (1...240).map { "\($0)\n00:99:00,000 --> 00:99:01,000\nSynthetic warning \($0)" }
        let bytes = Data((malformed.joined(separator: "\n\n")
            + "\n\n241\n00:00:01,000 --> 00:00:02,000\nSynthetic visible subtitle").utf8)
        let host = UIHostingController(rootView: FilePreviewView(node: node, api: AsmrAPI(), previewData: bytes))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 568)
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.frame = window.bounds
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var contentScroll: UIScrollView?
        while ContinuousClock.now < deadline {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            contentScroll = scrollViews(in: host.view)
                .filter { $0.bounds.width > 100 && $0.bounds.height > 100 && $0.contentSize.width > 0 }
                .max { $0.bounds.height < $1.bounds.height }
            if contentScroll != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let scroll = try XCTUnwrap(contentScroll, "必须等生产预览完成解析，加载占位不能通过。")
        let frame = scroll.convert(scroll.bounds, to: window)
        XCTAssertGreaterThanOrEqual(frame.minX, 0)
        XCTAssertLessThanOrEqual(frame.maxX, window.bounds.maxX + 1)
        XCTAssertGreaterThanOrEqual(frame.minY, 0)
        XCTAssertLessThanOrEqual(frame.maxY, window.bounds.maxY + 1)
        XCTAssertLessThanOrEqual(scroll.contentSize.width, scroll.bounds.width + 1)
        var completed = false
        let rendered = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            completed = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        XCTAssertTrue(completed, "必须保留实际窗口截图，不能用空画布通过。")
        let attachment = XCTAttachment(image: rendered)
        attachment.name = "SubtitleUI-narrow-long-preview"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func scrollViews(in view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews(in: $0) }
    }

    func testPDFCanvasChangesAppearanceWithoutResettingDocumentOrZoom() throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 200))
        let image = renderer.image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 100, height: 200))
        }
        let document = PDFDocument()
        document.insert(try XCTUnwrap(PDFPage(image: image)), at: 0)
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        view.document = document
        view.scaleFactor = 1.25
        let page = view.currentPage

        for scheme in [ColorScheme.light, .dark, .light] {
            FilePreviewAppearance.apply(to: view, colorScheme: scheme)
            let style: UIUserInterfaceStyle = scheme == .dark ? .dark : .light
            XCTAssertEqual(view.overrideUserInterfaceStyle, style)
            XCTAssertEqual(view.backgroundColor, UIColor(NeiroTheme.background)
                .resolvedColor(with: UITraitCollection(userInterfaceStyle: style)))
            XCTAssertTrue(view.document === document)
            XCTAssertTrue(view.currentPage === page)
            XCTAssertEqual(view.scaleFactor, 1.25, accuracy: 0.001)
        }
    }
}
