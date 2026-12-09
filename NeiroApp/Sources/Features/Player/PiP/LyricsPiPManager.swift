import AVFoundation
import Observation
import SwiftUI
import UIKit

// MARK: - LyricsPiPManager

/// 协调歌词画中画的字幕、渲染器与控制器生命周期：前台点击即刻弹出，退回桌面保持系统原生动画。
/// 由播放器边界事件推进歌词、心跳保活采样队列，并在切轨时热更新字幕而不阻断主播放。
@Observable
@MainActor
final class LyricsPiPManager {

    // MARK: - 宿主几何常量

    /// 宿主视图尺寸，与 `1300×200` 画布保持 `13:2` 比例以藏入灵动岛物理遮罩区域内。
    static let hostPointSize = CGSize(width: 117, height: 18)
    /// 宿主视图连续圆角半径。
    static let hostCornerRadius: CGFloat = 6

    // MARK: - 公开状态

    /// 当前 PiP 会话生命周期状态（与 modeEnabled 分离）。
    private(set) var state: LyricsPiPState = .inactive

    /// 悬浮歌词开关；点击开启后立即在前台启动悬浮窗，停止或源不可用时关闭。
    private(set) var modeEnabled: Bool = false

    private(set) var isArmed: Bool = false

    /// 宿主视图层叠序号：常态置后隐藏（`-100`）；启动受遮挡时短暂上浮（`250`），启动后立即归位。
    private(set) var hostOverlayZIndex: Double = -100

    /// 宿主视图距物理屏幕顶边的偏移（点），使其位于灵动岛或顶部安全区中央。
    private(set) var hostTopOffset: CGFloat = 20.5

    // MARK: - 私有资源

    // 内部资源不参与界面观察，避免渲染与监听器变化触发视图刷新。
    @ObservationIgnored private let audioPlayer = AudioPlayerService.shared
    @ObservationIgnored private var renderer: LyricsPiPRenderer?
    @ObservationIgnored private var controller: LyricsPiPController?

    @ObservationIgnored private var currentDocument: SubtitleDocument?
    /// 当前配置轨道，用于切轨去重与重试（不直接参与采样绘制）。
    @ObservationIgnored private var currentTrack: AudioTrack?

    @ObservationIgnored private var lastPushedContent: PiPRenderContent?

    /// RunLoop 周期保活定时器（250ms），重推当前已缓存歌词帧，不轮询歌词文档。
    @ObservationIgnored private var heartbeatTimer: Timer?
    /// 上一次同步给显示层主控时间基的速率，避免无变化时重复刷新时间线。
    @ObservationIgnored private var lastSyncedTimelineRate: Double?
    /// `beginSourceTransition` 已切走旧曲目时置位，确保随后 `configure` 强制刷新时间基与采样队列。
    @ObservationIgnored private var pendingTrackTimelineFlush: Bool = false
    /// 由边界事件更新的歌词缓存；定位与切轨即时刷新，心跳仅重推缓存。
    @ObservationIgnored private var currentPiPText: String = ""
    /// 当前生效的字幕来源键，用于区分同轨重配与跨轨异步结果。
    @ObservationIgnored private var currentConfiguredSourceKey: String?
    /// 与 RootView 共享的字幕加载基础设施，供后台切轨时直接拉取新轨字幕。
    @ObservationIgnored private weak var subtitleLibrary: SubtitleLibraryStore?
    @ObservationIgnored private weak var lyricsStore: LyricsStore?
    @ObservationIgnored private var trackObserverBox: NotificationObserverBox?
    @ObservationIgnored private var lifecycleObserverBoxes: [NotificationObserverBox] = []
    @ObservationIgnored private var backgroundSubtitleTask: Task<Void, Never>?
    @ObservationIgnored private var pendingLoadSourceKey: String?
    /// 显式定位监听 token（seek、stop 或切轨时触发即时刷新，不替代边界观察）。
    @ObservationIgnored private var positionListenerID: UUID?
    /// AVPlayer 边界观察 token，切轨或关闭悬浮歌词时精确注销。
    @ObservationIgnored private var boundaryObserverToken: Any?
    /// 边界观察代次，用于丢弃旧音轨异步回调。
    @ObservationIgnored private var boundaryGeneration: Int = 0

    /// 独立持有并释放 NotificationCenter token，满足严格并发隔离约束。
    private final class NotificationObserverBox: @unchecked Sendable {
        private let token: NSObjectProtocol
        init(token: NSObjectProtocol) { self.token = token }
        deinit { NotificationCenter.default.removeObserver(token) }
    }

    /// Controller 生成代次，递增后用于丢弃已释放控制器的异步回调。
    @ObservationIgnored private var controllerGeneration: Int = 0

    /// 根容器注入的 `AVSampleBufferDisplayLayer` 宿主视图，跨页面切换保持不断开。
    @ObservationIgnored private weak var hostPlayerView: PiPHostPlayerView?
    /// 若未通过根容器注入宿主视图，则按相同尺寸兜底挂载到当前窗口根视图下方。
    @ObservationIgnored private weak var ownedFallbackHostView: PiPHostPlayerView?

    // MARK: - 停止意图与 restore 标记

    /// 停止原因决定是否保留模式，并将用户关闭或切轨后的迟到失败归为预期取消。
    @ObservationIgnored private var stopIntent: StopIntent = .none

    @ObservationIgnored private var restoreRequested: Bool = false

    /// 决定停止后资源与模式处理方式的原因。
    enum StopIntent { case none, userDisabled, sourceUnavailable }

    // MARK: - 公开查询

    var canStart: Bool {
        LyricsPiPController.isSupported && audioPlayer.currentTrack != nil && lyricsAvailable
    }

    var lyricsAvailable: Bool {
        guard let doc = currentDocument else { return false }
        return !doc.entries.isEmpty
    }

    private var hasNoActiveResources: Bool {
        !modeEnabled
            && state == .inactive
            && controller == nil
            && renderer == nil
            && heartbeatTimer == nil
            && !isArmed
    }

    // MARK: - 服务绑定与配色刷新

    /// 绑定共享字幕仓与库，并直连播放器切轨通知，确保后台切歌不依赖 SwiftUI 视图重算也能加载新字幕。
    func bindSubtitleServices(library: SubtitleLibraryStore, store: LyricsStore) {
        subtitleLibrary = library
        lyricsStore = store
        guard trackObserverBox == nil else { return }
        let token = NotificationCenter.default.addObserver(
            forName: AudioPlayerService.currentTrackChangedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleAudioPlayerTrackChanged()
            }
        }
        trackObserverBox = NotificationObserverBox(token: token)
    }

    /// 绑定根容器注入的采样宿主视图；挂载入窗口且已有同步歌词时在空闲期提前预热。
    func bindHostPlayerView(_ view: PiPHostPlayerView) {
        let changed = hostPlayerView !== view
        hostPlayerView = view
        updateHostTopOffset(for: view.window)
        view.onDidMoveToWindow = { [weak self] movedView in
            Task { @MainActor [weak self] in
                guard let self, self.hostPlayerView === movedView else { return }
                self.updateHostTopOffset(for: movedView.window)
                self.warmSessionIfPossible()
            }
        }
        view.onSafeAreaChange = { [weak self] changedView in
            Task { @MainActor [weak self] in
                guard let self, self.hostPlayerView === changedView else { return }
                self.updateHostTopOffset(for: changedView.window)
            }
        }
        guard changed, view.window != nil, canStart, controller == nil else { return }
        Task { @MainActor [weak self] in
            self?.warmSessionIfPossible()
        }
    }

    private func ensureLifecycleObservers() {
        guard lifecycleObserverBoxes.isEmpty else { return }
        let willResignActive = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.modeEnabled, self.isArmed else { return }
                self.pushCurrentFrame(force: true)
            }
        }
        let didBecomeActive = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.state != .starting {
                    self.hostOverlayZIndex = -100
                }
                guard self.modeEnabled, (self.state == .active || self.state == .starting || self.isArmed) else { return }
                self.pushCurrentFrame(force: false)
            }
        }
        lifecycleObserverBoxes = [
            NotificationObserverBox(token: willResignActive),
            NotificationObserverBox(token: didBecomeActive)
        ]
    }

    /// 播放态、有效时长或倍速变化时同步系统画中画代理与主控时间基。
    func handlePlaybackStateChanged() {
        guard state == .active || state == .starting || isArmed else { return }
        syncTimelineToPlayer(forceFlush: false)
        controller?.invalidatePlaybackState()
        if state == .active || state == .starting {
            pushCurrentFrame(force: true)
        }
    }

    /// 外观模式或悬浮配色变更时即时同步底层画布与激活会话画面。
    func refreshAppearance() {
        let palette = currentPiPPalette()
        renderer?.updateLayerBackground(palette.background)
        guard state != .stopping, renderer != nil else { return }
        if state == .active || state == .starting || isArmed {
            pushCurrentFrame(force: true)
        }
    }

    // MARK: - 数据源配置

    /// 同步字幕与轨道，复用现有 PiP 会话与显示层热更新内容；确认新轨无同步字幕时结束会话。
    func configure(document: SubtitleDocument?, track: AudioTrack?, sourceKey: String? = nil) {
        let resolvedKey = sourceKey ?? subtitleLibrary.map {
            SubtitlePlaybackRequest(track: track, library: $0).key
        }
        let trackChanged = track?.id != currentTrack?.id || pendingTrackTimelineFlush
        pendingTrackTimelineFlush = false

        // 未启用且无预热资源时仅记录字幕，待视图就绪后按需预热。
        if hasNoActiveResources {
            currentDocument = document
            currentTrack = track
            currentConfiguredSourceKey = resolvedKey
            handlePlaybackPosition(audioPlayer.pipPlaybackPosition)
            if hostPlayerView?.window != nil, canStart {
                Task { @MainActor [weak self] in
                    self?.warmSessionIfPossible()
                }
            }
            return
        }

        currentDocument = document
        currentTrack = track
        currentConfiguredSourceKey = resolvedKey
        let playbackPos = audioPlayer.pipPlaybackPosition

        if !lyricsAvailable {
            currentPiPText = ""
            modeEnabled = false
            stopIntent = .sourceUnavailable
            unregisterBoundaryObserver()
            stopActiveThenReleaseOrRelease()
            return
        }

        if trackChanged {
            currentPiPText = lyricText(at: playbackPos)
            syncTimelineToPlayer(explicitPosition: playbackPos, forceFlush: true)
        }
        handlePlaybackPosition(playbackPos)

        if !modeEnabled && state == .inactive {
            let palette = currentPiPPalette()
            renderer?.updateLayerBackground(palette.background)
            pushCurrentFrame(force: true)
            return
        }

        rebuildBoundaryObserver()
        controller?.invalidatePlaybackState()

        if state == .active || state == .starting {
            let palette = currentPiPPalette()
            renderer?.updateLayerBackground(palette.background)
            pushCurrentFrame(force: true)
        } else if modeEnabled && state != .stopping {
            // 仅在前台就绪时刷新首帧；后台状态下不拉起新会话，避免干扰系统退场动画。
            if UIApplication.shared.applicationState != .background {
                armSessionIfNeeded()
                pushCurrentFrame(force: true)
            }
        }
    }

    // MARK: - 切轨隔离与后台加载

    /// 清除旧字幕并保留当前会话，等待新轨字幕到达后更新内容。
    func beginSourceTransition(track: AudioTrack?, sourceKey: String? = nil) {
        let resolvedKey = sourceKey ?? subtitleLibrary.map {
            SubtitlePlaybackRequest(track: track, library: $0).key
        }
        if track?.id == currentTrack?.id,
           let resolvedKey,
           ((resolvedKey == currentConfiguredSourceKey && currentDocument != nil)
            || (backgroundSubtitleTask != nil && resolvedKey == pendingLoadSourceKey)) {
            log("beginSourceTransition: already configured or loading for track/key → keep transition")
            return
        }

        // 关闭且无任何运行期资源时直接返回，避免无效释放或递增控制器代次。
        if hasNoActiveResources {
            currentDocument = nil
            currentTrack = track
            currentConfiguredSourceKey = nil
            currentPiPText = ""
            pendingTrackTimelineFlush = false
            unregisterBoundaryObserver()
            stopIntent = .none
            restoreRequested = false
            return
        }

        if track?.id != currentTrack?.id {
            pendingTrackTimelineFlush = true
        }
        currentDocument = nil
        currentTrack = track
        currentConfiguredSourceKey = nil
        currentPiPText = ""
        unregisterBoundaryObserver()

        switch state {
        case .active, .starting:
            // 保持活跃会话与显示层，直接刷新内容避免重启中断。
            stopIntent = .none
            let palette = currentPiPPalette()
            renderer?.updateLayerBackground(palette.background)
            pushCurrentFrame(force: true)
            controller?.invalidatePlaybackState()
            log("beginSourceTransition: active/starting session preserved for hot-swap (modeEnabled=\(modeEnabled))")
        case .stopping:
            log("beginSourceTransition: stopping in flight, wait didStop")
        default:
            stopIntent = .none
            log("beginSourceTransition: armed/inactive cleared old lyrics, wait new subtitle")
        }
    }

    private func handleAudioPlayerTrackChanged() {
        let track = audioPlayer.currentTrack
        if track == nil {
            if modeEnabled || state != .inactive || controller != nil || renderer != nil {
                tearDown()
            }
            return
        }
        guard modeEnabled || state == .active || state == .starting || isArmed else { return }
        guard let library = subtitleLibrary else { return }

        let request = SubtitlePlaybackRequest(track: track, library: library)
        if track?.id == currentTrack?.id {
            if request.key == currentConfiguredSourceKey && currentDocument != nil {
                return
            }
            if backgroundSubtitleTask != nil && request.key == pendingLoadSourceKey {
                return
            }
        }

        backgroundSubtitleTask?.cancel()
        pendingLoadSourceKey = request.key
        beginSourceTransition(track: track, sourceKey: request.key)

        guard let store = lyricsStore else { return }
        let targetTrack = track
        let expectedKey = request.key
        backgroundSubtitleTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer {
                if self.pendingLoadSourceKey == expectedKey {
                    self.pendingLoadSourceKey = nil
                    self.backgroundSubtitleTask = nil
                }
            }
            guard let source = request.source else {
                self.configure(document: nil, track: targetTrack, sourceKey: expectedKey)
                return
            }
            await store.ensureLoaded(key: expectedKey, source: source)
            guard !Task.isCancelled else { return }
            let latestTrack = self.audioPlayer.currentTrack
            let latestRequest = SubtitlePlaybackRequest(track: latestTrack, library: library)
            guard latestTrack?.id == targetTrack?.id, latestRequest.key == expectedKey else { return }
            let doc = latestRequest.document(from: store.state(for: expectedKey))
            self.configure(document: doc, track: latestTrack, sourceKey: expectedKey)
        }
    }

    // MARK: - 悬浮歌词公开 API

    /// 开启悬浮歌词：立即在前台完成资源准备并请求弹出悬浮窗。
    func enableFloatingLyrics() {
        guard state != .stopping else { return }
        if modeEnabled && (state == .active || state == .starting) { return }
        modeEnabled = true
        stopIntent = .none
        restoreRequested = false
        registerPositionListener()
        rebuildBoundaryObserver()
        log("floating lyrics enabled → arm + immediate start + position listener + boundary observer")
        armSessionIfNeeded()
        startArmedSession()
    }

    /// 关闭悬浮歌词并注销监听，运行中的资源在停止回调后释放。
    func disableFloatingLyrics() {
        backgroundSubtitleTask?.cancel()
        backgroundSubtitleTask = nil
        pendingLoadSourceKey = nil
        modeEnabled = false
        stopIntent = .userDisabled
        restoreRequested = false
        unregisterPositionListener()
        unregisterBoundaryObserver()
        log("floating lyrics disabled by user → stop active or release (listener+boundary removed)")
        stopActiveThenReleaseOrRelease()
    }

    /// 停止运行中的会话后再释放资源；未运行的预备资源可直接释放。
    private func stopActiveThenReleaseOrRelease() {
        switch state {
        case .active, .starting, .stopping:
            log("stopActiveThenRelease: active session → stop PiP")
            controller?.stop()
        default:
            log("stopActiveThenRelease: armed/inactive → direct release")
            releasePiPResources()
        }
    }

    /// 退入后台时仅保持已激活或启动中的悬浮窗，不冷启动新会话以维持系统退场动画。
    func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .background:
            guard modeEnabled, canStart else {
                log("scene background: modeEnabled=\(modeEnabled) canStart=\(canStart) → skip")
                return
            }
            switch state {
            case .active, .starting:
                log("scene background: session \(state) → persist cleanly")
            default:
                log("scene background: session \(state) → skip cold start to preserve home transition")
            }
        case .inactive:
            if modeEnabled && (state == .active || state == .starting || isArmed) {
                pushCurrentFrame(force: true)
            }
            log("scene inactive: refresh active/starting frame")
        case .active:
            if state != .starting {
                hostOverlayZIndex = -100
            }
            if modeEnabled && (state == .active || state == .starting || isArmed) {
                pushCurrentFrame(force: false)
            }
            log("scene active: resync appearance and frame")
        @unknown default:
            break
        }
    }

    // MARK: - 启动/停止（预热与前台弹出）

    /// 在根容器宿主视图就绪且未开启开关时提前预热控制器，使点击「悬浮」时无需从零冷启动。
    private func warmSessionIfPossible() {
        guard !modeEnabled,
              state == .inactive,
              controller == nil,
              hostPlayerView?.window != nil,
              canStart else { return }
        armSessionIfNeeded(forWarmup: true)
    }

    /// 准备控制器、宿主显示层与首帧采样；`forWarmup` 为真时仅预备资源而不激活开关或启动心跳。
    func armSessionIfNeeded(forWarmup: Bool = false) {
        guard (modeEnabled || forWarmup), canStart, controller == nil else { return }
        ensureLifecycleObservers()
        stopIntent = .none
        restoreRequested = false
        hostOverlayZIndex = -100

        if !forWarmup || audioPlayer.isPlaybackSessionActive {
            audioPlayer.setupAudioSession()
            try? AVAudioSession.sharedInstance().setActive(true)
        }

        let resolvedHostView = resolveOrAttachHostView()
        let palette = currentPiPPalette()
        let rend = LyricsPiPRenderer(
            backgroundRGB: palette.background,
            displayLayer: resolvedHostView?.displayLayer
        )
        controllerGeneration += 1
        let capturedGen = controllerGeneration
        let ctrl = LyricsPiPController(renderer: rend, audioPlayer: audioPlayer)
        setupControllerCallbacks(ctrl: ctrl, capturedGen: capturedGen)
        renderer = rend
        controller = ctrl
        lastSyncedTimelineRate = nil
        syncTimelineToPlayer(explicitPosition: audioPlayer.pipPlaybackPosition, forceFlush: false)

        let firstOK = pushCurrentFrame(force: true)
        guard firstOK else {
            log("arm first frame failed: \(rend.lastErrorDescription ?? "未知")")
            if !forWarmup {
                state = .failed("首帧渲染失败：\(rend.lastErrorDescription ?? "未知")")
                modeEnabled = false
            }
            releasePiPResources()
            return
        }
        guard ctrl.prepare() else {
            log("arm prepare failed: unsupported")
            if !forWarmup {
                state = .failed("PiP 控制器准备失败（设备不支持）")
                modeEnabled = false
            }
            releasePiPResources()
            return
        }
        isArmed = true
        if !forWarmup {
            startHeartbeat()
        }
        log("armed(warmup=\(forWarmup)): state=\(state) prepare ok")
    }

    /// 启动已预备的画中画会话，立即推送首帧并请求弹出悬浮窗。
    func startArmedSession() {
        guard modeEnabled, canStart else {
            log("startArmedSession: canStart=false → skip")
            return
        }
        audioPlayer.setupAudioSession()
        try? AVAudioSession.sharedInstance().setActive(true)
        if !isArmed {
            armSessionIfNeeded()
            guard isArmed else { return }
        }
        switch state {
        case .inactive, .failed, .unavailable:
            break
        default:
            log("startArmedSession: state \(state) → skip (already starting/active)")
            return
        }
        state = .starting
        syncTimelineToPlayer(explicitPosition: audioPlayer.pipPlaybackPosition, forceFlush: false)
        startHeartbeat()
        pushCurrentFrame(force: true)
        log("startArmedSession: state=.starting + heartbeat")
        controller?.start()
    }

    /// 调试入口，准备并请求启动画中画；前台是否立即显示由系统决定。
    func start() {
        modeEnabled = true
        armSessionIfNeeded()
        startArmedSession()
    }

    /// 释放画中画资源并清空字幕与轨道配置。
    func tearDown() {
        backgroundSubtitleTask?.cancel()
        backgroundSubtitleTask = nil
        pendingLoadSourceKey = nil
        releasePiPResources()
        // 真正销毁须精确注销两类监听器并清缓存文本，
        // 不留 AudioPlayerService listener 闭包或 boundary token。
        unregisterPositionListener()
        unregisterBoundaryObserver()
        currentPiPText = ""
        currentDocument = nil
        currentTrack = nil
        currentConfiguredSourceKey = nil
        modeEnabled = false
        stopIntent = .none
        restoreRequested = false
        state = .inactive
    }

    /// 递增控制器代次使旧异步回调失效，并释放运行资源（保留轨道配置供重试）。
    private func releasePiPResources() {
        controllerGeneration += 1
        hostOverlayZIndex = -100
        stopHeartbeat()
        lastSyncedTimelineRate = nil
        pendingTrackTimelineFlush = false
        controller?.tearDown()
        controller = nil
        detachDisplayLayer()
        renderer = nil
        lastPushedContent = nil
        isArmed = false
        if !modeEnabled {
            stopIntent = .none
            restoreRequested = false
            unregisterPositionListener()
            unregisterBoundaryObserver()
        }
    }

    // MARK: - 私有：Controller 回调设置

    /// 为新建 Controller 绑定全部回调，并通过 generation 丢弃已失效控制器的异步回调。
    private func setupControllerCallbacks(ctrl: LyricsPiPController, capturedGen: Int) {
        ctrl.onStateChange = { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self, self.controllerGeneration == capturedGen else { return }
                self.applyControllerState(newState)
            }
        }
        ctrl.onRenderSizeChange = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.controllerGeneration == capturedGen, self.state == .active else { return }
                self.pushCurrentFrame(force: false)
            }
        }
        ctrl.onForegroundElevationChange = { [weak self] elevated in
            Task { @MainActor [weak self] in
                guard let self, self.controllerGeneration == capturedGen else { return }
                let allowElevation = elevated && self.state == .starting && self.modeEnabled
                self.hostOverlayZIndex = allowElevation ? 250 : -100
            }
        }
        ctrl.onWillStart = { [weak self] in
            Self.runOnMainSync {
                guard let self, self.controllerGeneration == capturedGen else { return }
                if self.state != .active {
                    self.state = .starting
                }
                self.syncTimelineToPlayer(explicitPosition: self.audioPlayer.pipPlaybackPosition, forceFlush: false)
                self.startHeartbeat()
                self.pushCurrentFrame(force: true)
                self.log("willStart: force initial sample buffer")
            }
        }
        ctrl.onWillStop = { [weak self] in
            Self.runOnMainSync {
                guard let self, self.controllerGeneration == capturedGen else { return }
                self.hostOverlayZIndex = -100
                self.log("willStop: keep steady frame during collapse")
            }
        }
        ctrl.onRestoreUI = { [weak self] in
            Self.runOnMainSync {
                guard let self, self.controllerGeneration == capturedGen else { return }
                self.hostOverlayZIndex = -100
                self.restoreRequested = true
                self.log("restoreUI: restoreRequested=true")
            }
        }
    }

    /// AVKit 同步代理回调须在返回系统前完成首帧刷新与层级重置，主线程内同步执行。
    private static func runOnMainSync(_ work: @MainActor @Sendable @escaping () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(work)
        } else {
            Task { @MainActor in work() }
        }
    }

    // MARK: - 私有：状态应用

    private func applyControllerState(_ newState: LyricsPiPState) {
        switch newState {
        case .inactive:
            handleInactive()
        case .failed(let reason):
            hostOverlayZIndex = -100
            // 预期取消（userDisabled/sourceUnavailable/restoreRequested）归为 inactive。
            if isExpectedCancellation() {
                log("failed arrived after expected cancel (stopIntent=\(stopIntent) restoreRequested=\(restoreRequested)) → treat as inactive")
                handleInactive()
            } else {
                log("failed: \(reason) | reset modeEnabled and release resources")
                modeEnabled = false
                unregisterPositionListener()
                unregisterBoundaryObserver()
                state = .failed(reason)
                releasePiPResources()
            }
        case .stopping:
            hostOverlayZIndex = -100
            state = .stopping
            log("stopping: keep active frame until didStop")
        case .active:
            hostOverlayZIndex = -100
            state = .active
            syncTimelineToPlayer(explicitPosition: audioPlayer.pipPlaybackPosition, forceFlush: false)
            controller?.invalidatePlaybackState()
            log("active: force sample frame & keep overlay hidden")
            pushCurrentFrame(force: true)
        default:
            break
        }
    }

    /// 识别用户关闭、切轨或恢复界面过程中迟到的预期失败。
    private func isExpectedCancellation() -> Bool {
        return stopIntent != .none || restoreRequested
    }

    /// 停止完成后同步关闭开关并释放资源；空闲且仍有带词音轨时重新预热。
    private func handleInactive() {
        hostOverlayZIndex = -100
        state = .inactive
        modeEnabled = false
        stopIntent = .none
        restoreRequested = false
        unregisterPositionListener()
        unregisterBoundaryObserver()
        stopHeartbeat()
        releasePiPResources()
        log("didStop: modeEnabled=false (clean inactive)")
        if hostPlayerView?.window != nil, canStart {
            Task { @MainActor [weak self] in
                self?.warmSessionIfPossible()
            }
        }
    }

    // MARK: - 私有：推帧

    /// 向 `AVSampleBufferDisplayLayer` 推送当前歌词与配色帧；失败时自动 flush 并重试一次。
    @discardableResult
    private func pushCurrentFrame(force: Bool) -> Bool {
        guard let rend = renderer else { return false }
        let content = buildCurrentContent()
        if force || content != lastPushedContent {
            var ok = rend.renderAndEnqueue(content)
            if !ok {
                rend.flush()
                ok = rend.renderAndEnqueue(content)
            }
            if ok {
                lastPushedContent = content
            }
            return ok
        }
        return true
    }

    private func buildCurrentContent() -> PiPRenderContent {
        let palette = currentPiPPalette()
        return PiPRenderContent(
            text: currentPiPText,
            backgroundRGB: palette.background,
            textRGB: palette.text
        )
    }

    private func currentPiPPalette() -> (background: UInt32, text: UInt32) {
        AppearanceSettings.shared.resolvedPiPColors()
    }

    /// 仅在定位事件或切轨配置时主动查句，不由 heartbeat/pushCurrentFrame 轮询调用。
    private func lyricText(at position: Double) -> String {
        guard let doc = currentDocument, !doc.entries.isEmpty else { return "" }
        guard let idx = doc.index(at: position) else { return "" }
        return Self.trimLyric(doc.entries[idx].text)
    }

    private static func trimLyric(_ raw: String) -> String {
        raw
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 私有：播放器 position 事件处理

    /// 响应定位、停止与切轨事件，同步时间基并立即刷新当前歌词；连续播放由边界观察推进。
    private func handlePlaybackPosition(_ seconds: Double) {
        if renderer != nil {
            syncTimelineToPlayer(explicitPosition: seconds, forceFlush: false)
        }
        let text = lyricText(at: seconds)
        guard text != currentPiPText else { return }
        currentPiPText = text
        if renderer != nil {
            pushCurrentFrame(force: true)
        }
    }

    /// 注册定位监听并立即同步当前句，弱引用与精确注销避免重复监听和循环引用。
    private func registerPositionListener() {
        if positionListenerID != nil {
            unregisterPositionListener()
        }
        positionListenerID = audioPlayer.addPiPLyricPositionListener { [weak self] seconds in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.handlePlaybackPosition(seconds)
            }
        }
    }

    // MARK: - 私有：AVPlayer boundary observer（歌词推进主事件源）

    /// 以播放器时间线边界事件推进歌词，避免依赖主队列周期观察。
    /// 重建前移除旧观察并更新代次，丢弃旧轨迟到回调。
    private func rebuildBoundaryObserver() {
        unregisterBoundaryObserver()
        guard modeEnabled, let doc = currentDocument, !doc.entries.isEmpty else { return }
        let pairs = doc.entries.enumerated().compactMap { (i, e) -> (Int, Double)? in
            guard e.start.isFinite, e.start >= 0 else { return nil }
            return (i, e.start)
        }.sorted { $0.1 < $1.1 }
        var starts: [Double] = []
        var entryMap: [Int] = []
        for (ei, s) in pairs where starts.last != s {
            starts.append(s)
            entryMap.append(ei)
        }
        guard !starts.isEmpty else { return }
        boundaryGeneration &+= 1
        let capturedGen = boundaryGeneration
        let entries = doc.entries
        boundaryObserverToken = audioPlayer.addPiPLyricBoundaryObserver(times: starts) { [weak self] boundaryIdx, _ in
            MainActor.assumeIsolated {
                guard let self, self.modeEnabled, self.boundaryGeneration == capturedGen else { return }
                let text: String
                if boundaryIdx >= 0, boundaryIdx < entryMap.count {
                    text = Self.trimLyric(entries[entryMap[boundaryIdx]].text)
                } else {
                    text = ""
                }
                guard text != self.currentPiPText else { return }
                self.currentPiPText = text
                if self.renderer != nil {
                    self.pushCurrentFrame(force: true)
                }
            }
        }
    }

    private func unregisterBoundaryObserver() {
        audioPlayer.removePiPLyricBoundaryObserver(boundaryObserverToken)
        boundaryObserverToken = nil
    }

    private func unregisterPositionListener() {
        audioPlayer.removePiPLyricPositionListener(positionListenerID)
        positionListenerID = nil
    }

    // MARK: - 私有：RunLoop Timer heartbeat（周期保活推帧）

    /// 250ms 主运行循环保活定时器：在启动、显示与收起期间重推当前帧以维持画面稳定。
    private func startHeartbeat() {
        stopHeartbeat()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            assert(Thread.isMainThread, "PiP heartbeat Timer fired off main thread")
            MainActor.assumeIsolated {
                guard let self else { return }
                let shouldPush: Bool
                switch self.state {
                case .starting, .active, .stopping:
                    shouldPush = true
                default:
                    shouldPush = false
                }
                guard shouldPush else { return }
                if self.state == .active {
                    self.syncTimelineToPlayer(forceFlush: false)
                }
                let ok = self.pushCurrentFrame(force: true)
                if !ok {
                    let statusStr = self.renderer?.statusDescription ?? "nil"
                    self.log("heartbeat pushFrame failed (state=\(self.state) status=\(statusStr))")
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeatTimer = timer
    }

    private func stopHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
    }

    // MARK: - 私有：主控时间基同步与宿主坐标计算

    private func syncTimelineToPlayer(explicitPosition: Double? = nil, forceFlush: Bool = false) {
        guard let rend = renderer else { return }
        let snapshot = audioPlayer.systemPlaybackSnapshot
        let position = explicitPosition ?? snapshot.interpolatedPosition
        let duration = snapshot.duration
        let targetRate: Double
        if state == .active {
            targetRate = snapshot.isPlaying ? Double(max(0.5, min(2.0, snapshot.speed))) : 0.0
        } else {
            targetRate = 1.0
        }
        let safeTarget = clampedTimelineSeconds(position: position, duration: duration)
        let currentSec = rend.timelineTimeProvider().seconds
        let rateChanged = lastSyncedTimelineRate != targetRate
        let jumpedBackward = safeTarget + 0.05 < (rend.lastEnqueuedSeconds ?? 0)
        let jumpedSignificantly = abs(safeTarget - currentSec) > 1.0
        let nearEnd = duration.isFinite && duration > 0 && currentSec >= max(0, duration - 0.15)

        if forceFlush || jumpedBackward {
            rend.flush(to: safeTarget, duration: duration, rate: targetRate)
            lastSyncedTimelineRate = targetRate
            pushCurrentFrame(force: true)
        } else if rateChanged || jumpedSignificantly || nearEnd {
            rend.syncTimeline(position: safeTarget, duration: duration, rate: targetRate)
            lastSyncedTimelineRate = targetRate
        }
    }

    private func clampedTimelineSeconds(position: Double, duration: Double) -> Double {
        let safePos = position.isFinite ? max(0, position) : 0
        if duration.isFinite, duration > 0 {
            return min(safePos, max(0, duration - 0.1))
        }
        return safePos
    }

    private func updateHostTopOffset(for window: UIWindow?) {
        let offset = Self.preferredHostTopOffset(for: window)
        if abs(hostTopOffset - offset) > 0.25 {
            hostTopOffset = offset
        }
    }

    private static func preferredHostTopOffset(for window: UIWindow?) -> CGFloat {
        preferredHostTopOffset(
            topInset: window?.safeAreaInsets.top ?? 0,
            isPhone: UIDevice.current.userInterfaceIdiom == .phone
        )
    }

    static func preferredHostTopOffset(topInset: CGFloat, isPhone: Bool) -> CGFloat {
        let height = hostPointSize.height
        if isPhone && topInset >= 54 {
            // 灵动岛处于屏幕顶部约 11..48pt 区间，中心对齐约 29.5pt。
            return max(0, 29.5 - height / 2)
        }
        if topInset > 0 {
            return max(2, topInset / 2 - height / 2)
        }
        return 2
    }

    // MARK: - 显示层挂载

    /// 当前主窗口的根视图控制器视图。
    private func currentRootView() -> UIView? {
        AppearanceSettings.activeKeyWindow()?.rootViewController?.view
    }

    /// 优先返回 RootView 常驻注入的 `PiPHostPlayerView`；无 RootView 环境时按 `hostPointSize` 创建兜底视图置于根视图下方。
    private func resolveOrAttachHostView() -> PiPHostPlayerView? {
        if let existing = hostPlayerView {
            return existing
        }
        guard let rootView = currentRootView() else {
            return nil
        }
        let anchorTop = Self.preferredHostTopOffset(for: rootView.window)
        let width = Self.hostPointSize.width
        let height = Self.hostPointSize.height
        let fallback = PiPHostPlayerView(
            frame: CGRect(x: max(0, rootView.bounds.midX - width / 2), y: anchorTop, width: width, height: height)
        )
        fallback.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin]
        if let superview = rootView.superview {
            superview.insertSubview(fallback, belowSubview: rootView)
        } else {
            rootView.insertSubview(fallback, at: 0)
        }
        ownedFallbackHostView = fallback
        return fallback
    }

    private func detachDisplayLayer() {
        ownedFallbackHostView?.removeFromSuperview()
        ownedFallbackHostView = nil
    }

    // MARK: - 私有：日志

    private func log(_ message: String) {
        print("[LyricsPiP] \(message)")
    }
}
