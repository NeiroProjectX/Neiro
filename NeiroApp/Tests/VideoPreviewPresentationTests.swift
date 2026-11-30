import AVKit
import CoreVideo
import Observation
import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class VideoPreviewPresentationTests: XCTestCase {
    func testFullscreenCallbacksPreservePlayback() async throws {
        for rotated in [false, true] {
            let player = try await makePlayer(rotatedPortrait: rotated)
            let state = VideoPreviewTestState()
            defer { player.pause(); player.replaceCurrentItem(with: nil) }
            try await withWindow(player: player, state: state) { host, window in
                let preview = try XCTUnwrap(findPreview(in: host))
                let controller = preview.playerViewController
                let item = try XCTUnwrap(player.currentItem)
                let initialOrientation = window.windowScene?.interfaceOrientation
                let initialBounds = host.view.bounds
                XCTAssertTrue(controller.delegate === preview)
                XCTAssertTrue(controller.showsPlaybackControls)
                XCTAssertEqual(controller.videoGravity, .resizeAspect)
                XCTAssertNil(button("video-preview-fullscreen", in: preview.view))
                XCTAssertNil(button("video-preview-exit-fullscreen", in: preview.view))

                for playing in [false, true] {
                    if playing { player.play() } else { player.pause() }
                    let playCalls = player.playCalls
                    let pauseCalls = player.pauseCalls
                    let entrance = begin(preview)
                    XCTAssertEqual(preview.phase, .entering)
                    entrance.complete(cancelled: false)
                    XCTAssertEqual(preview.phase, .fullscreen)
                    XCTAssertEqual(controller.videoGravity, .resizeAspect, "竖向视频不得裁切")
                    let exit = end(preview)
                    exit.complete(cancelled: false)
                    XCTAssertEqual(preview.phase, .inline)
                    XCTAssertEqual(window.windowScene?.interfaceOrientation, initialOrientation)
                    XCTAssertEqual(host.view.bounds, initialBounds)
                    XCTAssertEqual(host.view.transform, .identity)
                    XCTAssertTrue(controller.player === player)
                    XCTAssertTrue(player.currentItem === item)
                    XCTAssertEqual(player.currentTime().seconds, 0.35, accuracy: 0.0001)
                    XCTAssertEqual(player.rate, playing ? 1 : 0)
                    XCTAssertEqual(player.playCalls, playCalls)
                    XCTAssertEqual(player.pauseCalls, pauseCalls)
                    XCTAssertTrue(player.seekTargets.isEmpty)
                }
            }
        }
    }

    func testCancelledFullscreenTransitionsKeepTheOriginalPlayerAttached() async throws {
        let player = try await makePlayer()
        let state = VideoPreviewTestState()
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        try await withWindow(player: player, state: state) { host, window in
            let preview = try XCTUnwrap(findPreview(in: host))
            let item = player.currentItem
            let initialOrientation = window.windowScene?.interfaceOrientation
            begin(preview).complete(cancelled: true)
            XCTAssertEqual(preview.phase, .inline)

            begin(preview).complete(cancelled: false)
            end(preview).complete(cancelled: true)
            XCTAssertEqual(preview.phase, .fullscreen)
            XCTAssertTrue(player.currentItem === item)
            end(preview).complete(cancelled: false)
            XCTAssertEqual(preview.phase, .inline)
            XCTAssertTrue(preview.playerViewController.player === player)
            XCTAssertTrue(player.currentItem === item)
            XCTAssertEqual(window.windowScene?.interfaceOrientation, initialOrientation)
        }
    }

    func testFullscreenLifecycleDoesNotRequireAWindowOrVideoMetadata() {
        let player = AVPlayer()
        let preview = NativeVideoPreviewController(player: player)
        defer { preview.tearDown() }
        preview.loadViewIfNeeded()
        begin(preview).complete(cancelled: false)
        XCTAssertEqual(preview.phase, .fullscreen)
        XCTAssertTrue(preview.playerViewController.player === player)
        end(preview).complete(cancelled: false)
        XCTAssertEqual(preview.phase, .inline)
    }

    func testCoveringVideoSheetDoesNotPauseButDismissingSheetReleasesMedia() async throws {
        let player = try await makePlayer()
        let state = VideoPreviewTestState()
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        try await withWindow(player: player, state: state, presentsInSheet: true) { host, window in
            let preview = try XCTUnwrap(findPreview(in: host))
            weak var sheet = host.presentedViewController
            XCTAssertNotNil(sheet?.sheetPresentationController)
            try await waitUntil("视频 sheet 的入场转场尚未完成") {
                sheet?.isBeingPresented == false && sheet?.transitionCoordinator == nil
            }
            let item = try XCTUnwrap(player.currentItem)
            player.play()
            let playCalls = player.playCalls
            let pauseCalls = player.pauseCalls

            // 实际覆盖生产同类的 SwiftUI sheet；全屏按钮本身仍需原生交互验证。
            try await withFullscreenCover(over: host, in: window) {
                XCTAssertTrue(player.currentItem === item)
                XCTAssertEqual(player.pauseCalls, pauseCalls)
                XCTAssertEqual(player.playCalls, playCalls)
            }
            state.visible = false
            try await waitUntil("视频 sheet 没有完成关闭") {
                state.didDismissSheet && host.presentedViewController == nil
            }
            try await waitUntil("关闭预览没有释放媒体") {
                player.currentItem == nil && preview.playerViewController.player == nil
            }
            XCTAssertGreaterThan(player.pauseCalls, pauseCalls)
            XCTAssertEqual(player.playCalls, playCalls)
        }
    }

    /// 覆盖结束后释放控制器引用，避免测试自己留住 sheet 的呈现层与内容。
    private func withFullscreenCover(over host: UIViewController, in window: UIWindow,
                                     body: () -> Void) async throws {
        let sheet = try XCTUnwrap(host.presentedViewController)
        let cover = UIViewController()
        cover.modalPresentationStyle = .fullScreen
        await withCheckedContinuation { continuation in
            sheet.present(cover, animated: false) { continuation.resume() }
        }
        XCTAssertTrue(cover.view.window === window)
        body()
        await withCheckedContinuation { continuation in
            cover.dismiss(animated: false) { continuation.resume() }
        }
    }

    func testRemovalDuringAnEnteringTransitionRejectsItsLateCompletion() async throws {
        let player = try await makePlayer()
        let state = VideoPreviewTestState()
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        try await withWindow(player: player, state: state) { host, _ in
            let preview = try XCTUnwrap(findPreview(in: host))
            let entrance = begin(preview)
            state.visible = false
            try await waitUntil("预览移除后仍在持有媒体") { player.currentItem == nil }
            entrance.complete(cancelled: true)
            XCTAssertEqual(preview.phase, .inline)
            XCTAssertNil(preview.playerViewController.player)
        }
    }

    func testLateEntranceCompletionCannotOverrideAnExitAlreadyInProgress() async throws {
        let player = try await makePlayer()
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        try await withWindow(player: player, state: VideoPreviewTestState()) { host, _ in
            let preview = try XCTUnwrap(findPreview(in: host))
            let entrance = begin(preview)
            let exit = end(preview)
            XCTAssertEqual(preview.phase, .exiting)
            entrance.complete(cancelled: false)
            XCTAssertEqual(preview.phase, .exiting)
            exit.complete(cancelled: false)
            XCTAssertEqual(preview.phase, .inline)
        }
    }

    private func begin(_ preview: NativeVideoPreviewController) -> VideoTransitionFixture {
        let transition = VideoTransitionFixture()
        preview.playerViewController(preview.playerViewController,
            willBeginFullScreenPresentationWithAnimationCoordinator: transition)
        return transition
    }

    private func end(_ preview: NativeVideoPreviewController) -> VideoTransitionFixture {
        let transition = VideoTransitionFixture()
        preview.playerViewController(preview.playerViewController,
            willEndFullScreenPresentationWithAnimationCoordinator: transition)
        return transition
    }

    /// 本地合成两个黑色视频帧；竖向样本靠 preferredTransform 描述旋转。
    private func makePlayer(rotatedPortrait: Bool = false) async throws -> VideoPreviewRecordingPlayer {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeiroVideoPreview-\(UUID().uuidString).mp4")
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180
        ])
        if rotatedPortrait { input.transform = CGAffineTransform(rotationAngle: .pi / 2) }
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 320,
            kCVPixelBufferHeightKey as String: 180
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
                                                          sourcePixelBufferAttributes: attributes)
        guard writer.canAdd(input) else { throw VideoPreviewTestError.fixture("不能添加合成视频轨") }
        writer.add(input)
        guard writer.startWriting() else {
            throw VideoPreviewTestError.fixture(writer.error?.localizedDescription ?? "无法开始合成视频")
        }
        writer.startSession(atSourceTime: .zero)
        var allocated: CVPixelBuffer?
        let result = CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA,
                                         attributes as CFDictionary, &allocated)
        XCTAssertEqual(result, kCVReturnSuccess)
        let pixel = try XCTUnwrap(allocated)
        CVPixelBufferLockBaseAddress(pixel, [])
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel))
        base.initializeMemory(as: UInt8.self, repeating: 0, count: CVPixelBufferGetDataSize(pixel))
        CVPixelBufferUnlockBaseAddress(pixel, [])
        for seconds in [0.0, 0.5] {
            try await waitUntil("合成视频写入器没有准备好") {
                input.isReadyForMoreMediaData || writer.status == .failed
            }
            guard input.isReadyForMoreMediaData,
                  adaptor.append(pixel, withPresentationTime: CMTime(seconds: seconds, preferredTimescale: 600)) else {
                throw VideoPreviewTestError.fixture(writer.error?.localizedDescription ?? "无法写入合成视频帧")
            }
        }
        input.markAsFinished()
        await withCheckedContinuation { continuation in writer.finishWriting { continuation.resume() } }
        guard writer.status == .completed else {
            throw VideoPreviewTestError.fixture(writer.error?.localizedDescription ?? "合成视频未完成")
        }
        return VideoPreviewRecordingPlayer(playerItem: AVPlayerItem(url: url))
    }

    private func withWindow(player: VideoPreviewRecordingPlayer, state: VideoPreviewTestState,
                            presentsInSheet: Bool = false,
                            body: (VideoPreviewHostingController, UIWindow) async throws -> Void) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let host = VideoPreviewHostingController(rootView: VideoPreviewTestRoot(
            player: player, state: state, presentsInSheet: presentsInSheet))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 640)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        do {
            try await waitUntil("视频预览宿主或合成媒体未就绪") {
                host.didAppear && host.view.window === window && player.currentItem?.status == .readyToPlay
                    && findPreview(in: host)?.viewIfLoaded?.window === window
            }
            try await body(host, window)
            await closeWindow(host, window: window, previousKeyWindow: previousKeyWindow)
        } catch {
            await closeWindow(host, window: window, previousKeyWindow: previousKeyWindow)
            throw error
        }
    }

    private func closeWindow(_ host: VideoPreviewHostingController, window: UIWindow,
                             previousKeyWindow: UIWindow?) async {
        if host.presentedViewController != nil {
            await withCheckedContinuation { continuation in host.dismiss(animated: false) { continuation.resume() } }
        }
        if host.didAppear && !host.didDisappear {
            host.beginAppearanceTransition(false, animated: false)
            host.endAppearanceTransition()
        }
        window.isHidden = true
        window.rootViewController = nil
        previousKeyWindow?.makeKey()
    }

    private func waitUntil(_ message: String, condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard condition() else { XCTFail(message); throw VideoPreviewTestError.fixture(message) }
    }

    private func findPreview(in root: UIViewController) -> NativeVideoPreviewController? {
        if let preview = root as? NativeVideoPreviewController { return preview }
        if let presented = root.presentedViewController,
           let preview = findPreview(in: presented) { return preview }
        return root.children.compactMap { findPreview(in: $0) }.first
    }

    private func button(_ identifier: String, in view: UIView) -> UIButton? {
        if let button = view as? UIButton, button.accessibilityIdentifier == identifier { return button }
        return view.subviews.compactMap { button(identifier, in: $0) }.first
    }
}

/// 只控制公开 delegate 的完成/取消回调，不模拟系统按钮或宣称实际旋转成功。
@MainActor
private final class VideoTransitionFixture: NSObject, UIViewControllerTransitionCoordinator {
    private var completions: [(any UIViewControllerTransitionCoordinatorContext) -> Void] = []
    private(set) var isCancelled = false
    var isAnimated: Bool { true }
    var isInteractive: Bool { false }
    var initiallyInteractive: Bool { false }
    var isInterruptible: Bool { true }
    var presentationStyle: UIModalPresentationStyle { .fullScreen }
    var transitionDuration: TimeInterval { 0.3 }
    var percentComplete: CGFloat { isCancelled ? 0 : 1 }
    var completionVelocity: CGFloat { 0 }
    var completionCurve: UIView.AnimationCurve { .easeInOut }
    var containerView = UIView()
    var targetTransform: CGAffineTransform { .identity }

    func viewController(forKey key: UITransitionContextViewControllerKey) -> UIViewController? { nil }
    func view(forKey key: UITransitionContextViewKey) -> UIView? { nil }
    func animate(alongsideTransition animation: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?,
                 completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?) -> Bool {
        animation?(self)
        if let completion { completions.append(completion) }
        return true
    }
    func animateAlongsideTransition(in view: UIView?,
        animation: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?,
        completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?) -> Bool {
        animate(alongsideTransition: animation, completion: completion)
    }
    func notifyWhenInteractionChanges(_ handler: @escaping (any UIViewControllerTransitionCoordinatorContext) -> Void) {}
    func notifyWhenInteractionEnds(_ handler: @escaping (any UIViewControllerTransitionCoordinatorContext) -> Void) {}

    func complete(cancelled: Bool) {
        isCancelled = cancelled
        let pending = completions
        completions.removeAll()
        pending.forEach { $0(self) }
    }
}

@MainActor
@Observable
private final class VideoPreviewTestState {
    var visible = true
    var didDismissSheet = false
}

private struct VideoPreviewTestRoot: View {
    let player: AVPlayer
    @Bindable var state: VideoPreviewTestState
    let presentsInSheet: Bool
    var body: some View {
        Group {
            if presentsInSheet {
                Color.clear
                    .sheet(isPresented: $state.visible, onDismiss: { state.didDismissSheet = true }) {
                        NativeVideoPreview(player: player)
                            .presentationDetents([.medium, .large])
                            .presentationDragIndicator(.visible)
                    }
            } else if state.visible {
                NativeVideoPreview(player: player)
            } else { Color.clear }
        }
    }
}

private final class VideoPreviewHostingController: UIHostingController<VideoPreviewTestRoot> {
    private(set) var didAppear = false
    private(set) var didDisappear = false
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        didAppear = true
        didDisappear = false
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        didDisappear = true
    }
}

/// AVKit 挂载实际本地视频，仅播放命令和位置使用记录替身，不验证远端 HLS。
private final class VideoPreviewRecordingPlayer: AVPlayer {
    private var requestedRate: Float = 0
    private(set) var playCalls = 0
    private(set) var pauseCalls = 0
    private(set) var seekTargets: [Double] = []
    override var rate: Float {
        get { requestedRate }
        set { requestedRate = newValue }
    }
    override func play() { playCalls += 1; requestedRate = 1 }
    override func pause() { pauseCalls += 1; requestedRate = 0 }
    override func currentTime() -> CMTime { CMTime(seconds: 0.35, preferredTimescale: 600) }
    override func seek(to time: CMTime) { seekTargets.append(time.seconds) }
    override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime,
                       completionHandler: @escaping @Sendable (Bool) -> Void) {
        seekTargets.append(time.seconds)
        completionHandler(true)
    }
}

private enum VideoPreviewTestError: Error {
    case fixture(String)
}
