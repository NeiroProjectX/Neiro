import SwiftUI
import UIKit
import XCTest
import Observation
@testable import Neiro

@MainActor
final class PlayerDetailPresentationTests: XCTestCase {
    func testDetailUIKitAndSwiftUIFollowSourceAppearanceInBothDirections() async throws {
        let model = PlayerDetailTestModel()
        let root = UIHostingController(rootView: PlayerDetailAppearanceRoot(model: model))
        let window = try window(root: root)
        window.overrideUserInterfaceStyle = .dark
        defer { window.isHidden = true; window.rootViewController = nil }
        model.request = PlayerDetailRequest(work: try work(title: "播放器外观桥接"))
        try await waitUntil { findPresenter(in: root)?.phase == .shown && model.resolvedScheme == .light }
        let presenter = try XCTUnwrap(findPresenter(in: root))
        let detail = try XCTUnwrap(presenter.detail)
        XCTAssertEqual(detail.traitCollection.userInterfaceStyle, .light)
        for scheme in [ColorScheme.dark, .light, .dark] {
            model.colorScheme = scheme
            let expected: UIUserInterfaceStyle = scheme == .dark ? .dark : .light
            try await waitUntil {
                model.resolvedScheme == scheme && detail.traitCollection.userInterfaceStyle == expected
            }
            XCTAssertTrue(presenter.detail === detail, "外观更新不能重建详情或重置浏览位置")
        }
        try XCTUnwrap(model.dismissAction).callAsFunction()
        try await waitUntil { presenter.phase == .idle }
        XCTAssertEqual(model.dismissCount, 1, "外观桥接不能覆盖详情自身的 dismiss 环境")
    }

    func testArtworkUIKitTraitFollowsSwiftUIEnvironmentInsteadOfOppositeWindow() async throws {
        let model = PlayerDetailTestModel()
        let endpoint = PlayerDetailArtworkEndpoint()
        let root = UIHostingController(rootView: PlayerArtworkAppearanceRoot(model: model, endpoint: endpoint))
        let window = try window(root: root)
        window.overrideUserInterfaceStyle = .dark
        defer { window.isHidden = true; window.rootViewController = nil }
        for scheme in [ColorScheme.light, .dark, .light] {
            model.colorScheme = scheme
            let expected: UIUserInterfaceStyle = scheme == .dark ? .dark : .light
            try await waitUntil { endpoint.view?.traitCollection.userInterfaceStyle == expected }
        }
    }

    func testNativeDismissClosesDetailBindingAndPreservesParentSheet() async throws {
        let model = PlayerDetailTestModel()
        let root = UIViewController()
        let window = try window(root: root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let sheet = UIHostingController(rootView: PlayerDetailTestRoot(model: model))
        sheet.modalPresentationStyle = .pageSheet
        await withCheckedContinuation { continuation in root.present(sheet, animated: false) { continuation.resume() } }
        model.request = PlayerDetailRequest(work: try work(title: "原作品"))
        try await waitUntil { findPresenter(in: sheet)?.phase == .shown && model.dismissAction != nil }
        let presenter = try XCTUnwrap(findPresenter(in: sheet))
        let detail = try XCTUnwrap(presenter.detail)
        XCTAssertTrue(root.presentedViewController === sheet)
        XCTAssertEqual(detail.work.title, "原作品")
        XCTAssertEqual(detail.view.transform, .identity)

        // 直接执行详情 SwiftUI 环境中的原生 dismiss，不能误关来源 sheet。
        try XCTUnwrap(model.dismissAction).callAsFunction()
        try await waitUntil { presenter.phase == .idle }
        XCTAssertNil(model.request)
        XCTAssertEqual(model.dismissCount, 1)
        XCTAssertTrue(root.presentedViewController === sheet)
        XCTAssertNil(sheet.presentedViewController)
    }

    func testInteractiveCancellationKeepsSnapshotAndNavigationThenCanFinish() async throws {
        let model = PlayerDetailTestModel()
        let root = UIHostingController(rootView: PlayerDetailTestRoot(model: model))
        let window = try window(root: root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let request = PlayerDetailRequest(work: try work(title: "不可替换的快照"))
        model.request = request
        try await waitUntil { findPresenter(in: root)?.phase == .shown }
        let presenter = try XCTUnwrap(findPresenter(in: root))
        let detail = try XCTUnwrap(presenter.detail)
        let driver = try XCTUnwrap(presenter.beginInteractiveDismissal())
        driver.update(0.4)
        XCTAssertEqual(detail.view.transform, .identity)
        driver.cancel()
        try await waitUntil { presenter.phase == .shown }
        XCTAssertTrue(presenter.detail === detail)
        XCTAssertEqual(presenter.detail?.request.id, request.id)
        XCTAssertEqual(model.dismissCount, 0)

        model.panel.present(Text("详情内浮层"))
        try await waitUntil { !presenter.canBeginInteractiveDismissal() }
        XCTAssertNil(presenter.beginInteractiveDismissal(), "浮层未关闭前不应拖走底下详情")
        model.panel.dismiss()
        try await waitUntil { presenter.canBeginInteractiveDismissal() }

        model.path = [1]
        try await waitUntil("详情子页未及时关闭根页手势门禁；\(dismissalState(presenter))") {
            !presenter.canBeginInteractiveDismissal()
        }
        XCTAssertFalse(presenter.canBeginInteractiveDismissal(), "深层详情仍交由原生 pop")
        // 入栈已能关闭手势门禁，但 SwiftUI 尚未完成 push；此时回写空路径会与导航同步竞争。
        try await waitUntil("详情子页未完成 push；\(dismissalState(presenter))") {
            navigationIsSettled(in: detail, depth: 2)
        }
        model.path = []
        try await waitUntil("详情未返回稳定根页；\(dismissalState(presenter))") {
            navigationIsSettled(in: detail, depth: 1)
        }
        try await waitUntil("根页关闭门禁未恢复；\(dismissalState(presenter))") {
            presenter.canBeginInteractiveDismissal()
        }
        let finishing = try XCTUnwrap(presenter.beginInteractiveDismissal())
        finishing.update(0.7)
        finishing.finish()
        try await waitUntil { presenter.phase == .idle }
        XCTAssertNil(model.request)
        XCTAssertEqual(model.dismissCount, 1)
    }

    func testCancelledGestureReconcilesClearedAndReplacedRequests() async throws {
        let root = UIViewController()
        let window = try window(root: root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let presenter = PlayerDetailPresenter()
        install(presenter, in: root)
        var closed: [UUID] = []
        let a = PlayerDetailRequest(work: try work(title: "A"))
        let b = PlayerDetailRequest(work: try work(title: "B"))
        let content: (Work) -> AnyView = { AnyView(Text($0.title).frame(maxWidth: .infinity, maxHeight: .infinity)) }
        presenter.update(request: a, reduceMotion: true, content: content) { closed.append($0) }
        try await waitUntil { presenter.phase == .shown }
        let first = try XCTUnwrap(presenter.beginInteractiveDismissal())
        first.update(0.3)
        presenter.update(request: b, reduceMotion: true, content: content) { closed.append($0) }
        first.cancel()
        try await waitUntil { presenter.phase == .shown && presenter.detail?.request.id == b.id }
        XCTAssertEqual(presenter.detail?.work.title, "B")
        XCTAssertEqual(closed, [a.id])
        let second = try XCTUnwrap(presenter.beginInteractiveDismissal())
        second.update(0.3)
        presenter.update(request: nil, reduceMotion: true, content: content) { closed.append($0) }
        second.cancel()
        try await waitUntil { presenter.phase == .idle }
        XCTAssertEqual(closed, [a.id, b.id])
        XCTAssertNil(root.presentedViewController)
    }

    func testRemovingAndReleasingPresenterDuringOpeningLeavesNoOrphanDetail() async throws {
        let root = UIViewController()
        let window = try window(root: root)
        defer { window.isHidden = true; window.rootViewController = nil }
        var presenter: PlayerDetailPresenter? = PlayerDetailPresenter()
        weak var releasedPresenter = presenter
        install(try XCTUnwrap(presenter), in: root)
        presenter?.update(request: PlayerDetailRequest(work: try work(title: "拆卸期间")), reduceMotion: false,
                          content: { AnyView(Text($0.title)) }, onDismiss: { _ in })
        XCTAssertEqual(presenter?.phase, .presenting)
        presenter?.tearDown()
        presenter?.willMove(toParent: nil)
        presenter?.view.removeFromSuperview()
        presenter?.removeFromParent()
        presenter = nil
        try await waitUntil { root.presentedViewController == nil && releasedPresenter == nil }
    }

    func testVerticalDismissalAcceptsContentAtTopButRejectsMiddleHorizontalAndControls() {
        let root = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        let scroll = UIScrollView(frame: root.bounds)
        scroll.contentSize = CGSize(width: 390, height: 1600)
        scroll.contentInset.top = 20
        root.addSubview(scroll)
        scroll.contentOffset.y = -scroll.adjustedContentInset.top
        XCTAssertTrue(PlayerDetailPresenter.canStartVerticalDismissal(at: CGPoint(x: 100, y: 240), in: root))
        scroll.contentOffset.y = 200
        XCTAssertFalse(PlayerDetailPresenter.canStartVerticalDismissal(at: CGPoint(x: 100, y: 240), in: root))

        scroll.contentOffset.y = -scroll.adjustedContentInset.top
        let horizontal = UIScrollView(frame: CGRect(x: 0, y: 100, width: 390, height: 80))
        horizontal.contentSize = CGSize(width: 800, height: 80)
        scroll.addSubview(horizontal)
        XCTAssertFalse(PlayerDetailPresenter.canStartVerticalDismissal(at: CGPoint(x: 100, y: 150), in: root))
        let field = UITextField(frame: CGRect(x: 0, y: 300, width: 300, height: 44))
        scroll.addSubview(field)
        XCTAssertFalse(PlayerDetailPresenter.canStartVerticalDismissal(at: CGPoint(x: 100, y: 340), in: root))
    }

    func testArtworkTransitionUsesRealImageAndDelaysContentAcrossIntermediateFrames() async throws {
        let fixture = try artworkFixture()
        defer { fixture.window.isHidden = true; fixture.window.rootViewController = nil }
        let transition = PlayerDetailAnimator(presenting: true, reduceMotion: false, completion: { _ in })
        let animator = try XCTUnwrap(transition.interruptibleAnimator(using: fixture.context) as? UIViewPropertyAnimator)
        defer {
            if animator.state == .active { animator.stopAnimation(true) }
            transition.animationEnded(true)
        }
        XCTAssertTrue((transition.interruptibleAnimator(using: fixture.context) as AnyObject) === animator)
        let bridge = try XCTUnwrap(fixture.context.containerView.subviews.compactMap { $0 as? UIImageView }
            .first { $0 !== fixture.sourceView })
        let target = try XCTUnwrap(fixture.artwork.destination.view)
        let targetFrame = target.convert(target.bounds, to: fixture.context.containerView)
        XCTAssertTrue(bridge.image === fixture.image, "不能用目标加载占位替代播放器已经显示的封面")
        XCTAssertEqual(bridge.frame, fixture.sourceView.frame)
        XCTAssertEqual(fixture.sourceView.alpha, 0)
        XCTAssertEqual(target.alpha, 0)

        animator.startAnimation()
        animator.pauseAnimation()
        var previousWidth = fixture.sourceView.bounds.width
        for progress: CGFloat in [0.15, 0.5, 0.85] {
            animator.fractionComplete = progress
            try await Task.sleep(for: .milliseconds(30))
            let layer = try XCTUnwrap(bridge.layer.presentation())
            let contentLayer = try XCTUnwrap(fixture.detail.view.layer.presentation())
            XCTAssertGreaterThan(layer.frame.width, previousWidth)
            XCTAssertLessThan(layer.frame.width, targetFrame.width)
            XCTAssertEqual(layer.opacity, 1)
            XCTAssertTrue(bridge.image === fixture.image)
            XCTAssertEqual(fixture.detail.view.transform, .identity, "仅封面移动，文字不缩放")
            if progress < 0.28 { XCTAssertLessThan(contentLayer.opacity, 0.02) }
            else {
                XCTAssertGreaterThan(contentLayer.opacity, 0)
                XCTAssertLessThan(contentLayer.opacity, 1)
            }
            previousWidth = layer.frame.width
            let attachment = XCTAttachment(image: renderWindow(fixture.window))
            attachment.name = "player-detail-open-\(progress)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        animator.stopAnimation(false)
        animator.finishAnimation(at: .end)
        XCTAssertEqual(fixture.context.didComplete, true)
        XCTAssertNil(bridge.superview)
        XCTAssertEqual(fixture.sourceView.alpha, 1)
        XCTAssertEqual(target.alpha, 1)
    }

    func testArtworkCancellationRestoresBothHostsAndDismissalOnlyFades() async throws {
        let fixture = try artworkFixture()
        defer { fixture.window.isHidden = true; fixture.window.rootViewController = nil }
        let opening = PlayerDetailAnimator(presenting: true, reduceMotion: false, completion: { _ in })
        let first = try XCTUnwrap(opening.interruptibleAnimator(using: fixture.context) as? UIViewPropertyAnimator)
        let target = try XCTUnwrap(fixture.artwork.destination.view)
        first.startAnimation()
        first.pauseAnimation()
        first.fractionComplete = 0.5
        fixture.context.cancelInteractiveTransition()
        first.stopAnimation(false)
        first.finishAnimation(at: .start)
        opening.animationEnded(false)
        XCTAssertEqual(fixture.context.didComplete, false)
        XCTAssertEqual(fixture.sourceView.alpha, 1)
        XCTAssertEqual(target.alpha, 1)
        XCTAssertEqual(fixture.detail.view.alpha, 0)

        fixture.detail.view.alpha = 1
        let context = PlayerDetailTestTransitionContext(container: fixture.context.containerView,
                                                       from: fixture.detail, to: fixture.root)
        let closing = PlayerDetailAnimator(presenting: false, reduceMotion: false, completion: { _ in })
        let second = try XCTUnwrap(closing.interruptibleAnimator(using: context) as? UIViewPropertyAnimator)
        defer {
            if second.state == .active { second.stopAnimation(true) }
            closing.animationEnded(false)
        }
        second.startAnimation()
        second.pauseAnimation()
        second.fractionComplete = 0.5
        try await Task.sleep(for: .milliseconds(30))
        let opacity = try XCTUnwrap(fixture.detail.view.layer.presentation()).opacity
        XCTAssertGreaterThan(opacity, 0.1)
        XCTAssertLessThan(opacity, 0.9)
        XCTAssertEqual(fixture.detail.view.transform, .identity)
        XCTAssertEqual(fixture.sourceView.alpha, 1)
        XCTAssertEqual(fixture.context.containerView.subviews.compactMap { $0 as? UIImageView }.count, 1,
                       "返回不得再创建缩回封面的图像")
        context.cancelInteractiveTransition()
        second.stopAnimation(false)
        second.finishAnimation(at: .start)
        XCTAssertEqual(context.didComplete, false)
        XCTAssertEqual(fixture.detail.view.alpha, 1)
    }

    func testReducedMotionAndChangedSourceDoNotMoveOrHideArtwork() throws {
        for reduceMotion in [true, false] {
            let fixture = try artworkFixture()
            defer { fixture.window.isHidden = true; fixture.window.rootViewController = nil }
            if !reduceMotion {
                fixture.source.attach(fixture.sourceView, workID: 2, url: fixture.artwork.url, cornerRadius: 12)
            }
            let transition = PlayerDetailAnimator(presenting: true, reduceMotion: reduceMotion, completion: { _ in })
            let animator = try XCTUnwrap(transition.interruptibleAnimator(using: fixture.context) as? UIViewPropertyAnimator)
            XCTAssertEqual(fixture.sourceView.alpha, 1)
            XCTAssertEqual(fixture.context.containerView.subviews.compactMap { $0 as? UIImageView }.count, 1)
            animator.startAnimation()
            animator.stopAnimation(false)
            animator.finishAnimation(at: .end)
            transition.animationEnded(true)
        }
    }

    func testSeededRemoteImageRendersItsFirstFrameWithoutLoadingPlaceholder() throws {
        let image = artworkImage()
        let url = URL(fileURLWithPath: "/neiro-transition-test-image.png")
        let seed = RemoteImageSeed(url: url, image: image)
        for size in [CGSize(width: 160, height: 120), CGSize(width: 358, height: 268.5)] {
            let renderer = ImageRenderer(content: RemoteImage(url: url, contentMode: .fit, initialImage: seed)
                .frame(width: size.width, height: size.height))
            renderer.scale = 1
            let rendered = try XCTUnwrap(renderer.uiImage)
            try assertColor(rendered, at: CGPoint(x: size.width * 0.25, y: size.height * 0.5), expected: [1, 0, 0])
            try assertColor(rendered, at: CGPoint(x: size.width * 0.75, y: size.height * 0.5), expected: [0, 0, 1])
        }
        let otherURL = URL(fileURLWithPath: "/neiro-different-work.png")
        let mismatched = ImageRenderer(content: RemoteImage(url: otherURL, contentMode: .fit, initialImage: seed)
            .frame(width: 160, height: 120))
        mismatched.scale = 1
        let colors = try pixel(try XCTUnwrap(mismatched.uiImage), at: CGPoint(x: 40, y: 60))
        XCTAssertGreaterThan(abs(colors[0] - 1) + colors[1] + colors[2], 0.2,
                             "另一个 URL 不能显示旧封面种子")
    }

    func testArtworkCaptureRejectsMismatchedIdentityAndDetachedSource() throws {
        let fixture = try artworkFixture()
        defer { fixture.window.isHidden = true; fixture.window.rootViewController = nil }
        XCTAssertNil(fixture.source.capture(workID: 2, url: fixture.artwork.url))
        XCTAssertNil(fixture.source.capture(workID: 1, url: URL(fileURLWithPath: "/other.png")))
        fixture.sourceView.removeFromSuperview()
        XCTAssertNil(fixture.source.capture(workID: 1, url: fixture.artwork.url))
        for frame in [CGRect.zero, CGRect(x: 0, y: 0, width: -1, height: 4),
                      CGRect(x: CGFloat.infinity, y: 0, width: 4, height: 4)] {
            XCTAssertFalse(PlayerDetailArtworkEndpoint.isUsable(frame))
        }
    }

    func testRequestChangeRejectsLoadedPreviousArtworkBeforeLoaderRestarts() {
        let previousURL = URL(fileURLWithPath: "/neiro-previous-artwork.png")
        let requestedURL = URL(fileURLWithPath: "/neiro-requested-artwork.png")
        let previousImage = artworkImage()
        let seedImage = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 60)).image { context in
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 80, height: 60))
        }
        let seed = RemoteImageSeed(url: requestedURL, image: seedImage)
        XCTAssertTrue(RemoteImage.imageForDisplay(url: requestedURL, loadedURL: previousURL,
            loadedImage: previousImage, initialImage: seed) === seedImage)
        XCTAssertNil(RemoteImage.imageForDisplay(url: requestedURL, loadedURL: previousURL,
            loadedImage: previousImage, initialImage: nil))
        XCTAssertTrue(RemoteImage.imageForDisplay(url: requestedURL, loadedURL: requestedURL,
            loadedImage: previousImage, initialImage: seed) === previousImage,
                      "当前 URL 解码完成后应交接到新解码结果")
        XCTAssertNil(RemoteImage.imageForDisplay(url: nil, loadedURL: previousURL,
            loadedImage: previousImage, initialImage: seed))
    }

    private func artworkFixture() throws -> PlayerDetailArtworkTestFixture {
        let root = UIViewController()
        root.view.backgroundColor = .black
        let window = try window(root: root)
        let image = artworkImage()
        let sourceView = UIImageView(image: image)
        sourceView.frame = CGRect(x: 80, y: 260, width: 230, height: 172.5)
        root.view.addSubview(sourceView)
        let source = PlayerDetailArtworkEndpoint()
        let url = URL(fileURLWithPath: "/neiro-transition-test-image.png")
        source.attach(sourceView, workID: 1, url: url, cornerRadius: 12)
        source.receive(image, from: url)
        let artwork = try XCTUnwrap(source.capture(workID: 1, url: url))
        let request = PlayerDetailRequest(work: try work(title: "真实封面"), artwork: artwork)
        let detail = PlayerDetailHostingController(request: request,
            rootView: AnyView(PlayerDetailArtworkTestDestination(artwork: artwork)))
        let context = PlayerDetailTestTransitionContext(container: root.view, from: root, to: detail)
        return PlayerDetailArtworkTestFixture(root: root, window: window, image: image,
            sourceView: sourceView, source: source, artwork: artwork, detail: detail, context: context)
    }

    private func artworkImage() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 80, height: 60)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
            UIColor.blue.setFill()
            context.fill(CGRect(x: 40, y: 0, width: 40, height: 60))
        }
    }

    private func renderWindow(_ window: UIWindow) -> UIImage {
        UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
    }

    private func assertColor(_ image: UIImage, at point: CGPoint, expected: [CGFloat]) throws {
        let actual = try pixel(image, at: point)
        for index in 0..<3 { XCTAssertEqual(actual[index], expected[index], accuracy: 0.08) }
    }

    private func pixel(_ image: UIImage, at point: CGPoint) throws -> [CGFloat] {
        let crop = try XCTUnwrap(image.cgImage?.cropping(to: CGRect(x: point.x, y: point.y, width: 1, height: 1)))
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return bytes.prefix(3).map { CGFloat($0) / 255 }
    }

    private func work(title: String) throws -> Work {
        let data = try JSONSerialization.data(withJSONObject: ["id": 1, "title": title])
        return try JSONDecoder().decode(Work.self, from: data)
    }

    private func window(root: UIViewController) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = root
        window.isHidden = false
        root.view.frame = window.bounds
        root.view.layoutIfNeeded()
        return window
    }

    private func install(_ presenter: PlayerDetailPresenter, in parent: UIViewController) {
        parent.addChild(presenter)
        presenter.view.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        parent.view.addSubview(presenter.view)
        presenter.didMove(toParent: parent)
    }

    private func findPresenter(in root: UIViewController) -> PlayerDetailPresenter? {
        if let presenter = root as? PlayerDetailPresenter { return presenter }
        for child in root.children {
            if let result = findPresenter(in: child) { return result }
        }
        return nil
    }

    private func navigationController(in root: UIViewController) -> UINavigationController? {
        if let navigation = root as? UINavigationController { return navigation }
        return root.children.compactMap { navigationController(in: $0) }.first
    }

    private func navigationIsSettled(in root: UIViewController, depth: Int) -> Bool {
        guard let navigation = navigationController(in: root),
              navigation.viewControllers.count == depth,
              let top = navigation.topViewController,
              navigation.visibleViewController === top,
              top.viewIfLoaded?.window != nil else { return false }
        return navigation.transitionCoordinator == nil
    }

    private func dismissalState(_ presenter: PlayerDetailPresenter) -> String {
        guard let detail = presenter.detail else { return "phase=\(presenter.phase), detail=nil" }
        let navigation = navigationController(in: detail)
        func firstResponder(in view: UIView) -> UIView? {
            if view.isFirstResponder { return view }
            return view.subviews.compactMap { firstResponder(in: $0) }.first
        }
        let responder = firstResponder(in: detail.view).map { String(describing: type(of: $0)) } ?? "nil"
        return "phase=\(presenter.phase), allowed=\(detail.allowsInteractiveDismissal), "
            + "child=\(detail.presentedViewController != nil), depth=\(navigation?.viewControllers.count ?? 0), "
            + "navigating=\(navigation?.transitionCoordinator != nil), responder=\(responder)"
    }

    private func waitUntil(_ message: @autoclosure () -> String = "UIKit transition did not reach its expected state",
                           file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition(), ContinuousClock.now < deadline {
            await Task.yield()
            try await Task.sleep(for: .milliseconds(15))
        }
        guard condition() else {
            XCTFail(message(), file: file, line: line)
            throw PlayerDetailTestWaitError.timeout
        }
    }
}

private enum PlayerDetailTestWaitError: Error { case timeout }

@MainActor @Observable
private final class PlayerDetailTestModel {
    var request: PlayerDetailRequest?
    var dismissAction: DismissAction?
    var dismissCount = 0
    var colorScheme = ColorScheme.light
    var resolvedScheme: ColorScheme?
    var path: [Int] = []
    let panel = FloatingPanelCoordinator()
}

private struct PlayerDetailAppearanceRoot: View {
    let model: PlayerDetailTestModel
    var body: some View {
        PlayerDetailTestRoot(model: model).environment(\.colorScheme, model.colorScheme)
    }
}

private struct PlayerArtworkAppearanceRoot: View {
    let model: PlayerDetailTestModel
    let endpoint: PlayerDetailArtworkEndpoint
    var body: some View {
        PlayerDetailArtworkHost(endpoint: endpoint, workID: 1, url: nil, cornerRadius: 12,
                                backgroundColor: .systemBackground) { Color.clear }
            .frame(width: 160, height: 120)
            .environment(\.colorScheme, model.colorScheme)
    }
}

private struct PlayerDetailTestRoot: View {
    let model: PlayerDetailTestModel
    var body: some View {
        Color.blue.background {
            PlayerDetailPresentation(request: Binding(get: { model.request }, set: { model.request = $0 }),
                                     reduceMotion: true, onDismiss: { model.dismissCount += 1 }) { work in
                NavigationStack(path: Binding(get: { model.path }, set: { model.path = $0 })) {
                    PlayerDetailDismissProbe(work: work, model: model)
                        .background(SwipeBackEnabler())
                        .navigationDestination(for: Int.self) { _ in Text("详情子页面") }
                }
                .overlay { FloatingPanelHost() }
                .environment(model.panel)
                .preference(key: PlayerDetailInteractiveDismissAllowedKey.self, value: !model.panel.isPresented)
            }
        }
    }
}

private struct PlayerDetailDismissProbe: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    let work: Work
    let model: PlayerDetailTestModel
    var body: some View {
        Text(work.title)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.white)
            .onAppear { model.dismissAction = dismiss }
            .onChange(of: colorScheme, initial: true) { _, value in model.resolvedScheme = value }
    }
}

@MainActor
private struct PlayerDetailArtworkTestFixture {
    let root: UIViewController
    let window: UIWindow
    let image: UIImage
    let sourceView: UIImageView
    let source: PlayerDetailArtworkEndpoint
    let artwork: PlayerDetailArtworkSnapshot
    let detail: PlayerDetailHostingController
    let context: PlayerDetailTestTransitionContext
}

private struct PlayerDetailArtworkTestDestination: View {
    let artwork: PlayerDetailArtworkSnapshot
    var body: some View {
        VStack {
            PlayerDetailArtworkHost(endpoint: artwork.destination, workID: artwork.workID, url: artwork.url,
                                    cornerRadius: 16, backgroundColor: .white) {
                RemoteImage(url: artwork.url, contentMode: .fit,
                            initialImage: RemoteImageSeed(url: artwork.url, image: artwork.image))
            }
            .frame(width: 358, height: 268.5)
            Text("封面之后才出现的作品详情")
            Spacer()
        }
        .padding(.top, 80)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.white)
    }
}

@MainActor
private final class PlayerDetailTestTransitionContext: NSObject, UIViewControllerContextTransitioning {
    let containerView: UIView
    let from: UIViewController
    let to: UIViewController
    let isAnimated = true
    let isInteractive = true
    var transitionWasCancelled = false
    let presentationStyle: UIModalPresentationStyle = .custom
    let targetTransform = CGAffineTransform.identity
    private(set) var didComplete: Bool?

    init(container: UIView, from: UIViewController, to: UIViewController) {
        containerView = container
        self.from = from
        self.to = to
    }

    func updateInteractiveTransition(_ percentComplete: CGFloat) {}
    func finishInteractiveTransition() {}
    func cancelInteractiveTransition() { transitionWasCancelled = true }
    func pauseInteractiveTransition() {}
    func completeTransition(_ didComplete: Bool) { self.didComplete = didComplete }
    func viewController(forKey key: UITransitionContextViewControllerKey) -> UIViewController? {
        key == .from ? from : to
    }
    func view(forKey key: UITransitionContextViewKey) -> UIView? { key == .from ? from.view : to.view }
    func initialFrame(for vc: UIViewController) -> CGRect { containerView.bounds }
    func finalFrame(for vc: UIViewController) -> CGRect { containerView.bounds }
}
