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

    func testTrackInfoLayoutPolicyDropsOffsetOnlyWhenSubtitlesHiddenOrUnavailable() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TrackInfoPolicy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let library = SubtitleLibraryStore(directory: directory)
        let withSubTrack = AudioTrack(
            id: "sub", title: "01.mp3", streamUrl: "https://audio.example/1",
            lyricUrl: "https://lyrics.example/1.lrc", mediaRoute: .asmrOne
        )
        let plainTrack = AudioTrack(
            id: "plain", title: "02.mp3", streamUrl: "https://audio.example/2",
            lyricUrl: nil, mediaRoute: .asmrOne
        )
        let withSubRequest = SubtitlePlaybackRequest(track: withSubTrack, library: library)
        let noSubRequest = SubtitlePlaybackRequest(track: plainTrack, library: library)
        let syncedDoc = SubtitleDocument(
            entries: [TimedSubtitle(id: 0, index: 0, start: 2, end: 5, text: "line")],
            isSynchronized: true
        )
        let unsyncedDoc = SubtitleDocument(
            entries: [TimedSubtitle(id: 0, index: 0, start: 0, end: 0, text: "plain")],
            isSynchronized: false
        )

        XCTAssertFalse(PlayerTrackInfoLayoutPolicy.reservesInlineSubtitleSpace(
            showInlineSubtitle: false, request: withSubRequest, state: .loaded(syncedDoc)))
        XCTAssertFalse(PlayerTrackInfoLayoutPolicy.reservesInlineSubtitleSpace(
            showInlineSubtitle: true, request: noSubRequest, state: .loaded(syncedDoc)))
        XCTAssertTrue(PlayerTrackInfoLayoutPolicy.reservesInlineSubtitleSpace(
            showInlineSubtitle: true, request: withSubRequest, state: .loading))
        XCTAssertTrue(PlayerTrackInfoLayoutPolicy.reservesInlineSubtitleSpace(
            showInlineSubtitle: true, request: withSubRequest, state: .loaded(syncedDoc)))
        XCTAssertFalse(PlayerTrackInfoLayoutPolicy.reservesInlineSubtitleSpace(
            showInlineSubtitle: true, request: withSubRequest, state: .loaded(unsyncedDoc)))
        XCTAssertFalse(PlayerTrackInfoLayoutPolicy.reservesInlineSubtitleSpace(
            showInlineSubtitle: true, request: withSubRequest, state: .failed("err")))
        XCTAssertGreaterThan(PlayerTrackInfoLayoutPolicy.compactTitleDropOffset, 0)
        XCTAssertGreaterThan(PlayerTrackInfoLayoutPolicy.compactChevronDropOffset, 0)
    }

    func testTimelineFineScrubbingTracksDeltasAndPrecisionTiersSmoothly() {
        var session = TimelineScrubSession()
        session.begin(at: CGPoint(x: 150, y: 20), initialRatio: 0.5)
        XCTAssertEqual(session.ratio, 0.5, accuracy: 0.0001)
        XCTAssertEqual(session.precision, .normal)

        // 水平拖拽、纵向未超阈值：1:1 位移（300pt 宽度下 +30pt = +0.1）
        let step1 = session.update(location: CGPoint(x: 180, y: 30), width: 300)
        XCTAssertFalse(step1.precisionChanged)
        XCTAssertEqual(step1.ratio, 0.6, accuracy: 0.0001)

        // 上滑进入半速档（>= 36pt）：无跳变，后续 +30pt 只前进 0.05
        let step2 = session.update(location: CGPoint(x: 210, y: -25), width: 300)
        XCTAssertTrue(step2.precisionChanged)
        XCTAssertEqual(session.precision, .half)
        XCTAssertEqual(step2.ratio, 0.65, accuracy: 0.0001)

        // 继续上滑进入精细档（>= 76pt）：后续 -40pt 以 0.25x 只回退 0.0333
        let step3 = session.update(location: CGPoint(x: 170, y: -65), width: 300)
        XCTAssertTrue(step3.precisionChanged)
        XCTAssertEqual(session.precision, .fine)
        XCTAssertEqual(step3.ratio, 0.65 - (40.0 / 300.0) * 0.25, accuracy: 0.0001)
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

    func testAvatarShapeAndRoundedHexagonGeometry() {
        XCTAssertEqual(AvatarShape.circle, .circle)
        XCTAssertEqual(AvatarShape.roundedSquare(14), .roundedSquare(14))
        XCTAssertEqual(AvatarShape.roundedHexagon, .roundedHexagon)
        XCTAssertNotEqual(AvatarShape.circle, .roundedHexagon)

        let shape = RoundedHexagonShape()
        let path = shape.path(in: CGRect(x: 0, y: 0, width: 80, height: 80))
        XCTAssertFalse(path.isEmpty)
        XCTAssertTrue(path.boundingRect.width > 60)
        XCTAssertTrue(path.boundingRect.height > 70)

        XCTAssertEqual(AvatarView.opticalSize(for: .roundedHexagon, slotSize: 40), 40)
        XCTAssertEqual(AvatarView.opticalSize(for: .circle, slotSize: 40), 36)
        XCTAssertEqual(AvatarView.opticalSize(for: .roundedSquare(11), slotSize: 40), 33)
    }
}
