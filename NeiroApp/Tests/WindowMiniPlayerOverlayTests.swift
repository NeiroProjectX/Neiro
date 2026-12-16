import SwiftUI
import AVFoundation
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class WindowMiniPlayerOverlayTests: XCTestCase {
    func testPlayerDetailBarSharesOpeningFadeAndInteractiveReturn() async throws {
        try await assertPlayerDetailTransition(reduceMotion: false)
    }

    func testReducedMotionPlayerDetailBarSharesOpeningFadeAndInteractiveReturn() async throws {
        try await assertPlayerDetailTransition(reduceMotion: true)
    }

    private func assertPlayerDetailTransition(reduceMotion: Bool) async throws {
        // 使用隔离服务渲染真实播放条，避免修改共享播放状态。
        let service = AudioPlayerService(systemIntegrationEnabled: false,
            itemFactory: { _ in AVPlayerItem(asset: AVMutableComposition()) })
        defer { service.stopPlayback() }
        service.play(track: AudioTrack(id: "detail-transition", title: "真实播放条内容",
                                      streamUrl: "file:///unused-test-audio", duration: 180,
                                      sourceId: "RJ123456", mediaRoute: .asmrOne))
        service.pause()
        let overlay = WindowMiniPlayerOverlay(player: service)
        let root = UIViewController()
        root.view.backgroundColor = .white
        let window = try makeWindow(root)
        window.overrideUserInterfaceStyle = .light
        defer { window.isHidden = true; window.rootViewController = nil }
        let player = PlayerPresentationCoordinator()
        player.reduceMotion = true
        player.expand()
        let registration = register(overlay, in: root, coordinator: player)
        try await waitUntil { overlay.sourceFrame != nil && player.phase == .expanded }
        let bar = try XCTUnwrap(findBar(in: window))
        let originalFrame = overlay.sourceFrame
        let presenter = PlayerDetailPresenter()
        root.addChild(presenter)
        root.view.addSubview(presenter.view)
        presenter.didMove(toParent: root)
        let data = try JSONSerialization.data(withJSONObject: ["id": 1, "title": "播放页封面详情"])
        let request = PlayerDetailRequest(work: try JSONDecoder().decode(Work.self, from: data))
        let detailPlayer = PlayerPresentationCoordinator()
        presenter.update(request: request, reduceMotion: reduceMotion, content: { _ in
            AnyView(Color.white.background {
                WindowMiniPlayerRegistration(overlay: overlay, coordinator: detailPlayer, onActivate: { _ in })
            })
        }, onDismiss: { _ in })
        let detail = try XCTUnwrap(presenter.detail)
        // 在渐入中采样，验证播放条属于同一动画子树。
        try await waitUntil {
            guard let opacity = detail.view.layer.presentation()?.opacity else { return false }
            return presenter.phase == .presenting && opacity > 0.05 && opacity < 0.95
        }
        XCTAssertTrue(bar.isDescendant(of: detail.view), "播放条应与详情一起渐入，不能提前浮在播放器上")
        let openingAlpha = effectiveOpacity(of: bar)
        XCTAssertGreaterThan(openingAlpha, 0)
        XCTAssertLessThan(openingAlpha, 1)
        XCTAssertEqual(overlay.sourceFrame, originalFrame)
        try await waitUntil { presenter.phase == .shown }
        window.layoutIfNeeded()
        let visibleInk = try playbackControlsInk(in: window, bar: bar, name: "detail-shown")
        XCTAssertGreaterThan(visibleInk, 10, "真正的播放控制图形必须已绘制，空托管视图不能通过")

        for finish in [false, true] {
            let driver = try XCTUnwrap(presenter.beginInteractiveDismissal())
            // dismiss 返回时 UIKit 尚未安装动画；真实手势的 changed 在后续事件中到达。
            try await waitUntil("交互动画未安装：phase=\(presenter.phase), keys=\(detail.view.layer.animationKeys() ?? [])") {
                detail.transitionCoordinator?.isInteractive == true
                    && detail.view.layer.animationKeys()?.isEmpty == false
            }
            driver.update(0.5)
            try await waitUntil("交互未到中间帧：progress=\(driver.percentComplete), alpha=\(effectiveOpacity(of: bar))") {
                guard let opacity = detail.view.layer.presentation()?.opacity else { return false }
                return opacity > 0.05 && opacity < 0.95
            }
            XCTAssertTrue(bar.isDescendant(of: detail.view), "返回播放器时必须跟随详情渐出")
            let returningAlpha = effectiveOpacity(of: bar)
            XCTAssertGreaterThan(returningAlpha, 0)
            XCTAssertLessThan(returningAlpha, 1)
            XCTAssertTrue(findBar(in: window) === bar)
            XCTAssertEqual(overlay.sourceFrame, originalFrame)
            if finish {
                driver.finish()
                try await waitUntil { presenter.phase == .idle && bar.superview === window }
                XCTAssertEqual(player.phase, .expanded, "返回不能重置来源播放器的展开状态")
            } else {
                driver.cancel()
                try await waitUntil { presenter.phase == .shown }
                XCTAssertTrue(bar.isDescendant(of: detail.view), "交互取消应保留详情内同一条播放条")
                XCTAssertEqual(detail.view.alpha, 1)
                XCTAssertEqual(effectiveOpacity(of: bar), 1, accuracy: 0.01)
            }
        }
        XCTAssertTrue(findBar(in: window) === bar)
        withExtendedLifetime(registration) {}
    }

    private func effectiveOpacity(of view: UIView) -> Float {
        var result: Float = 1
        var layer: CALayer? = view.layer
        while let current = layer {
            result *= current.presentation()?.opacity ?? current.opacity
            layer = current.superlayer
        }
        return result
    }

    /// 统计控制图标的深色像素，并保留截图。
    private func playbackControlsInk(in window: UIWindow, bar: UIView, name: String) throws -> Double {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let frame = bar.convert(bar.bounds, to: window)
        let crop = try XCTUnwrap(image.cgImage?.cropping(to:
            CGRect(x: frame.maxX - 144, y: frame.minY + 8, width: 132, height: 44)))
        let width = crop.width
        let height = crop.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(data: &pixels, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
        return stride(from: 0, to: pixels.count, by: 4).reduce(0.0) { total, index in
            let luminance = (Double(pixels[index]) + Double(pixels[index + 1]) + Double(pixels[index + 2])) / 765
            return total + max(0, 0.9 - luminance)
        }
    }

    func testBarGeometryRespectsBottomAndLandscapeSafeAreas() {
        let portrait = WindowMiniPlayerOverlay.barFrame(in: CGRect(x: 0, y: 0, width: 390, height: 844),
                                                       safeArea: UIEdgeInsets(top: 47, left: 0, bottom: 34, right: 0))
        XCTAssertEqual(portrait, CGRect(x: 10, y: 738, width: 370, height: 64))
        let landscape = WindowMiniPlayerOverlay.barFrame(in: CGRect(x: 0, y: 0, width: 844, height: 390),
                                                        safeArea: UIEdgeInsets(top: 0, left: 47, bottom: 21, right: 47))
        XCTAssertEqual(landscape, CGRect(x: 57, y: 297, width: 730, height: 64))
    }

    func testSingleBarSurvivesSheetMovementReturnAndUnknownModal() async throws {
        let overlay = WindowMiniPlayerOverlay(playbackAvailable: { true })
        let root = UIViewController()
        let window = try makeWindow(root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let rootRegistration = register(overlay, in: root)
        try await waitUntil { overlay.sourceFrame != nil }
        let bar = try XCTUnwrap(findBar(in: window))
        let originalFrame = try XCTUnwrap(overlay.sourceFrame)
        XCTAssertNil(bar.hitTest(CGPoint(x: -1, y: 20), with: nil), "播放条外不能截获页面触摸")

        let sheet = UIViewController()
        sheet.modalPresentationStyle = .pageSheet
        let sheetRegistration = register(overlay, in: sheet)
        await present(sheet, from: root)
        try await waitUntil { bar.superview === sheet.presentationController?.containerView }
        XCTAssertTrue(findBar(in: window) === bar)
        XCTAssertEqual(overlay.sourceFrame, originalFrame)
        // 模拟 sheet 内容的拖动与撤回；承载播放条的呈现容器不随内容移动。
        sheet.view.transform = CGAffineTransform(translationX: 0, y: 180)
        XCTAssertEqual(overlay.sourceFrame, originalFrame)
        sheet.view.transform = .identity
        XCTAssertTrue(findBar(in: window) === bar)

        let unknown = UIViewController()
        unknown.modalPresentationStyle = .overFullScreen
        await present(unknown, from: sheet)
        XCTAssertNil(bar.hitTest(CGPoint(x: 30, y: 30), with: nil), "未知最上层不能被底下播放条抢触摸")
        await dismiss(unknown)
        await dismiss(sheet)
        try await waitUntil { bar.superview === window }
        XCTAssertTrue(findBar(in: window) === bar)
        XCTAssertEqual(overlay.sourceFrame, originalFrame)
        withExtendedLifetime([rootRegistration, sheetRegistration]) {}
    }

    func testSceneStopAndDetachDoNotLeaveAVisibleOrInteractiveOrphan() async throws {
        var available = true
        let overlay = WindowMiniPlayerOverlay(playbackAvailable: { available })
        let root = UIViewController()
        let window = try makeWindow(root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let registration = register(overlay, in: root)
        try await waitUntil { overlay.sourceFrame != nil }
        let bar = try XCTUnwrap(findBar(in: window))
        let content = try XCTUnwrap(bar.subviews.first)
        for phase in [ScenePhase.inactive, .background, .inactive] {
            overlay.scenePhaseChanged(phase)
            XCTAssertFalse(bar.isHidden, "系统快照及回前台期间应保留播放条视觉")
            XCTAssertTrue(findBar(in: window) === bar)
            XCTAssertTrue(bar.subviews.first === content, "场景切换不能销毁并重建玻璃播放条内容")
            XCTAssertNil(bar.hitTest(CGPoint(x: 20, y: 20), with: nil), "非活动场景不能操作播放条")
        }
        overlay.scenePhaseChanged(.active)
        XCTAssertFalse(bar.isHidden)
        available = false
        overlay.scenePhaseChanged(.active)
        XCTAssertTrue(bar.isHidden)
        XCTAssertNil(bar.hitTest(CGPoint(x: 20, y: 20), with: nil))
        available = true
        overlay.scenePhaseChanged(.active)
        XCTAssertTrue(findBar(in: window) === bar)
        registration.willMove(toParent: nil)
        registration.view.removeFromSuperview()
        registration.removeFromParent()
        try await waitUntil { findBar(in: window) == nil }
        XCTAssertNil(overlay.sourceFrame)
    }

    func testFullScreenPresentationPreservesContentWhilePresentingViewLeavesWindow() async throws {
        let overlay = WindowMiniPlayerOverlay(playbackAvailable: { true })
        let root = UIViewController()
        let window = try makeWindow(root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let registration = register(overlay, in: root)
        try await waitUntil { overlay.sourceFrame != nil }
        let bar = try XCTUnwrap(findBar(in: window))
        let content = try XCTUnwrap(bar.subviews.first)
        let cover = UIViewController()
        cover.modalPresentationStyle = .fullScreen
        await present(cover, from: root)
        XCTAssertNil(registration.view.window, "必须覆盖 UIKit 移除 presenting view 的真实生命周期")
        overlay.scenePhaseChanged(.inactive)
        XCTAssertTrue(bar.subviews.first === content, "仍在呈现链中的底层页面不能被误判为已拆卸")
        XCTAssertTrue(bar.accessibilityElementsHidden)
        XCTAssertNil(bar.hitTest(CGPoint(x: 20, y: 20), with: nil))
        await dismiss(cover)
        overlay.scenePhaseChanged(.active)
        try await waitUntil { bar.superview === window && !bar.accessibilityElementsHidden }
        XCTAssertTrue(bar.subviews.first === content, "返回前台页面沿用同一托管内容")
        XCTAssertTrue(findBar(in: window) === bar)
        withExtendedLifetime(registration) {}
    }

    func testNativeAlertPreservesBarAndBlocksItsControls() async throws {
        let overlay = WindowMiniPlayerOverlay(playbackAvailable: { true })
        let root = UIViewController()
        let window = try makeWindow(root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let registration = register(overlay, in: root)
        try await waitUntil { overlay.sourceFrame != nil }
        let bar = try XCTUnwrap(findBar(in: window))
        let content = try XCTUnwrap(bar.subviews.first)
        let alert = UIAlertController(title: "确认", message: "系统样式弹窗", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        await present(alert, from: root)
        overlay.scenePhaseChanged(.active)
        XCTAssertFalse(bar.isHidden)
        XCTAssertTrue(bar.subviews.first === content)
        XCTAssertTrue(bar.accessibilityElementsHidden)
        XCTAssertNil(bar.hitTest(CGPoint(x: 20, y: 20), with: nil))
        await dismiss(alert)
        overlay.scenePhaseChanged(.active)
        XCTAssertFalse(bar.accessibilityElementsHidden)
        XCTAssertTrue(bar.subviews.first === content)
        withExtendedLifetime(registration) {}
    }

    func testPlaybackStartingUnderUnknownModalDoesNotPutBarAboveIt() async throws {
        var available = false
        let overlay = WindowMiniPlayerOverlay(playbackAvailable: { available })
        let root = UIViewController()
        let window = try makeWindow(root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let registration = register(overlay, in: root)
        let modal = UIViewController()
        modal.modalPresentationStyle = .overFullScreen
        await present(modal, from: root)
        available = true
        overlay.scenePhaseChanged(.active)
        let bar = try XCTUnwrap(findBar(in: window))
        var modalSurface = try XCTUnwrap(modal.view)
        while let parent = modalSurface.superview, parent !== window { modalSurface = parent }
        XCTAssertTrue(modalSurface.superview === window)
        let barIndex = try XCTUnwrap(window.subviews.firstIndex(of: bar))
        let modalIndex = try XCTUnwrap(window.subviews.firstIndex(of: modalSurface))
        XCTAssertLessThan(barIndex, modalIndex, "延迟创建的播放条必须留在未知原生呈现层下面")
        XCTAssertTrue(bar.accessibilityElementsHidden)
        XCTAssertNil(bar.hitTest(CGPoint(x: 20, y: 20), with: nil))
        await dismiss(modal)
        withExtendedLifetime(registration) {}
    }

    func testSwiftUISheetReceivesBarDuringOpeningAnimation() async throws {
        let overlay = WindowMiniPlayerOverlay(playbackAvailable: { true })
        let presentation = MiniPlayerSheetTestPresentation()
        let root = UIHostingController(rootView: MiniPlayerSheetTestPage(overlay: overlay, presentation: presentation))
        let window = try makeWindow(root)
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitUntil { overlay.sourceFrame != nil }
        let bar = try XCTUnwrap(findBar(in: window))
        let frame = overlay.sourceFrame
        presentation.isPresented = true
        try await waitUntil {
            guard let sheet = root.presentedViewController,
                  let container = sheet.presentationController?.containerView else { return false }
            return bar.superview === container
        }
        let sheet = try XCTUnwrap(root.presentedViewController)
        XCTAssertTrue(sheet.isBeingPresented, "SwiftUI sheet 不能等展开结束才交接播放条")
        XCTAssertNotNil(sheet.transitionCoordinator)
        XCTAssertTrue(bar.superview?.subviews.last === bar)
        XCTAssertEqual(overlay.sourceFrame, frame)
        try await waitUntil { !sheet.isBeingPresented }
        presentation.isPresented = false
        try await waitUntil { root.presentedViewController == nil && bar.superview === window }
        XCTAssertTrue(findBar(in: window) === bar)
        XCTAssertEqual(overlay.sourceFrame, frame)
    }

    func testAnimatedSheetReceivesBarBeforePresentationCompletes() async throws {
        let overlay = WindowMiniPlayerOverlay(playbackAvailable: { true })
        let root = UIViewController()
        let window = try makeWindow(root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let rootRegistration = register(overlay, in: root)
        try await waitUntil { overlay.sourceFrame != nil }
        let bar = try XCTUnwrap(findBar(in: window))
        let frame = overlay.sourceFrame
        let sheet = UIViewController()
        sheet.modalPresentationStyle = .pageSheet
        let sheetRegistration = register(overlay, in: sheet)
        var completed = false
        root.present(sheet, animated: true) { completed = true }

        try await waitUntil { bar.superview === sheet.presentationController?.containerView }
        XCTAssertFalse(completed, "播放条必须在打开动画内交接，不能等动画结束才出现")
        XCTAssertTrue(sheet.isBeingPresented, "必须在呈现结束前验证层级")
        XCTAssertNotNil(sheet.transitionCoordinator, "必须覆盖真实 UIKit 转场进行中的状态")
        let container = try XCTUnwrap(sheet.presentationController?.containerView)
        XCTAssertTrue(container.subviews.last === bar)
        XCTAssertEqual(overlay.sourceFrame, frame)
        try await waitUntil { completed }

        // UIKit 在同一呈现容器重排内容后，下一次布局核对应恢复播放条层级。
        let surface = UIView(frame: container.bounds)
        container.addSubview(surface)
        overlay.scenePhaseChanged(.active)
        XCTAssertTrue(container.subviews.last === bar)
        surface.removeFromSuperview()
        await dismiss(sheet)
        try await waitUntil { bar.superview === window }
        XCTAssertTrue(findBar(in: window) === bar)
        withExtendedLifetime([rootRegistration, sheetRegistration]) {}
    }

    func testInteractiveDismissalCancellationKeepsOneBarAndCanThenFinish() async throws {
        let overlay = WindowMiniPlayerOverlay(playbackAvailable: { true })
        let root = UIViewController()
        let window = try makeWindow(root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let rootRegistration = register(overlay, in: root)
        try await waitUntil { overlay.sourceFrame != nil }
        let bar = try XCTUnwrap(findBar(in: window))
        let frame = overlay.sourceFrame
        let transitions = MiniPlayerTestTransitions()
        let sheet = UIViewController()
        sheet.modalPresentationStyle = .custom
        sheet.transitioningDelegate = transitions
        let sheetRegistration = register(overlay, in: sheet)
        await present(sheet, from: root)
        let container = try XCTUnwrap(sheet.presentationController?.containerView)
        try await waitUntil { bar.superview === container }

        transitions.interaction = UIPercentDrivenInteractiveTransition()
        sheet.dismiss(animated: true)
        try await waitUntil { sheet.transitionCoordinator?.isInteractive == true }
        transitions.interaction?.update(0.4)
        XCTAssertTrue(bar.superview === container)
        XCTAssertEqual(overlay.sourceFrame, frame)
        transitions.interaction?.cancel()
        try await waitUntil { transitions.dismissalCompleted == false }
        XCTAssertTrue(root.presentedViewController === sheet)
        XCTAssertTrue(bar.superview === container)
        XCTAssertTrue(findBar(in: window) === bar)
        XCTAssertFalse(bar.isHidden)

        transitions.dismissalCompleted = nil
        transitions.interaction = UIPercentDrivenInteractiveTransition()
        sheet.dismiss(animated: true)
        try await waitUntil { sheet.transitionCoordinator?.isInteractive == true }
        transitions.interaction?.update(0.7)
        // 交互关闭期间即便底层父视图触发布局，也不应抢先重排播放条。
        root.view.setNeedsLayout()
        root.view.layoutIfNeeded()
        XCTAssertTrue(bar.superview === container)
        transitions.interaction?.finish()
        try await waitUntil { transitions.dismissalCompleted == true && bar.superview === window }
        XCTAssertNil(root.presentedViewController)
        XCTAssertTrue(findBar(in: window) === bar)
        XCTAssertEqual(overlay.sourceFrame, frame)
        withExtendedLifetime((rootRegistration, sheetRegistration, transitions)) {}
    }

    func testFloatingPanelsBlockControlsWithoutRemovingBarAtRootOrInsideSheet() async throws {
        let overlay = WindowMiniPlayerOverlay(playbackAvailable: { true })
        let panel = FloatingPanelCoordinator()
        let root = UIHostingController(rootView: MiniPlayerPanelTestPage(overlay: overlay, panel: panel))
        let window = try makeWindow(root)
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitUntil { overlay.sourceFrame != nil }
        let bar = try XCTUnwrap(findBar(in: window))
        let frame = overlay.sourceFrame

        panel.present(AdvancedSearchView(searchVM: SearchViewModel(api: AsmrAPI())))
        try await waitUntil { bar.accessibilityElementsHidden }
        XCTAssertFalse(bar.isHidden)
        XCTAssertTrue(bar.superview === window)
        XCTAssertEqual(overlay.sourceFrame, frame)
        XCTAssertNil(bar.hitTest(CGPoint(x: 20, y: 20), with: nil))
        panel.dismiss()
        try await waitUntil { !bar.accessibilityElementsHidden }
        XCTAssertTrue(findBar(in: window) === bar)

        let sheet = UIHostingController(rootView: MiniPlayerPanelTestPage(overlay: overlay, panel: panel))
        sheet.modalPresentationStyle = .pageSheet
        await present(sheet, from: root)
        let container = try XCTUnwrap(sheet.presentationController?.containerView)
        try await waitUntil { bar.superview === container }
        panel.present(FloatingConfirmationPanel(title: "清空存储", message: "确认清理本地缓存？",
                                                confirmTitle: "清空", cancelTitle: "取消",
                                                onConfirm: {}, onCancel: {}))
        try await waitUntil { bar.accessibilityElementsHidden }
        XCTAssertFalse(bar.isHidden, "确认卡与高级搜索共用的阻断状态只禁止交互")
        XCTAssertTrue(bar.superview === container)
        XCTAssertEqual(overlay.sourceFrame, frame)
        XCTAssertNil(bar.hitTest(CGPoint(x: 20, y: 20), with: nil))
        panel.dismiss()
        try await waitUntil { !bar.accessibilityElementsHidden }
        XCTAssertTrue(findBar(in: window) === bar)
        await dismiss(sheet)
    }

    func testLaunchSplashSuppressesMiniPlayerBarUntilFinished() async throws {
        let overlay = WindowMiniPlayerOverlay(playbackAvailable: { true })
        let coordinator = PlayerPresentationCoordinator()
        let root = UIViewController()
        let window = try makeWindow(root)
        defer { window.isHidden = true; window.rootViewController = nil }

        let state = MiniPlayerSplashTestState()
        let host = UIHostingController(rootView: MiniPlayerSplashTestPage(overlay: overlay, coordinator: coordinator, state: state))
        root.addChild(host)
        root.view.addSubview(host.view)
        host.view.frame = window.bounds
        host.didMove(toParent: root)
        host.view.layoutIfNeeded()

        try await waitUntil { findBar(in: window) != nil }
        let bar = try XCTUnwrap(findBar(in: window))
        XCTAssertTrue(bar.isHidden, "开屏动画未结束前不应显示窗口级迷你播放条")
        XCTAssertEqual(bar.alpha, 0, accuracy: 0.001)
        XCTAssertNil(bar.hitTest(CGPoint(x: 20, y: 20), with: nil))

        state.isSplashActive = false
        try await waitUntil { !bar.isHidden && bar.alpha >= 0.99 }
        XCTAssertFalse(bar.isHidden)
        XCTAssertEqual(bar.alpha, 1, accuracy: 0.01)
    }

    private func register(_ overlay: WindowMiniPlayerOverlay, in parent: UIViewController,
                          coordinator: PlayerPresentationCoordinator? = nil) -> UIViewController {
        let host = UIHostingController(rootView: WindowMiniPlayerRegistration(
            overlay: overlay, coordinator: coordinator ?? PlayerPresentationCoordinator(), onActivate: { _ in }))
        parent.addChild(host)
        parent.view.addSubview(host.view)
        host.view.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        host.didMove(toParent: parent)
        host.view.layoutIfNeeded()
        return host
    }

    private func makeWindow(_ root: UIViewController) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = root
        window.isHidden = false
        root.view.frame = window.bounds
        root.view.layoutIfNeeded()
        return window
    }

    private func findBar(in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == "window-mini-player-bar" { return view }
        return view.subviews.lazy.compactMap { self.findBar(in: $0) }.first
    }

    private func present(_ child: UIViewController, from parent: UIViewController) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            parent.present(child, animated: false) { continuation.resume() }
        }
    }

    private func dismiss(_ controller: UIViewController) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            controller.dismiss(animated: false) { continuation.resume() }
        }
    }

    private func waitUntil(_ message: @autoclosure () -> String = "UIKit transition did not reach its expected state",
                           file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard condition() else {
            XCTFail(message(), file: file, line: line)
            throw MiniPlayerOverlayTestWaitError.timeout
        }
    }
}

private enum MiniPlayerOverlayTestWaitError: Error { case timeout }

@MainActor @Observable
private final class MiniPlayerSheetTestPresentation {
    var isPresented = false
}

@MainActor @Observable
private final class MiniPlayerSplashTestState {
    var isSplashActive = true
}

private struct MiniPlayerSplashTestPage: View {
    let overlay: WindowMiniPlayerOverlay
    let coordinator: PlayerPresentationCoordinator
    @Bindable var state: MiniPlayerSplashTestState

    var body: some View {
        Color.clear
            .background {
                WindowMiniPlayerRegistration(overlay: overlay, coordinator: coordinator, onActivate: { _ in })
            }
            .environment(\.isLaunchSplashActive, state.isSplashActive)
    }
}

/// 验证 SwiftUI sheet 宿主链中的登记时机。
private struct MiniPlayerSheetTestPage: View {
    let overlay: WindowMiniPlayerOverlay
    @Bindable var presentation: MiniPlayerSheetTestPresentation
    @State private var panel = FloatingPanelCoordinator()

    var body: some View {
        Color.clear
            .modalMiniPlayer()
            .sheet(isPresented: $presentation.isPresented) {
                NavigationStack { Color.clear }
                    .modalMiniPlayer()
                    .presentationDetents([.large])
            }
            .environment(overlay)
            .environment(panel)
    }
}

/// 验证浮层开关触发的播放条登记更新。
private struct MiniPlayerPanelTestPage: View {
    let overlay: WindowMiniPlayerOverlay
    let panel: FloatingPanelCoordinator

    var body: some View {
        Color.clear
            .modalMiniPlayer()
            .overlay { FloatingPanelHost() }
            .environment(overlay)
            .environment(panel)
    }
}

/// 复用生产动画器验证 UIKit 交互取消。
@MainActor
private final class MiniPlayerTestTransitions: NSObject, UIViewControllerTransitioningDelegate {
    var interaction: UIPercentDrivenInteractiveTransition?
    var dismissalCompleted: Bool?

    func animationController(forPresented presented: UIViewController, presenting: UIViewController,
                             source: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        PlayerDetailAnimator(presenting: true, reduceMotion: false, completion: { _ in })
    }

    func animationController(forDismissed dismissed: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        PlayerDetailAnimator(presenting: false, reduceMotion: false) { [weak self] completed in
            self?.dismissalCompleted = completed
        }
    }

    func interactionControllerForDismissal(using animator: any UIViewControllerAnimatedTransitioning)
        -> (any UIViewControllerInteractiveTransitioning)? {
        interaction
    }
}
