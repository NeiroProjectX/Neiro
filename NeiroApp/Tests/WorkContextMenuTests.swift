import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class WorkContextMenuTests: XCTestCase {
    func testCapturedWorkMenuCancelsOnlyAfterItsInitialThemeChanges() {
        let source = UIView()
        let controller = NeiroAnchoredMenuController(source: source, generation: 1, presentationStyle: .work)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        controller.setPageBackdrop([UIImage()], window: window)
        var cancellations = 0
        controller.onCancel = { cancellations += 1 }
        var environment = EnvironmentValues()
        environment.colorScheme = .dark
        controller.update(content: AnyView(Text("复制")), preview: nil, environment: environment)
        controller.update(content: AnyView(Text("复制")), preview: nil, environment: environment)
        XCTAssertEqual(cancellations, 0, "首次深色呈现不能被默认环境误判为主题切换")
        environment.colorScheme = .light
        controller.update(content: AnyView(Text("复制")), preview: nil, environment: environment)
        XCTAssertEqual(cancellations, 1)
    }

    func testSharedBackdropRetainsCurrentAppearanceUntilTransitionFinishes() {
        let backdrop = WorkMenuBackdropView()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        backdrop.setPageFrames([UIImage()], window: window)
        backdrop.configure(reduceTransparency: false)
        XCTAssertEqual(backdrop.pageImageOpacity, 1)
        backdrop.prepareTransition(isVisible: true)
        backdrop.configure(reduceTransparency: true)
        XCTAssertEqual(backdrop.pageImageOpacity, 1)
        backdrop.finishTransition(isVisible: true)
        XCTAssertEqual(backdrop.pageImageOpacity, 0)
        XCTAssertNotEqual(backdrop.backgroundColor, .clear)
        backdrop.finishTransition(isVisible: false)
        XCTAssertEqual(backdrop.backgroundColor, .clear)
        backdrop.configure(reduceTransparency: false)
        XCTAssertEqual(backdrop.pageImageOpacity, 0, "退出完成时必须已移交实时页面，不能撤窗时硬切旧截图")
        backdrop.finishTransition(isVisible: true)
        XCTAssertEqual(backdrop.pageImageOpacity, 1)
    }

    func testWorkCardButtonPreservesContentSizeAtMasonryWidthsAndLargeFonts() throws {
        let work = try JSONDecoder().decode(Work.self, from: Data(
            #"{"id":1,"title":"比较原作品卡片与原生按钮的多行标题高度，不允许瀑布流排版重叠","name":"社团名称","duration":7200,"age":"general"}"#.utf8))
        let suite = "WorkCardButtonTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let blocklist = BlocklistStore(defaults: defaults)
        for width in [CGFloat(156), 300] {
            for size in [DynamicTypeSize.large, .accessibility2] {
                let direct = UIHostingController(rootView: WorkCardContent(work: work, coverURL: nil)
                    .environment(\.dynamicTypeSize, size))
                let card = UIHostingController(rootView: WorkCard(work: work, coverURL: nil, onTap: {})
                    .environment(blocklist).environment(\.dynamicTypeSize, size))
                let directWindow = try makeWindow(root: direct)
                let cardWindow = try makeWindow(root: card)
                defer {
                    directWindow.isHidden = true; directWindow.rootViewController = nil
                    cardWindow.isHidden = true; cardWindow.rootViewController = nil
                }
                let proposal = CGSize(width: width, height: 1400)
                let expected = direct.sizeThatFits(in: proposal)
                let actual = card.sizeThatFits(in: proposal)
                XCTAssertGreaterThan(actual.height, 100)
                XCTAssertEqual(actual.height, expected.height, accuracy: 1)
                XCTAssertEqual(actual.width, width, accuracy: 0.5)
            }
        }
    }

    func testPageBackdropCropsWindowImageInsteadOfScalingItIntoSheet() throws {
        let root = UIViewController()
        let window = try makeWindow(root: root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let sheet = UIView(frame: CGRect(x: 20, y: 140, width: 350, height: 620))
        root.view.addSubview(sheet)
        let backdrop = WorkMenuBackdropView(frame: sheet.bounds)
        sheet.addSubview(backdrop)
        backdrop.setPageFrames([UIImage()], window: window)
        backdrop.layoutIfNeeded()
        let imageView = try XCTUnwrap(backdrop.subviews.first as? UIImageView)
        XCTAssertEqual(imageView.frame, backdrop.convert(window.bounds, from: window))
        XCTAssertEqual(imageView.frame.origin, CGPoint(x: -20, y: -140))
        XCTAssertEqual(imageView.frame.size, window.bounds.size)
        XCTAssertTrue(backdrop.clipsToBounds)
    }

    func testPreviewEntrancePreservesAspectRatioWhenSourceUsesAnotherLayout() {
        let source = CGRect(x: 25, y: 100, width: 140, height: 80)
        let target = CGRect(x: 16, y: 60, width: 320, height: 300)
        let transform = WorkMenuTransitionSurfaces.sourceTransform(from: source, to: target)
        XCTAssertEqual(transform.a, transform.d, accuracy: 0.0001)
        XCTAssertEqual(transform.b, 0)
        XCTAssertEqual(transform.c, 0)
        XCTAssertLessThanOrEqual(target.width * transform.a, source.width)
        XCTAssertLessThanOrEqual(target.height * transform.d, source.height)
        XCTAssertEqual(target.midX + transform.tx, source.midX, accuracy: 0.01)
        XCTAssertEqual(target.midY + transform.ty, source.midY, accuracy: 0.01)
        XCTAssertEqual(WorkMenuTransitionSurfaces.sourceTransform(from: .zero, to: target), .identity)
    }

    func testArtworkAlignmentDoesNotDependOnCardHeightOrScreenPosition() {
        let preview = UIView(frame: CGRect(x: 16, y: 140, width: 320, height: 380))
        let artwork = UIView(frame: CGRect(x: 10, y: 10, width: 300, height: 225))
        preview.addSubview(artwork)
        let parent = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        parent.addSubview(preview)
        let rest = preview.frame
        let target = artwork.convert(artwork.bounds, to: parent)
        for x in [CGFloat(16), 212] {
            for y in [CGFloat(60), 500, 760] {
                let source = CGRect(x: x, y: y, width: 162, height: 121.5)
                preview.transform = WorkMenuTransitionSurfaces.artworkTransform(viewFrame: rest, from: target, to: source)
                assertFrame(artwork.convert(artwork.bounds, to: parent), equals: source)
                XCTAssertEqual(preview.transform.a, preview.transform.d)
                preview.transform = .identity
            }
        }
    }

    func testWorkPreviewKeepsAlreadyDisplayedCoverOnFirstRender() throws {
        let work = try JSONDecoder().decode(Work.self, from: Data(
            #"{"id":1,"title":"完整标题的作品预览","name":"社团名称","age":"general"}"#.utf8))
        let url = URL(fileURLWithPath: "/work-menu-seeded-cover.png")
        let image = pageImage(size: CGSize(width: 160, height: 120),
                              sourceFrame: CGRect(x: 0, y: 0, width: 160, height: 120))
        let renderer = ImageRenderer(content: WorkCardContent(work: work, coverURL: url, showsFullTitle: true,
            initialCoverImage: RemoteImageSeed(url: url, image: image), isMenuPreview: true).frame(width: 300))
        renderer.scale = 1
        let rendered = try XCTUnwrap(renderer.uiImage?.cgImage)
        let crop = try XCTUnwrap(rendered.cropping(to: CGRect(x: 100, y: 100, width: 4, height: 4)))
        XCTAssertEqual(try rgbaPixel(of: crop), [255, 0, 0, 255], "新预览的第一帧须来自源卡片封面，不能等待重新解码")
    }

    func testSourceCapturePreservesFractionalSizeAndPartiallyVisibleCards() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let backdrop = WorkMenuBackdropView(frame: window.bounds)
        let redPage = pageImage(size: window.bounds.size, sourceFrame: window.bounds)
        backdrop.setPageFrames([redPage], window: window)
        let fractional = try XCTUnwrap(backdrop.sourceImage(in: CGRect(x: 10.5, y: 20.5, width: 30, height: 40)))
        XCTAssertEqual(fractional.size, CGSize(width: 30, height: 40), "不能用 integral 外扩裁片，再缩回源卡片造成像素偏移")
        let partial = try XCTUnwrap(backdrop.sourceImage(in: CGRect(x: 10, y: 80, width: 40, height: 60)))
        XCTAssertEqual(partial.size, CGSize(width: 40, height: 60))
        let pixels = try XCTUnwrap(partial.cgImage)
        XCTAssertEqual(try rgbaPixel(of: XCTUnwrap(pixels.cropping(to: CGRect(x: 10, y: 10, width: 2, height: 2)))), [255, 0, 0, 255])
        XCTAssertEqual(try rgbaPixel(of: XCTUnwrap(pixels.cropping(to: CGRect(x: 10, y: 40, width: 2, height: 2)))), [0, 0, 0, 0])
    }

    func testPreviewMeasuresVisibleArtworkAnchorWithNaturalAndScrollableContent() throws {
        let work = try JSONDecoder().decode(Work.self, from: Data(
            #"{"id":1,"title":"预览标题在大字号时保留完整内容并允许滚动，封面锚点仍须对应实际显示的候选布局","name":"社团名称","age":"general"}"#.utf8))
        for typeSize in [DynamicTypeSize.large, .accessibility3] {
            let artwork = WorkMenuArtworkTransition()
            var environment = EnvironmentValues()
            environment.workMenuArtworkTransition = artwork
            environment.dynamicTypeSize = typeSize
            let source = UIHostingController(rootView: WorkCardContent(work: work, coverURL: nil)
                .frame(width: 160).environment(\.self, environment))
            let root = UIViewController()
            root.addChild(source)
            root.view.addSubview(source.view)
            source.didMove(toParent: root)
            let window = try makeWindow(root: root)
            defer { window.isHidden = true; window.rootViewController = nil }
            source.view.frame = CGRect(x: 16, y: 200, width: 160, height: 400)
            source.view.layoutIfNeeded()
            let menu = NeiroAnchoredMenuController(source: source.view, generation: 1, presentationStyle: .work)
            menu.update(content: AnyView(NeiroMenuButton("复制标题") {}),
                        preview: AnyView(WorkCardContent(work: work, coverURL: nil, showsFullTitle: true,
                                                       isMenuPreview: true).padding(10)),
                        environment: environment)
            root.view.addSubview(menu.view)
            menu.view.frame = root.view.bounds
            menu.view.layoutIfNeeded()
            let anchors = try XCTUnwrap(menu.transitionArtworkViews)
            XCTAssertTrue(anchors.source.window === window)
            XCTAssertTrue(anchors.preview.window === window)
            XCTAssertEqual(anchors.source.bounds.width / anchors.source.bounds.height, 4 / 3, accuracy: 0.01)
            XCTAssertEqual(anchors.preview.bounds.width / anchors.preview.bounds.height, 4 / 3, accuracy: 0.01)
            XCTAssertTrue(anchors.preview.isDescendant(of: try XCTUnwrap(menu.transitionSurfaces).preview))
        }
    }

    func testMenuExpansionKeepsItsOwnTopRightAnchor() {
        let menu = UIView(frame: CGRect(x: 90, y: 438, width: 250, height: 280))
        let target = menu.frame
        let entrance = WorkMenuTransitionSurfaces.menuTransform(for: target)
        for step in 0...20 {
            let fraction = CGFloat(step) / 20
            menu.transform = CGAffineTransform(a: entrance.a + (1 - entrance.a) * fraction, b: 0, c: 0,
                                               d: entrance.d + (1 - entrance.d) * fraction,
                                               tx: entrance.tx * (1 - fraction), ty: entrance.ty * (1 - fraction))
            XCTAssertEqual(menu.frame.maxX, target.maxX, accuracy: 0.01)
            XCTAssertEqual(menu.frame.minY, target.minY, accuracy: 0.01)
            XCTAssertLessThanOrEqual(menu.frame.width, target.width + 0.01)
            XCTAssertLessThanOrEqual(menu.frame.height, target.height + 0.01)
        }
    }

    func testBackdropUnblursBeforeTransferringToLivePage() throws {
        let backdrop = WorkMenuBackdropView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let window = UIWindow(frame: backdrop.bounds)
        let frames = [UIColor.red, .green, .blue].map { color in
            UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10)).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 10, height: 10))
            }
        }
        backdrop.setPageFrames(frames, window: window)
        backdrop.prepareTransition(isVisible: false)
        XCTAssertTrue(backdrop.pageImage === frames.first)
        backdrop.animateTransition(isVisible: true, duration: 0.28)
        XCTAssertEqual(backdrop.pageImageOpacity, 1)
        XCTAssertTrue(backdrop.pageImage === frames.last)
        let imageView = try XCTUnwrap(backdrop.subviews.first as? UIImageView)
        let opening = try XCTUnwrap(imageView.layer.animation(forKey: "neiro.pageBlur") as? CAKeyframeAnimation)
        XCTAssertEqual(opening.values?.count, frames.count)
        backdrop.finishTransition(isVisible: true)
        XCTAssertNil(imageView.layer.animation(forKey: "neiro.pageBlur"))
        backdrop.prepareTransition(isVisible: true)
        backdrop.animateTransition(isVisible: false, duration: 0.24)
        XCTAssertEqual(backdrop.pageImageOpacity, 1)
        XCTAssertTrue(backdrop.pageImage === frames.first)
        backdrop.finishTransition(isVisible: false)
        XCTAssertTrue(backdrop.pageImage === frames.first)
        XCTAssertEqual(backdrop.pageImageOpacity, 0)
    }

    func testSourceReturnImageUsesCaptureFrameAndRejectsResizedOrDetachedSource() throws {
        let root = UIViewController()
        let window = try makeWindow(root: root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let source = UIView(frame: CGRect(x: 24, y: 100, width: 140, height: 80))
        root.view.addSubview(source)
        let captured = pageImage(size: window.bounds.size, sourceFrame: source.frame)
        let controller = NeiroAnchoredMenuController(source: source, generation: 1, presentationStyle: .work)
        controller.setPageBackdrop([captured], window: window)
        let image = try XCTUnwrap(controller.transitionSourceImage)
        XCTAssertEqual(image.size, source.frame.size)
        let pixels = try rgbaPixel(of: XCTUnwrap(image.cgImage))
        XCTAssertEqual(pixels, [255, 0, 0, 255], "裁片取打开时红色来源区域，而非移动后的蓝色页面")
        source.frame.origin = CGPoint(x: 220, y: 520)
        XCTAssertTrue(controller.transitionSourceImage === image)
        XCTAssertTrue(controller.transitionSourceView === source, "位置变化使用当前来源坐标，不能重裁旧截图")
        source.frame.size.width += 30
        XCTAssertNil(controller.transitionSourceView, "来源重新排版时应淡出，不能把旧裁片拉伸回去")
        source.frame.size.width -= 30
        source.removeFromSuperview()
        XCTAssertNil(controller.transitionSourceView)
    }

    func testDifferentHeightPreviewAndSourceCaptureShareArtworkPathUntilExactReturn() async throws {
        let root = UIViewController()
        let window = try makeWindow(root: root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let source = UIView(frame: CGRect(x: 24, y: 520, width: 160, height: 230))
        root.view.addSubview(source)
        let sourceArtwork = UIView(frame: CGRect(x: 0, y: 0, width: 160, height: 120))
        source.addSubview(sourceArtwork)
        let artwork = WorkMenuArtworkTransition()
        artwork.source = sourceArtwork
        var environment = EnvironmentValues()
        environment.workMenuArtworkTransition = artwork
        let menu = NeiroAnchoredMenuController(source: source, generation: 1, presentationStyle: .work)
        menu.setPageBackdrop([pageImage(size: window.bounds.size, sourceFrame: source.frame)], window: window)
        menu.update(content: AnyView(NeiroMenuButton("复制标题") {}),
                    preview: AnyView(Text("不同版式的预览").frame(width: 300, height: 300)),
                    environment: environment)
        root.view.addSubview(menu.view)
        menu.view.frame = root.view.bounds
        menu.view.layoutIfNeeded()
        let surfaces = try XCTUnwrap(menu.transitionSurfaces)
        let restingFrame = surfaces.preview.frame
        let previewArtwork = UIView(frame: CGRect(x: 10, y: 10, width: restingFrame.width - 20,
                                                  height: (restingFrame.width - 20) * 0.75))
        surfaces.preview.addSubview(previewArtwork)
        artwork.preview = previewArtwork
        let target = source.convert(source.bounds, to: surfaces.preview.superview)
        let fitting = WorkMenuTransitionSurfaces.sourceTransform(from: target, to: restingFrame)
        XCTAssertGreaterThan(abs(restingFrame.height * fitting.d - target.height), 10,
                             "覆盖整个预览按高度缩放无法匹配真实来源卡片的版式差异")
        let closing = WorkMenuAnimator(presenting: false, reduceMotion: false)
        let context = WorkMenuTestTransitionContext(container: root.view, from: menu, to: root)
        let animation = try XCTUnwrap(closing.interruptibleAnimator(using: context) as? UIViewPropertyAnimator)
        defer { if animation.state == .active { animation.stopAnimation(true) } }
        let returning = try XCTUnwrap(menu.view.subviews.first {
            $0.accessibilityIdentifier == "work-menu-source-return"
        } as? UIImageView)
        XCTAssertNotEqual(returning.frame, target, "来源裁片须跟随封面运动，不能固定在终点上交叉淡化")
        XCTAssertEqual(returning.contentMode, .scaleToFill)
        animation.startAnimation()
        animation.pauseAnimation()
        for progress in [CGFloat(0.2), 0.5, 0.7, 0.86, 0.96] {
            animation.fractionComplete = progress
            try await Task.sleep(for: .milliseconds(30))
            let previewLayer = try XCTUnwrap(surfaces.preview.layer.presentation())
            let sourceLayer = try XCTUnwrap(returning.layer.presentation())
            assertFrame(artworkFrame(previewArtwork.frame, in: previewLayer),
                        equals: artworkFrame(sourceArtwork.frame, in: sourceLayer), accuracy: 0.5)
            XCTAssertGreaterThan(sourceLayer.frame.width, target.width,
                                 "不能提前到终点，再留下静止的交接尾段")
        }
        animation.stopAnimation(false)
        animation.finishAnimation(at: .end)
        closing.animationEnded(true)
        XCTAssertNil(returning.superview)
        XCTAssertEqual(surfaces.preview.alpha, 0)
        XCTAssertEqual(surfaces.backdrop.pageImageOpacity, 0, "完成回调前旧截图已透明，撤窗不会再切换页面")
    }

    private func artworkFrame(_ localFrame: CGRect, in layer: CALayer) -> CGRect {
        localFrame.offsetBy(dx: -layer.bounds.midX, dy: -layer.bounds.midY)
            .applying(CATransform3DGetAffineTransform(layer.transform))
            .offsetBy(dx: layer.position.x, dy: layer.position.y)
    }

    private func assertFrame(_ actual: CGRect, equals expected: CGRect, accuracy: CGFloat = 0.01,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.minX, expected.minX, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(actual.minY, expected.minY, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(actual.width, expected.width, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(actual.height, expected.height, accuracy: accuracy, file: file, line: line)
    }

    private func pageImage(size: CGSize, sourceFrame: CGRect) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.red.setFill()
            context.fill(sourceFrame)
        }
    }

    private func rgbaPixel(of image: CGImage) throws -> [UInt8] {
        var pixel = [UInt8](repeating: 0, count: 4)
        try pixel.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 1, height: 1,
                                                  bitsPerComponent: 8, bytesPerRow: 4,
                                                  space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                                    | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return pixel
    }

    func testMenuAnimationWaitsForPreviewAndDisappearsBeforePreviewReturns() async throws {
        let root = UIViewController()
        let window = try makeWindow(root: root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let source = UIView(frame: CGRect(x: 210, y: 520, width: 160, height: 230))
        root.view.addSubview(source)
        let menu = NeiroAnchoredMenuController(source: source, generation: 1, presentationStyle: .work)
        menu.update(content: AnyView(NeiroMenuButton("复制标题") {}),
                    preview: AnyView(Text("预览").frame(width: 300, height: 300)), environment: EnvironmentValues())
        let opening = WorkMenuAnimator(presenting: true, reduceMotion: false)
        let openingContext = WorkMenuTestTransitionContext(container: root.view, from: root, to: menu)
        let animator = try XCTUnwrap(opening.interruptibleAnimator(using: openingContext) as? UIViewPropertyAnimator)
        defer { if animator.state == .active { animator.stopAnimation(true) } }
        let surfaces = try XCTUnwrap(menu.transitionSurfaces)
        XCTAssertEqual(surfaces.preview.alpha, 1, "卡片移动时保持不透明，不与原卡片长时间交叉淡化")
        XCTAssertEqual(surfaces.menu.alpha, 0)
        animator.startAnimation()
        animator.pauseAnimation()
        animator.fractionComplete = 0.1
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertLessThan(try XCTUnwrap(surfaces.menu.layer.presentation()).opacity, 0.05)
        animator.stopAnimation(false)
        animator.finishAnimation(at: .end)
        opening.animationEnded(true)
        let closing = WorkMenuAnimator(presenting: false, reduceMotion: false)
        let closingContext = WorkMenuTestTransitionContext(container: root.view, from: menu, to: root)
        let retract = try XCTUnwrap(closing.interruptibleAnimator(using: closingContext) as? UIViewPropertyAnimator)
        defer { if retract.state == .active { retract.stopAnimation(true) } }
        retract.startAnimation()
        retract.pauseAnimation()
        retract.fractionComplete = 0.5
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertLessThan(try XCTUnwrap(surfaces.menu.layer.presentation()).opacity, 0.05)
        XCTAssertGreaterThan(try XCTUnwrap(surfaces.preview.layer.presentation()).opacity, 0.95)
        retract.stopAnimation(false)
        retract.finishAnimation(at: .end)
        closing.animationEnded(true)
        XCTAssertEqual(surfaces.preview.transform, .identity)
        XCTAssertEqual(surfaces.menu.transform, .identity)
        XCTAssertEqual(surfaces.preview.alpha, 0)
    }
    func testHostingLayoutDoesNotRewriteGeometryDuringMenuTransition() throws {
        let root = UIViewController()
        let window = try makeWindow(root: root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let source = UIView(frame: CGRect(x: 208, y: 500, width: 166, height: 230))
        root.view.addSubview(source)
        let controller = NeiroAnchoredMenuController(source: source, generation: 1, presentationStyle: .work)
        controller.update(content: AnyView(NeiroMenuButton("复制标题") {}),
                          preview: AnyView(Text("完整作品预览").frame(width: 300, height: 300)),
                          environment: EnvironmentValues())
        root.addChild(controller)
        root.view.addSubview(controller.view)
        controller.didMove(toParent: root)
        controller.view.frame = root.view.bounds
        controller.view.layoutIfNeeded()
        let surfaces = try XCTUnwrap(controller.transitionSurfaces)
        let previewBounds = surfaces.preview.bounds
        let previewCenter = surfaces.preview.center
        let menuBounds = surfaces.menu.bounds
        let menuCenter = surfaces.menu.center
        controller.setTransitionInProgress(true)
        surfaces.preview.transform = CGAffineTransform(scaleX: 0.5, y: 0.5).translatedBy(x: 100, y: 180)
        surfaces.menu.transform = CGAffineTransform(scaleX: 0.5, y: 0.5).translatedBy(x: 100, y: 120)
        // 转场时来源与 hosting 的尺寸回调可以继续请求布局，但不得修改正在运动的表面。
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        controller.viewDidLayoutSubviews()
        XCTAssertEqual(surfaces.preview.bounds, previewBounds)
        XCTAssertEqual(surfaces.preview.center, previewCenter)
        XCTAssertEqual(surfaces.menu.bounds, menuBounds)
        XCTAssertEqual(surfaces.menu.center, menuCenter)
        surfaces.preview.transform = .identity
        surfaces.menu.transform = .identity
        controller.setTransitionInProgress(false)
        controller.view.layoutIfNeeded()
        XCTAssertGreaterThan(surfaces.menu.frame.minY, surfaces.preview.frame.maxY)
    }

    private func makeWindow(root: UIViewController, size: CGSize = CGSize(width: 390, height: 844)) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = root
        window.isHidden = false
        root.view.frame = window.bounds
        root.view.setNeedsLayout()
        root.view.layoutIfNeeded()
        return window
    }

}

@MainActor
private final class WorkMenuTestTransitionContext: NSObject, UIViewControllerContextTransitioning {
    let containerView: UIView
    let from: UIViewController
    let to: UIViewController
    let isAnimated = true
    let isInteractive = false
    let transitionWasCancelled = false
    let presentationStyle = UIModalPresentationStyle.custom
    let targetTransform = CGAffineTransform.identity
    init(container: UIView, from: UIViewController, to: UIViewController) {
        containerView = container; self.from = from; self.to = to
    }
    func updateInteractiveTransition(_ percentComplete: CGFloat) {}
    func finishInteractiveTransition() {}
    func cancelInteractiveTransition() {}
    func pauseInteractiveTransition() {}
    func completeTransition(_ didComplete: Bool) {}
    func viewController(forKey key: UITransitionContextViewControllerKey) -> UIViewController? { key == .from ? from : to }
    func view(forKey key: UITransitionContextViewKey) -> UIView? { key == .from ? from.view : to.view }
    func initialFrame(for vc: UIViewController) -> CGRect { containerView.bounds }
    func finalFrame(for vc: UIViewController) -> CGRect { containerView.bounds }
}
