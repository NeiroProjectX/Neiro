import AVFoundation
import AVKit
import Foundation

// MARK: - PiP 状态

/// 供 LyricsPiPManager 向视图发布的画中画生命周期状态。
enum LyricsPiPState: Equatable {
    case inactive               // 未启动
    case starting               // 正在尝试启动（等待 isPictureInPicturePossible）
    case active                 // PiP 窗口已显示
    case stopping               // 正在停止
    case unavailable            // 设备/系统不支持或前置条件不满足
    case failed(String)         // 启动/停止失败（受控，不阻断主播放）
}

// MARK: - Sample Buffer Playback Delegate

/// 将画中画播放控制转发给现有音频服务；画中画只渲染歌词，不另起播放器。
final class LyricsPiPPlaybackDelegate: NSObject, AVPictureInPictureSampleBufferPlaybackDelegate {

    private weak var audioPlayer: AudioPlayerService?
    var onRenderSizeChange: ((CMVideoDimensions) -> Void)?

    init(audioPlayer: AudioPlayerService) {
        self.audioPlayer = audioPlayer
        super.init()
    }

    // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let player = self?.audioPlayer else { return }
            if playing { player.play() } else { player.pause() }
        }
    }

    func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        // 优先返回实际时长，避免系统将有限音频当成直播，改变进度与播放控制。
        // 读取线程安全快照，不同步等待主队列。
        guard let snapshot = audioPlayer?.systemPlaybackSnapshot else { return .invalid }
        let d = snapshot.duration
        if d.isFinite, d > 0 {
            return CMTimeRange(start: .zero, duration: CMTime(seconds: d, preferredTimescale: 600))
        }
        return CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        audioPlayer?.systemPlaybackSnapshot.isPlaying != true
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        DispatchQueue.main.async { [weak self] in
            self?.onRenderSizeChange?(newRenderSize)
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaybackRate playbackRate: Float
    ) {
        DispatchQueue.main.async { [weak self] in
            self?.audioPlayer?.setSpeed(playbackRate)
        }
    }

    // MARK: - skipByInterval（PiP 窗口快进/快退）

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion: @escaping () -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            self?.audioPlayer?.skip(by: skipInterval.seconds)
            completion()
        }
    }
}

// MARK: - PiP Controller

/// 管理用户主动启动的歌词画中画，并向 Manager 回报生命周期与解码失败。
/// 等待系统允许启动时设超时，避免状态永久停留在 starting。
final class LyricsPiPController: NSObject, AVPictureInPictureControllerDelegate {

    /// 状态变化回调（主线程）。
    var onStateChange: ((LyricsPiPState) -> Void)?

    /// 渲染尺寸变化回调（主线程）。
    var onRenderSizeChange: ((CMVideoDimensions) -> Void)? {
        didSet { playbackDelegate.onRenderSizeChange = onRenderSizeChange }
    }

    /// 启动前通知 Manager 推送首帧并开始媒体时间观察。
    var onWillStart: (() -> Void)?

    /// 停止前通知 Manager 保留末帧，媒体时间观察持续到 didStop。
    var onWillStop: (() -> Void)?

    /// 通知 Manager 系统请求恢复界面，以记录诊断。
    var onRestoreUI: (() -> Void)?

    /// 在主线程发布系统是否允许启动的变化。
    var onPossibleChange: ((Bool) -> Void)?

    private let renderer: LyricsPiPRenderer
    private let playbackDelegate: LyricsPiPPlaybackDelegate
    private var pipController: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var decodeFailureObserver: NSObjectProtocol?

    private var pendingStart = false
    private var pendingStartTimeout: Task<Void, Never>?
    private static let pendingStartTimeoutSeconds: UInt64 = 4

    init(renderer: LyricsPiPRenderer, audioPlayer: AudioPlayerService) {
        self.renderer = renderer
        self.playbackDelegate = LyricsPiPPlaybackDelegate(audioPlayer: audioPlayer)
        super.init()
        observeDecodeFailure()
    }

    deinit {
        possibleObservation?.invalidate()
        if let obs = decodeFailureObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    // MARK: - 公开

    static var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    var pipIsPossible: Bool {
        pipController?.isPictureInPicturePossible ?? false
    }

    var pipIsActive: Bool {
        pipController?.isPictureInPictureActive ?? false
    }

    var pipIsSuspended: Bool {
        pipController?.isPictureInPictureSuspended ?? false
    }

    /// 前台启动前重新评估画中画可用性，避免依赖应用进入后台触发状态更新。
    func invalidatePlaybackState() {
        pipController?.invalidatePlaybackState()
    }

    /// 建立画中画内容源和观察；实际启动须由用户调用 start。
    @discardableResult
    func prepare() -> Bool {
        guard Self.isSupported else {
            onStateChange?(.unavailable)
            return false
        }
        guard pipController == nil else { return true }

        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: renderer.displayLayer,
            playbackDelegate: playbackDelegate)
        let controller = AVPictureInPictureController(contentSource: contentSource)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        controller.requiresLinearPlayback = true
        pipController = controller

        observePossible(controller)
        return true
    }

    /// 用户启动画中画；系统暂不允许时等待状态变化，超时后报告失败。
    func start() {
        guard prepare() else { return }
        guard let controller = pipController else {
            onStateChange?(.failed("PiP 控制器未初始化"))
            return
        }
        onStateChange?(.starting)
        log("start: possible=\(controller.isPictureInPicturePossible)")
        if controller.isPictureInPicturePossible {
            controller.startPictureInPicture()
        } else {
            pendingStart = true
            startPendingStartTimeout()
            log("start: waiting for possible (pendingStart)")
        }
    }

    /// 停止画中画或取消尚未完成的启动。
    func stop() {
        cancelPendingStartTimeout()
        guard let controller = pipController else { return }
        if controller.isPictureInPictureActive {
            onStateChange?(.stopping)
            controller.stopPictureInPicture()
        } else {
            pendingStart = false
            log("stop: not active, cancel starting → inactive")
            onStateChange?(.inactive)
        }
    }

    /// 结束画中画并释放观察与渲染资源。
    func tearDown() {
        pendingStart = false
        cancelPendingStartTimeout()
        possibleObservation?.invalidate()
        possibleObservation = nil
        if let obs = decodeFailureObserver {
            NotificationCenter.default.removeObserver(obs)
            decodeFailureObserver = nil
        }
        if let controller = pipController, controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        }
        pipController = nil
        renderer.tearDown()
        onStateChange?(.inactive)
    }

    // MARK: - AVPictureInPictureControllerDelegate

    func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        log("willStart")
        onWillStart?()
    }

    func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        pendingStart = false
        cancelPendingStartTimeout()
        log("didStart: active")
        onStateChange?(.active)
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        log("didStop: inactive")
        onStateChange?(.inactive)
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        pendingStart = false
        cancelPendingStartTimeout()
        log("failedToStart: \(error.localizedDescription)")
        onStateChange?(.failed("启动失败：\(error.localizedDescription)"))
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStopPictureInPictureWithError error: Error
    ) {
        log("failedToStop: \(error.localizedDescription)")
        onStateChange?(.failed("停止失败：\(error.localizedDescription)"))
    }

    func pictureInPictureControllerWillStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        log("willStop: stopping")
        onStateChange?(.stopping)
        onWillStop?()
    }

    // MARK: - restoreUserInterface

    /// 停止时通知系统恢复播放界面并执行系统标准恢复动画。
    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        log("restoreUI: restoreRequested, completion(true)")
        onRestoreUI?()
        completionHandler(true)
    }

    // MARK: - 私有

    // 使用 initial 立即读取当前启动条件，避免仅等待后续变化而漏掉首次启动。
    private func observePossible(_ controller: AVPictureInPictureController) {
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] ctrl, change in
            let possible = change.newValue ?? ctrl.isPictureInPicturePossible
            DispatchQueue.main.async {
                guard let self else { return }
                self.log("possible changed: \(possible) (pendingStart=\(self.pendingStart))")
                self.onPossibleChange?(possible)
                if possible && self.pendingStart {
                    self.pendingStart = false
                    self.cancelPendingStartTimeout()
                    ctrl.startPictureInPicture()
                }
            }
        }
    }

    // MARK: - pendingStart 超时

    private func startPendingStartTimeout() {
        cancelPendingStartTimeout()
        pendingStartTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.pendingStartTimeoutSeconds))
            guard !Task.isCancelled else { return }
            // 控制器未隔离到 MainActor，超时状态必须显式派发回主线程。
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingStart = false
                self.pendingStartTimeout = nil
                self.log("start timeout: possible never became true")
                self.onStateChange?(.failed("PiP 启动超时（未变为 possible）"))
            }
        }
    }

    private func cancelPendingStartTimeout() {
        pendingStartTimeout?.cancel()
        pendingStartTimeout = nil
    }

    private func observeDecodeFailure() {
        decodeFailureObserver = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferDisplayLayerFailedToDecode,
            object: renderer.displayLayer,
            queue: .main
        ) { [weak self] notification in
            let detail = (notification.userInfo?[AVSampleBufferDisplayLayerFailedToDecodeNotificationErrorKey] as? Error)?.localizedDescription
                ?? "未知解码错误"
            self?.log("decode failed: \(detail)")
            self?.onStateChange?(.failed("解码失败：\(detail)"))
        }
    }

    // MARK: - 诊断

    private func log(_ message: String) {
        print("[LyricsPiP] \(message)")
    }
}
