import XCTest
import SwiftUI
import UIKit
@testable import Neiro

@MainActor
final class UIHardeningTests: XCTestCase {
    func testImageSamplingPreservesRetinaFillAndAspectRatio() async throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 2400, height: 1200), format: {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return format
        }())
        let source = renderer.pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2400, height: 1200))
        }
        let request = ImageDecodeRequest(url: nil, pointSize: CGSize(width: 200, height: 200), scale: 3, mode: .fill)
        let decoded = await ImageDecoder.shared.decode(source, request: request)
        let image = try XCTUnwrap(decoded?.cgImage)
        // 填满 200pt 正方形需短边 600px，而不是把长边也压到 200px。
        XCTAssertEqual(image.width, 1200)
        XCTAssertEqual(image.height, 600)
        XCTAssertEqual(ImageDecoder.decodedCost(try XCTUnwrap(decoded)), image.bytesPerRow * image.height)
        XCTAssertGreaterThan(ImageDecoder.decodedCost(try XCTUnwrap(decoded)), source.count)
        let fitRequest = ImageDecodeRequest(url: nil, pointSize: CGSize(width: 200, height: 200), scale: 3, mode: .fit)
        let fitted = await ImageDecoder.shared.decode(source, request: fitRequest)
        XCTAssertEqual(fitted?.cgImage?.width, 600)
        XCTAssertEqual(fitted?.cgImage?.height, 300)
    }

    func testImageCacheSeparatesScaleAndLargeCover() {
        let url = URL(string: "https://images.test/cover.jpg")!
        let small = ImageDecodeRequest(url: url, pointSize: CGSize(width: 100, height: 75), scale: 2, mode: .fit)
        let retina = ImageDecodeRequest(url: url, pointSize: CGSize(width: 100, height: 75), scale: 3, mode: .fit)
        let large = ImageDecodeRequest(url: url, pointSize: CGSize(width: 400, height: 300), scale: 3, mode: .fit)
        XCTAssertNotEqual(small.cacheKey, retina.cacheKey)
        XCTAssertNotEqual(retina.cacheKey, large.cacheKey)
        XCTAssertEqual(large.maximumPixelDimension(sourceWidth: 4000, sourceHeight: 3000), 1200)
        XCTAssertNil(ImageDecodeRequest(url: url, pointSize: .zero, scale: 3, mode: .fit)
            .maximumPixelDimension(sourceWidth: 4000, sourceHeight: 3000))
    }

    func testReviewRetryCommitsTextAndSessionTogether() {
        var draft = ReviewEditorDraft()
        draft.load(snapshot: nil, sessionRevision: 4)
        XCTAssertNil(draft.sessionRevision)
        let snapshot = ReviewSnapshot(progress: nil, rating: 3, reviewText: "已有评论", completeness: .complete)
        draft.load(snapshot: snapshot, sessionRevision: 4)
        XCTAssertEqual(draft.reviewText, "已有评论")
        XCTAssertEqual(draft.sessionRevision, 4, "重试成功必须具有可保存的会话身份")
        draft.reset()
        XCTAssertEqual(draft.reviewText, "")
        XCTAssertNil(draft.sessionRevision)
        draft.load(snapshot: snapshot, sessionRevision: 6)
        XCTAssertEqual(draft.sessionRevision, 6)
    }

    func testPlayerShortContainerScrollsWithoutShrinkingControls() {
        for height in [CGFloat(280), 343, 375, 500] {
            let metrics = PlayerLayoutMetrics(contentHeight: height, width: 635, bottom: 10)
            XCTAssertTrue(metrics.requiresScrolling)
            XCTAssertGreaterThan(metrics.minimumContentHeight, height)
            XCTAssertGreaterThanOrEqual(metrics.controlsHeight, 44)
            XCTAssertGreaterThanOrEqual(metrics.footerHeight, 44)
        }
        let portrait = PlayerLayoutMetrics(contentHeight: 780, width: 358, bottom: 34)
        XCTAssertFalse(portrait.requiresScrolling)
        XCTAssertLessThanOrEqual(portrait.artworkMaxWidth, portrait.width)
        let narrow = PlayerLayoutMetrics(contentHeight: 300, width: 180, bottom: 10)
        XCTAssertLessThanOrEqual(narrow.artworkMaxWidth, narrow.width)
    }

    func testInlineSubtitleOffsetPreservesSurroundingPlayerLayout() {
        let metrics = PlayerLayoutMetrics(contentHeight: 780, width: 358, bottom: 34)

        XCTAssertEqual(metrics.titleHeight, 84,
                       "标题、社团与声优区域保持既有高度")
        XCTAssertEqual(metrics.sectionSpacing, 12,
                       "字幕偏移不能改变标题区与字幕行的间距")
        XCTAssertEqual(metrics.progressHeight, 80,
                       "字幕偏移不能扩大剪刀行或进度区")
        XCTAssertEqual(metrics.artworkMaxHeight, 268.5, accuracy: 0.001,
                       "字幕偏移不能挤压封面高度")
        XCTAssertFalse(metrics.requiresScrolling,
                       "字幕偏移不能让原本适配屏幕的布局转为滚动")
    }

    func testTrueStopCancelsPendingPresentation() async throws {
        let coordinator = PlayerPresentationCoordinator()
        coordinator.expand()
        coordinator.resetAfterPlaybackStopped()
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(coordinator.phase, .mini)
        XCTAssertEqual(coordinator.cardProgress, 0)
        XCTAssertEqual(coordinator.horizontalProgress, 0)
        XCTAssertEqual(coordinator.lyricsPresentationProgress, 1)
        XCTAssertFalse(coordinator.isAnimating)
        XCTAssertFalse(coordinator.isBouncing)
    }

}
