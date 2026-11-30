import AVFoundation
import Observation
import SwiftUI
import UIKit

// MARK: - LyricsPiPManager

/// 协调歌词画中画的字幕、渲染器与控制器生命周期。
/// 前台开启时预备资源，首次进入后台启动；回到前台保留会话。
/// 歌词由播放器边界事件推进，心跳仅重发缓存画面，避免依赖后台可能停更的周期观察。
/// 切轨等待旧会话停止和新字幕就绪后再应用，失败不阻断音频播放。
@Observable
@MainActor
final class LyricsPiPManager {

    // MARK: - 公开状态

    /// 当前 PiP 会话生命周期状态（与 modeEnabled 分离）。
    private(set) var state: LyricsPiPState = .inactive

    /// 后台悬浮模式开关；进入后台启动，返回前台保持，关闭或源不可用时结束。
    private(set) var modeEnabled: Bool = false

    private(set) var isArmed: Bool = false

    // MARK: - 私有资源

    // 内部资源不参与界面观察，避免渲染与监听器变化触发视图刷新。
    @ObservationIgnored private let audioPlayer = AudioPlayerService.shared
    @ObservationIgnored private var renderer: LyricsPiPRenderer?
    @ObservationIgnored private var controller: LyricsPiPController?

    @ObservationIgnored private var currentDocument: SubtitleDocument?
    /// 当前轨道（保留配置供 retry；不用于渲染）。
    @ObservationIgnored private var currentTrack: AudioTrack?

    @ObservationIgnored private var lastPushedContent: PiPRenderContent?

    /// RunLoop Timer heartbeat（250ms，.common 模式），保活 sample-buffer。
    /// 仅 force enqueue 缓存的 currentPiPText，不读取时间/不查 doc。
    @ObservationIgnored private var heartbeatTimer: Timer?
    /// 由边界事件更新的歌词缓存；定位与切轨即时刷新，心跳仅重推缓存。
    @ObservationIgnored private var currentPiPText: String = ""
    /// AudioPlayerService position 事件监听 token。精确注销，防重复注册。
    /// 仅 seek/stop/切轨显式事件触发，不由周期 observer 推进歌词。
    @ObservationIgnored private var positionListenerID: UUID?
    /// AVPlayer boundary observer token。切轨/mode 关闭时移除，防旧轨迟到回调。
    @ObservationIgnored private var boundaryObserverToken: Any?
    /// boundary observer 代次。每次 rebuild 递增，旧回调 capturedGen 不匹配则丢弃。
    @ObservationIgnored private var boundaryGeneration: Int = 0

    /// Controller 生成代次：每次 releasePiPResources/arm 递增，使旧 controller 的异步回调被丢弃。
    @ObservationIgnored private var controllerGeneration: Int = 0

    /// displayLayer 的父图层（root view 同级 CALayer）。
    @ObservationIgnored private weak var sourceParentLayer: CALayer?

    // MARK: - 停止意图与 restore 标记

    /// 停止原因决定是否保留模式，并将用户关闭或切轨后的迟到失败归为预期取消。
    @ObservationIgnored private var stopIntent: StopIntent = .none

    @ObservationIgnored private var restoreRequested: Bool = false

    /// 切轨/关闭在 active 会话走 stop→didStop→release 时，保存新加载的字幕/轨道，
    /// 待 didStop 后按当前 scene 和 mode 重新 arm/start。避免旧 session 未 didStop 就用旧 renderer 推新 doc。
    @ObservationIgnored private var pendingDocument: SubtitleDocument?
    @ObservationIgnored private var pendingTrack: AudioTrack?
    @ObservationIgnored private var hasPendingTransition: Bool = false

    /// 区分字幕尚未返回与已确认无字幕，避免停止回调提前关闭模式。
    /// 仅在存在切轨、字幕已解析且旧会话已停止时应用新源；两种完成顺序均不污染旧渲染器。
    @ObservationIgnored private var pendingSourceResolved: Bool = false
    @ObservationIgnored private var transitionSessionStopped: Bool = false

    /// 决定停止后资源与模式处理方式的原因。
    enum StopIntent { case none, userDisabled, sourceUnavailable, sourceTransition }

    // MARK: - 公开查询

    var canStart: Bool {
        LyricsPiPController.isSupported && audioPlayer.currentTrack != nil && lyricsAvailable
    }

    var lyricsAvailable: Bool {
        guard let doc = currentDocument else { return false }
        return !doc.entries.isEmpty
    }

    // MARK: - 数据源配置

    /// 同步字幕与轨道，按当前场景准备或刷新画中画。
    /// 切轨中的新字幕先暂存，等待旧会话停止；空字幕关闭模式并按生命周期释放资源。
    func configure(document: SubtitleDocument?, track: AudioTrack?) {
        let trackChanged = track?.id != currentTrack?.id
        // 先暂存新字幕，待旧会话停止后应用，避免旧渲染器推送新轨内容。
        if hasPendingTransition {
            pendingDocument = document
            pendingTrack = track
            pendingSourceResolved = true
            if trackChanged { renderer?.flush() }
            log("configure: pending transition, save doc/track, resolved=true (stopped=\(transitionSessionStopped))")
            resolvePendingSourceIfReady()
            return
        }
        // 关闭且无资源时仅保存配置，避免无效准备和布局。
        if modeEnabled == false,
           state == .inactive,
           controller == nil,
           renderer == nil,
           heartbeatTimer == nil,
           isArmed == false {
            currentDocument = document
            currentTrack = track
            // 预备前也更新歌词缓存，使首次心跳即可推送当前句。
            handlePlaybackPosition(audioPlayer.position)
            return
        }
        currentDocument = document
        currentTrack = track
        if trackChanged {
            renderer?.flush()
        }
        handlePlaybackPosition(audioPlayer.position)
        if !lyricsAvailable {
            modeEnabled = false
            stopIntent = .sourceUnavailable
            unregisterBoundaryObserver()
            stopActiveThenReleaseOrRelease()
            return
        }
        if state == .active || state == .starting || state == .stopping {
            pushCurrentFrame(force: true)
        } else if modeEnabled {
            let appState = UIApplication.shared.applicationState
            if appState == .background {
                armSessionIfNeeded()
                if isArmed { startArmedSession() }
            } else {
                armSessionIfNeeded()
                // 字幕到达时刷新预备显示层，避免启动画中画时仍显示无字幕的缓存帧。
                pushCurrentFrame(force: true)
            }
        }
        rebuildBoundaryObserver()
    }

    // MARK: - 切轨隔离

    /// 在切轨的任何挂起点之前清除旧字幕，保留悬浮模式。
    /// 运行中的会话须等停止回调后释放，新字幕暂存；未运行资源可立即释放。
    func beginSourceTransition(track: AudioTrack?) {
        // 关闭且无资源时直接返回，避免无效释放和代次变更。
        if modeEnabled == false,
           state == .inactive,
           controller == nil,
           renderer == nil,
           heartbeatTimer == nil,
           isArmed == false {
            currentDocument = nil
            currentTrack = track
            // 切轨时清空当前歌词缓存并移除 boundary observer。
            currentPiPText = ""
            unregisterBoundaryObserver()
            clearPendingTransition()
            stopIntent = .none
            restoreRequested = false
            return
        }
        currentDocument = nil
        currentTrack = track
        // 切轨时清空当前歌词缓存并移除 boundary observer。
        currentPiPText = ""
        unregisterBoundaryObserver()
        stopIntent = .sourceTransition
        switch state {
        case .active, .starting, .stopping:
            hasPendingTransition = true
            pendingSourceResolved = false
            transitionSessionStopped = false
            pendingDocument = nil
            pendingTrack = nil
            log("beginSourceTransition: active session → stop→didStop→release (pending), keep modeEnabled=\(modeEnabled)")
            prepareCollapseTarget()
            controller?.stop()
        default:
            hasPendingTransition = true
            pendingSourceResolved = false
            transitionSessionStopped = true
            pendingDocument = nil
            pendingTrack = nil
            log("beginSourceTransition: armed/inactive → direct release (pending, session stopped), keep modeEnabled=\(modeEnabled)")
            releasePiPResources()
        }
    }

    // MARK: - 后台模式公开 API

    /// 开启后台悬浮模式：modeEnabled=true，立即 armSessionIfNeeded（前台 prepare，不 start）。
    /// 注册 position 事件监听器（注册时立即播种 currentPiPText），使歌词由播放器事件驱动更新。
    func enableBackgroundMode() {
        guard !modeEnabled else { return }
        modeEnabled = true
        stopIntent = .none
        restoreRequested = false
        registerPositionListener()
        rebuildBoundaryObserver()
        log("background mode enabled → arm (no start in foreground) + position listener + boundary observer")
        armSessionIfNeeded()
    }

    /// 关闭后台悬浮并注销监听，运行中的资源在停止回调后释放。
    func disableBackgroundMode() {
        modeEnabled = false
        stopIntent = .userDisabled
        restoreRequested = false
        unregisterPositionListener()
        // mode 关闭移除 boundary observer，防回调持有已释放资源。
        unregisterBoundaryObserver()
        // 清掉 pending 状态，禁止迟到 configure 复活模式。
        clearPendingTransition()
        log("background mode disabled by user → stop active or release (pending cleared, listener+boundary removed)")
        stopActiveThenReleaseOrRelease()
    }

    /// 停止运行中的会话后再释放资源；未运行的预备资源可直接释放。
    private func stopActiveThenReleaseOrRelease() {
        switch state {
        case .active, .starting, .stopping:
            log("stopActiveThenRelease: active session → stop→didStop→release")
            prepareCollapseTarget()
            controller?.stop()
        default:
            log("stopActiveThenRelease: armed/inactive → direct release")
            releasePiPResources()
        }
    }

    /// 进入后台时启动已启用且可用的画中画，前台与失活变化保持现有会话。
    func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .background:
            guard modeEnabled, canStart else {
                log("scene background: modeEnabled=\(modeEnabled) canStart=\(canStart) → skip")
                return
            }
            switch state {
            case .inactive, .failed, .unavailable:
                log("scene background: startArmedSession (armed=\(isArmed))")
                startArmedSession()
            default:
                log("scene background: session \(state) → skip (persist)")
            }
        case .inactive:
            log("scene inactive: no-op (persist)")
        case .active:
            log("scene active: no-op (persist)")
        @unknown default:
            break
        }
    }

    // MARK: - 启动/停止（两阶段）

    /// 准备控制器、显示层和首帧，等待进入后台再启动。
    /// 准备失败会关闭模式并释放资源，避免重复进入失败循环。
    func armSessionIfNeeded() {
        guard modeEnabled, canStart, controller == nil else { return }
        stopIntent = .none
        restoreRequested = false

        audioPlayer.setupAudioSession()
        try? AVAudioSession.sharedInstance().setActive(true)

        let rend = LyricsPiPRenderer()
        controllerGeneration += 1
        let capturedGen = controllerGeneration
        let ctrl = LyricsPiPController(renderer: rend, audioPlayer: audioPlayer)
        setupControllerCallbacks(ctrl: ctrl, capturedGen: capturedGen)
        renderer = rend
        controller = ctrl

        // 源显示层与根视图同级，置于底部以减少界面恢复时的遮挡。
        guard attachDisplayLayer() else {
            log("arm attach failed: no key window root view / superlayer")
            state = .failed("displayLayer 挂载失败（无可用 root view 同级图层）")
            modeEnabled = false
            releasePiPResources()
            return
        }
        log("arm attached: displayLayer → parentLayer below root view (bottom area)")

        let firstOK = pushCurrentFrame(force: true)
        guard firstOK else {
            log("arm first frame failed: \(rend.lastErrorDescription ?? "未知")")
            state = .failed("首帧渲染失败：\(rend.lastErrorDescription ?? "未知")")
            modeEnabled = false
            releasePiPResources()
            return
        }
        guard ctrl.prepare() else {
            log("arm prepare failed: unsupported")
            state = .failed("PiP 控制器准备失败（设备不支持）")
            modeEnabled = false
            releasePiPResources()
            return
        }
        isArmed = true
        log("armed: state=\(state) prepare ok, no start")
    }

    /// 启动已预备的后台会话；必要时先准备资源。
    func startArmedSession() {
        guard modeEnabled, canStart else {
            log("startArmedSession: canStart=false → skip")
            return
        }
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
        startHeartbeat()
        controller?.invalidatePlaybackState()
        log("startArmedSession: state=.starting + heartbeat + invalidatePlaybackState")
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
        releasePiPResources()
        // 真正销毁须精确注销两类监听器并清缓存文本，
        // 不留 AudioPlayerService listener 闭包或 boundary token。
        unregisterPositionListener()
        unregisterBoundaryObserver()
        currentPiPText = ""
        currentDocument = nil
        currentTrack = nil
        modeEnabled = false
        stopIntent = .none
        restoreRequested = false
        clearPendingTransition()
        state = .inactive
    }

    /// 释放运行资源并保留轨道配置，供重试使用。
    /// 递增控制器代次，使旧异步回调失效。
    private func releasePiPResources() {
        controllerGeneration += 1
        stopHeartbeat()
        controller?.tearDown()
        controller = nil
        detachDisplayLayer()
        renderer = nil
        lastPushedContent = nil
        isArmed = false
    }

    // MARK: - 私有：Controller 回调设置

    /// 为新建 Controller 绑定全部回调（armSessionIfNeeded 用）。
    /// capturedGen 用于回调内 generation guard，丢弃旧 controller 的异步回调。
    private func setupControllerCallbacks(ctrl: LyricsPiPController, capturedGen: Int) {
        ctrl.onStateChange = { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self, self.controllerGeneration == capturedGen else { return }
                self.applyControllerState(newState)
            }
        }
        ctrl.onRenderSizeChange = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.state == .active else { return }
                self.pushCurrentFrame(force: true)
            }
        }
        ctrl.onWillStart = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.log("willStart: force frame")
                self.pushCurrentFrame(force: true)
            }
        }
        ctrl.onWillStop = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.controllerGeneration == capturedGen else { return }
                self.log("willStop: keep last frame + timeObserver (no opacity hack)")
            }
        }
        ctrl.onRestoreUI = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.controllerGeneration == capturedGen else { return }
                self.restoreRequested = true
                self.log("restoreUI: restoreRequested=true (return to app, keep mode)")
            }
        }
    }

    // MARK: - 私有：状态应用

    private func applyControllerState(_ newState: LyricsPiPState) {
        switch newState {
        case .inactive:
            handleInactive()
        case .failed(let reason):
            // 预期取消（userDisabled/sourceTransition/restoreRequested）
            // 迟到的 failedToStart/超时不得进入用户可见 failed，也不关闭仍应保留的 modeEnabled → 归 inactive。
            if isExpectedCancellation() {
                log("failed arrived after expected cancel (stopIntent=\(stopIntent) restoreRequested=\(restoreRequested)) → treat as inactive")
                handleInactive()
            } else {
                log("failed: \(reason) | release resources, keep config")
                state = .failed(reason)
                releasePiPResources()
            }
        case .stopping:
            state = .stopping
            log("stopping: timeObserver continues until didStop")
        case .active:
            state = .active
            log("active: force frame")
            pushCurrentFrame(force: true)
        default:
            break
        }
    }

    /// 识别用户关闭、切轨或恢复界面过程中迟到的预期失败。
    private func isExpectedCancellation() -> Bool {
        return stopIntent != .none || restoreRequested
    }

    /// 停止完成后决定是否保留模式，再释放旧资源。
    /// 切轨仅标记停止完成，由统一入口等待字幕就绪后应用。
    private func handleInactive() {
        state = .inactive
        let wasSourceTransition = (stopIntent == .sourceTransition)
        if stopIntent == .userDisabled || stopIntent == .sourceUnavailable {
            modeEnabled = false
        } else if stopIntent == .none && !restoreRequested {
            modeEnabled = false
        } else {
        }
        let keepMode = modeEnabled
        stopIntent = .none
        if !keepMode {
            restoreRequested = false
            // 真正关闭模式时注销 listener，防回调持有已释放资源；sourceTransition/restore 保持 mode 时保留。
            // 同时移除 boundary observer（歌词推进主事件源）。
            unregisterPositionListener()
            unregisterBoundaryObserver()
        }
        stopHeartbeat()
        releasePiPResources()
        log("didStop: keepMode=\(keepMode) wasSourceTransition=\(wasSourceTransition) hasPending=\(hasPendingTransition) resolved=\(pendingSourceResolved)")
        if wasSourceTransition && hasPendingTransition {
            transitionSessionStopped = true
            resolvePendingSourceIfReady()
        }
        // 保留模式，下次进入后台时再请求启动。
    }

    /// 待新字幕就绪且旧会话停止后消费暂存源，空字幕则关闭模式。
    /// 用户已关闭时丢弃暂存内容，避免迟到结果重新开启。
    private func resolvePendingSourceIfReady() {
        guard hasPendingTransition, pendingSourceResolved, transitionSessionStopped else { return }
        let doc = pendingDocument
        let trk = pendingTrack
        clearPendingTransition()
        guard modeEnabled else {
            log("resolve: mode disabled during transition → drop pending")
            return
        }
        if let doc, !doc.entries.isEmpty {
            currentDocument = doc
            currentTrack = trk
            handlePlaybackPosition(audioPlayer.position)
            rebuildBoundaryObserver()
            log("resolve: apply pending doc, rearm per scene")
            let appState = UIApplication.shared.applicationState
            if appState == .background {
                armSessionIfNeeded()
                if isArmed { startArmedSession() }
            } else {
                armSessionIfNeeded()
            }
        } else {
            modeEnabled = false
            stopIntent = .sourceUnavailable
            log("resolve: pending has no lyrics → close mode (sourceUnavailable)")
        }
    }

    private func clearPendingTransition() {
        hasPendingTransition = false
        pendingSourceResolved = false
        transitionSessionStopped = false
        pendingDocument = nil
        pendingTrack = nil
    }

    // MARK: - 私有：推帧

    /// 显示层失败时重置状态与时间基准，再重试一次提交。
    /// 避免失败状态持续拒绝后续帧，使歌词画面停滞。
    @discardableResult
    private func pushCurrentFrame(force: Bool) -> Bool {
        guard let rend = renderer else { return false }
        let content = buildCurrentContent()
        if force || content != lastPushedContent {
            var ok = rend.renderAndEnqueue(content)
            if !ok, rend.statusDescription == "failed" {
                rend.flush()
                ok = rend.renderAndEnqueue(content)
                log("pushFrame: displayLayer was failed, flushed and retried (ok=\(ok))")
            }
            if ok {
                lastPushedContent = content
            }
            return ok
        }
        return true
    }

    private func buildCurrentContent() -> PiPRenderContent {
        PiPRenderContent(text: currentPiPText)
    }

    /// 仅由 `handlePlaybackPosition`（seek/stop/切轨即时播种）调用，不由 heartbeat/pushCurrentFrame 调用。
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

    /// 响应定位、停止与切轨事件，立即刷新当前歌词；连续播放由边界观察推进。
    private func handlePlaybackPosition(_ seconds: Double) {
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
                guard let self, self.boundaryGeneration == capturedGen else { return }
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

    // MARK: - 私有：RunLoop Timer heartbeat（驱动帧推送）

    /// 主运行循环心跳仅重发歌词缓存以维持采样画面，不读取播放时间或查询文档。
    private func startHeartbeat() {
        stopHeartbeat()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            assert(Thread.isMainThread, "PiP heartbeat Timer fired off main thread")
            MainActor.assumeIsolated {
                guard let self else { return }
                switch self.state {
                case .starting, .active, .stopping:
                    // force=true 保证 sample-buffer 持续供给；pushCurrentFrame 读 currentPiPText（已由事件更新）。
                    // 保留推帧失败原因，便于定位显示层状态与帧拒绝问题。
                    let ok = self.pushCurrentFrame(force: true)
                    if !ok {
                        let statusStr = self.renderer?.statusDescription ?? "nil"
                        self.log("heartbeat pushFrame failed (state=\(self.state) status=\(statusStr))")
                    }
                default:
                    return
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

    // MARK: - 显示层挂载

    /// 当前 keyWindow rootViewController 的稳定 root view
    /// （不优先 presented sheet，否则 sheet 关闭会丢 source）。
    private func currentRootView() -> UIView? {
        UIApplication.shared
            .connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive })?
            .windows.first(where: { $0.isKeyWindow })?
            .rootViewController?.view
    }

    /// 将显示层作为根视图的同级图层挂载，避免参与 SwiftUI 布局。
    /// 真实可见的源层置于底部；缺少根视图或父图层时报告准备失败。
    @discardableResult
    private func attachDisplayLayer() -> Bool {
        guard let rend = renderer else { return false }
        guard let rootView = currentRootView() else {
            log("arm attach failed: no key window root view")
            return false
        }
        guard let parentLayer = rootView.layer.superlayer else {
            log("arm attach failed: root view has no superlayer")
            return false
        }
        let layer = rend.displayLayer
        // 保持 455×70 内容源几何，结合 contentsScale 匹配 1300×200 画布并确保画中画控制器就绪。
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.bounds = CGRect(x: 0, y: 0, width: 455, height: 70)
        layer.position = CGPoint(x: rootView.bounds.midX, y: max(35, rootView.bounds.height - 35))
        layer.opacity = 1
        layer.backgroundColor = UIColor.black.cgColor
        layer.videoGravity = .resizeAspect
        layer.contentsScale = 1300.0 / 455.0
        parentLayer.insertSublayer(layer, below: rootView.layer)
        CATransaction.commit()
        sourceParentLayer = parentLayer
        return true
    }

    private func detachDisplayLayer() {
        renderer?.displayLayer.removeFromSuperlayer()
        sourceParentLayer = nil
    }

    // MARK: - 收回落点

    /// 收回动画落点宽度，适配顶部安全区中心。
    private static let collapseTargetWidth: CGFloat = 104

    /// 停止前将内容源图层收拢至屏幕顶部安全区，提供平滑收回落点。
    private func prepareCollapseTarget() {
        guard let layer = renderer?.displayLayer, let rootView = currentRootView() else { return }
        let landingWidth = Self.collapseTargetWidth
        let landingHeight = landingWidth * 200 / 1300          // 与 1300×200 画布同比例
        // 灵动岛／刘海大致占据顶部安全区，取其中线作为落点中心。
        let islandCenterY = max(rootView.safeAreaInsets.top / 2, landingHeight / 2 + 8)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.bounds = CGRect(x: 0, y: 0, width: landingWidth, height: landingHeight)
        layer.position = CGPoint(x: rootView.bounds.midX, y: islandCenterY)
        CATransaction.commit()
        log("collapse target: \(Int(landingWidth))x\(Int(landingHeight)) @ y=\(Int(islandCenterY))")
    }

    // MARK: - 私有：日志

    private func log(_ message: String) {
        print("[LyricsPiP] \(message)")
    }
}
