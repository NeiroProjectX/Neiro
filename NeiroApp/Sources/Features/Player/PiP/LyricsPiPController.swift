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

// MARK: - 代理共享状态锁

/// 线程安全维护代理暂停上报开关，保证任意系统回调队列读取时零数据竞争。
private final class PiPPauseReportingGate: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = false

    func setEnabled(_ value: Bool) {
        lock.lock()
        enabled = value
        lock.unlock()
    }

    func isEnabled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled
    }
}

// MARK: - Sample Buffer Playback Delegate

/// 将画中画播放控制转发给现有音频服务；画中画仅渲染歌词，不创建独立音频播放器。
final class LyricsPiPPlaybackDelegate: NSObject, AVPictureInPictureSampleBufferPlaybackDelegate {

    private weak var audioPlayer: AudioPlayerService?
    private let pauseReportingGate: PiPPauseReportingGate
    var onRenderSizeChange: ((CMVideoDimensions) -> Void)?

    fileprivate init(audioPlayer: AudioPlayerService, pauseReportingGate: PiPPauseReportingGate) {
        self.audioPlayer = audioPlayer
        self.pauseReportingGate = pauseReportingGate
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
        Self.resolvedTimeRange(duration: audioPlayer?.systemPlaybackSnapshot.duration)
    }

    /// 优先返回静态有限时长 `[0, duration]`，与 `requiresLinearPlayback` 配合屏蔽系统直播角标与 15 秒跳播控件；时长尚未就绪时回落无穷大。
    static func resolvedTimeRange(duration: Double?) -> CMTimeRange {
        if let duration, duration.isFinite, duration > 0 {
            return CMTimeRange(start: .zero, duration: CMTime(seconds: duration, preferredTimescale: 600))
        }
        return CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        // 启动与预热窗口固定上报非暂停以防起播缓冲阻断弹出；激活后按播放会话状态实时同步。
        guard pauseReportingGate.isEnabled() else { return false }
        return audioPlayer?.systemPlaybackSnapshot.isSessionActive != true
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

/// 管理基于 `AVSampleBufferDisplayLayer` 的悬浮歌词画中画会话，支持提前预热与前台点击即刻弹出。
/// 启动阶段若底层宿主暂被遮挡未就绪，会在极短检查后请求上浮解遮挡并在 `didStart` 时立即归位。
final class LyricsPiPController: NSObject, AVPictureInPictureControllerDelegate {

    /// 状态变化回调（主线程）。
    var onStateChange: ((LyricsPiPState) -> Void)?

    /// 渲染尺寸变化回调（主线程）。
    var onRenderSizeChange: ((CMVideoDimensions) -> Void)? {
        didSet { playbackDelegate.onRenderSizeChange = onRenderSizeChange }
    }

    /// 启动前通知 Manager 刷新首帧。
    var onWillStart: (() -> Void)?

    /// 停止前通知 Manager 恢复宿主视图默认层级。
    var onWillStop: (() -> Void)?

    /// 通知 Manager 系统请求恢复界面。
    var onRestoreUI: (() -> Void)?

    /// 通知 Manager 临时调整宿主视图层级，以在底层宿主暂未就绪时短时解遮挡，常态保持后置。
    var onForegroundElevationChange: ((Bool) -> Void)?

    private let renderer: LyricsPiPRenderer
    private let pauseReportingGate = PiPPauseReportingGate()
    private let playbackDelegate: LyricsPiPPlaybackDelegate
    private var pipController: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var decodeFailureObserver: NSObjectProtocol?

    private var pendingStart = false
    private var pendingElevationTask: Task<Void, Never>?
    private var pendingStartTimeout: Task<Void, Never>?
    private static let foregroundElevationDelayMs: UInt64 = 100
    private static let pendingStartTimeoutSeconds: UInt64 = 8

    init(renderer: LyricsPiPRenderer, audioPlayer: AudioPlayerService) {
        self.renderer = renderer
        self.playbackDelegate = LyricsPiPPlaybackDelegate(
            audioPlayer: audioPlayer,
            pauseReportingGate: pauseReportingGate
        )
        super.init()
        observeDecodeFailure()
    }

    deinit {
        possibleObservation?.invalidate()
        pendingElevationTask?.cancel()
        pendingStartTimeout?.cancel()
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

    /// 通知系统画中画代理重读当前播放状态与倍速。
    func invalidatePlaybackState() {
        pipController?.invalidatePlaybackState()
    }

    /// 建立采样显示层画中画内容源并开启就绪状态观察；提前调用不会自动弹出悬浮窗。
    @discardableResult
    func prepare() -> Bool {
        guard Self.isSupported else {
            onStateChange?(.unavailable)
            return false
        }
        guard pipController == nil else { return true }

        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: renderer.displayLayer,
            playbackDelegate: playbackDelegate
        )
        let controller = AVPictureInPictureController(contentSource: contentSource)
        controller.delegate = self
        // 仅由「悬浮」按钮主动触发，不接管退桌面自动弹出以保持系统原生收起动画。
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        controller.requiresLinearPlayback = true
        pipController = controller

        observePossible(controller)
        return true
    }

    /// 在前台立即启动画中画；若暂受底层遮挡未就绪则短暂等待后上浮解遮挡并即刻弹出。
    func start() {
        guard prepare() else { return }
        guard let controller = pipController else {
            onStateChange?(.failed("PiP 控制器未初始化"))
            return
        }
        pauseReportingGate.setEnabled(false)
        onStateChange?(.starting)
        log("start(sampleBuffer): possible=\(controller.isPictureInPicturePossible)")
        if controller.isPictureInPicturePossible {
            pendingStart = false
            cancelPendingTasks()
            onForegroundElevationChange?(false)
            controller.startPictureInPicture()
        } else {
            pendingStart = true
            controller.invalidatePlaybackState()
            scheduleForegroundElevationCheck()
            startPendingStartTimeout()
            log("start(sampleBuffer): waiting for possible (pendingStart)")
        }
    }

    /// 停止画中画或取消尚未完成的启动。
    func stop() {
        cancelPendingTasks()
        onForegroundElevationChange?(false)
        pauseReportingGate.setEnabled(false)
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
        cancelPendingTasks()
        onForegroundElevationChange?(false)
        pauseReportingGate.setEnabled(false)
        possibleObservation?.invalidate()
        possibleObservation = nil
        if let obs = decodeFailureObserver {
            NotificationCenter.default.removeObserver(obs)
            decodeFailureObserver = nil
        }
        if let controller = pipController {
            controller.canStartPictureInPictureAutomaticallyFromInline = false
            if controller.isPictureInPictureActive {
                controller.stopPictureInPicture()
            }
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
        cancelPendingTasks()
        pauseReportingGate.setEnabled(true)
        onForegroundElevationChange?(false)
        pictureInPictureController.invalidatePlaybackState()
        log("didStart: active")
        onStateChange?(.active)
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        pendingStart = false
        cancelPendingTasks()
        pauseReportingGate.setEnabled(false)
        onForegroundElevationChange?(false)
        log("didStop: inactive")
        onStateChange?(.inactive)
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        pendingStart = false
        cancelPendingTasks()
        pauseReportingGate.setEnabled(false)
        onForegroundElevationChange?(false)
        log("failedToStart: \(error.localizedDescription)")
        onStateChange?(.failed("启动失败：\(error.localizedDescription)"))
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStopPictureInPictureWithError error: Error
    ) {
        onForegroundElevationChange?(false)
        log("failedToStop: \(error.localizedDescription)")
        onStateChange?(.failed("停止失败：\(error.localizedDescription)"))
    }

    func pictureInPictureControllerWillStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        pauseReportingGate.setEnabled(false)
        onForegroundElevationChange?(false)
        log("willStop: stopping")
        onStateChange?(.stopping)
        onWillStop?()
    }

    // MARK: - restoreUserInterface

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        log("restoreUI: restoreRequested, completion(true)")
        onRestoreUI?()
        completionHandler(true)
    }

    // MARK: - 私有

    private func observePossible(_ controller: AVPictureInPictureController) {
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] ctrl, change in
            let possible = change.newValue ?? ctrl.isPictureInPicturePossible
            DispatchQueue.main.async {
                guard let self else { return }
                self.log("possible changed: \(possible) (pendingStart=\(self.pendingStart))")
                if possible && self.pendingStart {
                    self.pendingStart = false
                    self.cancelPendingTasks()
                    self.pipController?.startPictureInPicture()
                }
            }
        }
    }

    private func scheduleForegroundElevationCheck() {
        pendingElevationTask?.cancel()
        pendingElevationTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Self.foregroundElevationDelayMs))
            guard !Task.isCancelled else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingStart, let ctrl = self.pipController else { return }
                if ctrl.isPictureInPicturePossible {
                    self.pendingStart = false
                    self.cancelPendingTasks()
                    ctrl.startPictureInPicture()
                } else {
                    self.log("pendingStart still false in background layer → elevate host view briefly")
                    self.onForegroundElevationChange?(true)
                }
            }
        }
    }

    private func startPendingStartTimeout() {
        pendingStartTimeout?.cancel()
        pendingStartTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.pendingStartTimeoutSeconds))
            guard !Task.isCancelled else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingStart else { return }
                self.pendingStart = false
                self.pendingStartTimeout = nil
                self.pendingElevationTask?.cancel()
                self.pendingElevationTask = nil
                self.pauseReportingGate.setEnabled(false)
                self.onForegroundElevationChange?(false)
                self.log("start timeout: possible never became true")
                self.onStateChange?(.failed("PiP 启动超时（未变为 possible）"))
            }
        }
    }

    private func cancelPendingTasks() {
        pendingElevationTask?.cancel()
        pendingElevationTask = nil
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
