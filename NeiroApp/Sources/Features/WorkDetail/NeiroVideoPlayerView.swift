import SwiftUI
import AVFoundation
import AVKit
import Network
import Observation
import UIKit

// MARK: - 方向、缓冲与画面策略

/// 根据视频自然宽高比与变换矩阵判断全屏初始首选方向、缩放手势与倍速锁定状态。
enum NeiroVideoAspectPolicy {
    static func prefersLandscape(naturalSize: CGSize, preferredTransform: CGAffineTransform) -> Bool {
        let transformed = naturalSize.applying(preferredTransform)
        let width = abs(transformed.width)
        let height = abs(transformed.height)
        guard width > 0, height > 0 else { return true }
        return width >= height
    }

    /// 双指捏合缩放阈值判定：`适应` 捏大 `>= 1.12` 切 `铺满`；`铺满` 捏小 `<= 0.88` 回 `适应`。
    static func aspectFillDecision(currentFill: Bool, pinchScale: CGFloat) -> Bool? {
        guard pinchScale.isFinite, pinchScale > 0 else { return nil }
        if !currentFill && pinchScale >= 1.12 { return true }
        if currentFill && pinchScale <= 0.88 { return false }
        return nil
    }
}

/// 锁屏态下的任意焦点双指放大（`1.0x~3.0x`）与边界受控平移状态机。
struct NeiroVideoZoomState: Equatable, Sendable {
    static let minScale: CGFloat = 1.0
    static let maxScale: CGFloat = 3.0
    static let snapResetThreshold: CGFloat = 1.02

    var scale: CGFloat = 1.0
    var offset: CGSize = .zero

    var isZoomed: Bool { scale > Self.snapResetThreshold }

    mutating func reset() {
        scale = Self.minScale
        offset = .zero
    }

    static func clampedOffset(_ raw: CGSize, scale: CGFloat, viewportSize: CGSize) -> CGSize {
        guard scale > Self.minScale, viewportSize.width > 0, viewportSize.height > 0 else {
            return .zero
        }
        let maxX = max(0, (viewportSize.width * scale - viewportSize.width) * 0.5)
        let maxY = max(0, (viewportSize.height * scale - viewportSize.height) * 0.5)
        return CGSize(
            width: min(max(raw.width, -maxX), maxX),
            height: min(max(raw.height, -maxY), maxY)
        )
    }

    mutating func applyPinch(incrementalScale: CGFloat, anchorPoint: CGPoint, viewportSize: CGSize) {
        guard incrementalScale.isFinite, incrementalScale > 0 else { return }
        let prevScale = max(scale, Self.minScale)
        let rawNext = prevScale * incrementalScale
        let clampedNext = min(Self.maxScale, max(Self.minScale, rawNext))
        guard clampedNext > Self.snapResetThreshold else {
            reset()
            return
        }
        guard viewportSize.width > 0, viewportSize.height > 0 else {
            scale = clampedNext
            offset = .zero
            return
        }
        let ratio = clampedNext / prevScale
        let px = anchorPoint.x - viewportSize.width * 0.5
        let py = anchorPoint.y - viewportSize.height * 0.5
        let candidate = CGSize(
            width: px - (px - offset.width) * ratio,
            height: py - (py - offset.height) * ratio
        )
        scale = clampedNext
        offset = Self.clampedOffset(candidate, scale: clampedNext, viewportSize: viewportSize)
    }

    mutating func applyPanDelta(_ delta: CGSize, viewportSize: CGSize) {
        guard isZoomed else { return }
        let candidate = CGSize(width: offset.width + delta.width, height: offset.height + delta.height)
        offset = Self.clampedOffset(candidate, scale: scale, viewportSize: viewportSize)
    }
}

/// 长按 `2.0x` 倍速与上滑锁定的纯状态机：支持按住加速、上滑预备锁定（含回退迟滞）与锁定持续倍速。
enum VideoSpeedBoostState: Equatable, Sendable {
    case inactive
    case holding(armingLock: Bool)
    case locked

    static let armLockThreshold: CGFloat = -42
    static let disarmLockThreshold: CGFloat = -24

    var isActive: Bool { self != .inactive }
    var isHolding: Bool {
        if case .holding = self { return true }
        return false
    }
    var isArmingLock: Bool {
        self == .holding(armingLock: true)
    }
    var isLocked: Bool { self == .locked }

    mutating func beginHold() {
        self = .holding(armingLock: false)
    }

    @discardableResult
    mutating func updateHoldDrag(deltaY: CGFloat) -> Bool {
        guard case .holding(let wasArming) = self else { return false }
        let nextArming = wasArming
            ? deltaY <= Self.disarmLockThreshold
            : deltaY <= Self.armLockThreshold
        guard nextArming != wasArming else { return false }
        self = .holding(armingLock: nextArming)
        return true
    }

    @discardableResult
    mutating func endHold() -> Bool {
        switch self {
        case .holding(let arming):
            self = arming ? .locked : .inactive
            return arming
        case .locked:
            return true
        case .inactive:
            return false
        }
    }

    mutating func unlock() {
        self = .inactive
    }
}

/// 同一目录内可连播的视频分集项（如 Part 1 / Part 2）。
struct NeiroVideoEpisode: Identifiable, Hashable {
    let id: String
    let node: TrackNode
    let sourcePageURL: URL?
    let resolveMedia: (@MainActor () async throws -> ResolvedExternalMedia)?
    let trackingTrack: AudioTrack?

    init(node: TrackNode,
         sourcePageURL: URL? = nil,
         resolveMedia: (@MainActor () async throws -> ResolvedExternalMedia)? = nil,
         trackingTrack: AudioTrack? = nil) {
        self.id = node.id
        self.node = node
        self.sourcePageURL = sourcePageURL
        self.resolveMedia = resolveMedia
        self.trackingTrack = trackingTrack
    }

    static func == (lhs: NeiroVideoEpisode, rhs: NeiroVideoEpisode) -> Bool {
        lhs.id == rhs.id
            && lhs.node == rhs.node
            && lhs.sourcePageURL == rhs.sourcePageURL
            && lhs.trackingTrack == rhs.trackingTrack
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(node)
        hasher.combine(sourcePageURL)
        hasher.combine(trackingTrack)
    }
}

/// 根据当前播放秒数与网络状况管理视频前向缓冲窗口与进度映射，避免 Seek 后读到旧区间。
enum NeiroVideoBufferPolicy: Sendable {
    static let standardSeconds: TimeInterval = 30
    static let cellularSeconds: TimeInterval = 20
    static let lowDataSeconds: TimeInterval = 12

    static func preferredForwardBufferDuration(isConstrained: Bool, isExpensive: Bool) -> TimeInterval {
        if isConstrained { return lowDataSeconds }
        if isExpensive { return cellularSeconds }
        return standardSeconds
    }

    static func preferredForwardBufferDuration(for path: NWPath?) -> TimeInterval {
        guard let path else { return standardSeconds }
        return preferredForwardBufferDuration(isConstrained: path.isConstrained, isExpensive: path.isExpensive)
    }

    static func bufferedProgress(for ranges: [CMTimeRange], currentTime: Double, duration: Double) -> Double {
        guard duration > 0, currentTime.isFinite else { return 0 }
        let valid = ranges.compactMap { range -> (start: Double, end: Double)? in
            let start = range.start.seconds
            let length = range.duration.seconds
            guard start.isFinite, length.isFinite, length > 0 else { return nil }
            return (start, start + length)
        }
        if let covering = valid
            .filter({ $0.start <= currentTime + 0.5 && $0.end > currentTime })
            .max(by: { $0.end < $1.end }) {
            return min(max(0, covering.end / duration), 1)
        }
        if let ahead = valid
            .filter({ $0.end > currentTime })
            .min(by: { $0.start < $1.start }) {
            return min(max(0, ahead.end / duration), 1)
        }
        return 0
    }
}

/// 根据视频轨检查结果判断原生播放器是否无法呈现画面，避免 `hev1` 等不兼容编码一直锁死加载骨架。
enum NeiroVideoTrackSupportPolicy: Sendable {
    static let firstFrameWatchdogNanoseconds: UInt64 = 2_500_000_000

    static func isDisplayUnsupported(
        hasVideoTrack: Bool,
        isPrimaryVideoPlayable: Bool,
        isHLS: Bool = false
    ) -> Bool {
        if !hasVideoTrack {
            // HLS 清单在起播选流前 `asset.load(.tracks)` 常返回空列表，交由首帧超时兜底。
            return !isHLS
        }
        return !isPrimaryVideoPlayable
    }
}

/// 视频定位在途门禁：异步 `AVPlayer.seek` 完成前冻结旧周期时间回写，并在看门狗超时释放后保护目标位置不被未到位的旧读数覆写。
struct NeiroVideoSeekGate: Equatable, Sendable {
    enum CompletionOutcome: Equatable, Sendable {
        case settled
        case abortedLatest
        case ignoredStale
    }

    static let watchdogBudgetNanoseconds: UInt64 = 15_000_000_000
    static let landingTolerance: Double = 5.0
    static let watchdogGraceSeconds: Double = 5.0

    private(set) var revision: UInt64 = 0
    private(set) var pendingRevision: UInt64?
    private(set) var watchdogReleasedRevision: UInt64?
    private(set) var watchdogReleasedAt: Double?
    private(set) var targetTime: Double = 0

    var isSeekInFlight: Bool { pendingRevision != nil }

    mutating func beginSeek(target: Double) -> UInt64 {
        revision &+= 1
        pendingRevision = revision
        watchdogReleasedRevision = nil
        watchdogReleasedAt = nil
        targetTime = max(0, target.isFinite ? target : 0)
        return revision
    }

    mutating func completeSeek(revision completedRevision: UInt64, finished: Bool) -> CompletionOutcome {
        if pendingRevision == completedRevision {
            pendingRevision = nil
            watchdogReleasedRevision = nil
            watchdogReleasedAt = nil
            return finished ? .settled : .abortedLatest
        }
        if finished, watchdogReleasedRevision == completedRevision {
            watchdogReleasedRevision = nil
            watchdogReleasedAt = nil
            return .settled
        }
        return .ignoredStale
    }

    @discardableResult
    mutating func releaseByWatchdog(revision targetRevision: UInt64, hostTime: Double) -> Bool {
        guard pendingRevision == targetRevision else { return false }
        pendingRevision = nil
        watchdogReleasedRevision = targetRevision
        watchdogReleasedAt = hostTime
        return true
    }

    mutating func reset() {
        revision &+= 1
        pendingRevision = nil
        watchdogReleasedRevision = nil
        watchdogReleasedAt = nil
        targetTime = 0
    }

    mutating func resolvedPeriodicTime(_ live: Double, hostTime: Double) -> Double? {
        guard pendingRevision == nil else { return nil }
        guard watchdogReleasedRevision != nil else {
            return (live.isFinite && live >= 0) ? live : nil
        }
        let elapsed = watchdogReleasedAt.map { hostTime - $0 } ?? Double.infinity
        guard live.isFinite, live >= 0 else {
            if elapsed >= Self.watchdogGraceSeconds {
                watchdogReleasedRevision = nil
                watchdogReleasedAt = nil
            }
            return nil
        }
        let landed = abs(live - targetTime) <= Self.landingTolerance
        guard landed || elapsed >= Self.watchdogGraceSeconds else { return nil }
        watchdogReleasedRevision = nil
        watchdogReleasedAt = nil
        return live
    }
}

// MARK: - 无圆球流线进度条（对齐 Neiro 最新音频播放器）

/// 复用 Neiro 音频播放器时间轴视觉语言：胶囊条在静止时 `5pt`、按压拖动时增粗至 `8.5pt`，无圆形滑块。
struct VideoTimelineBar: View {
    let progress: Double
    var bufferedProgress: Double = 0
    var isBuffering: Bool = false
    var isExternallyScrubbing: Bool = false
    var onPrecisionChanged: ((TimelineScrubPrecision) -> Void)? = nil
    var onPreviewProgress: ((Double?) -> Void)? = nil
    let onSeek: (Double) -> Void

    @State private var dragProgress: Double?
    @State private var isScrubbing = false
    @State private var scrubSession = TimelineScrubSession()
    @State private var smoothedProgress: Double = 0

    private let idleTrackHeight: CGFloat = 5
    private let emphasizedTrackHeight: CGFloat = 8.5
    private let tapTolerance: CGFloat = 4
    private let verticalDismissTolerance: CGFloat = 12

    private var currentProgress: Double {
        min(max(0, dragProgress ?? smoothedProgress), 1)
    }

    private var isActiveScrubbing: Bool {
        isScrubbing || isExternallyScrubbing
    }

    private var targetTrackHeight: CGFloat {
        isActiveScrubbing ? emphasizedTrackHeight : idleTrackHeight
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            timelineBody(width: width)
                .frame(width: width, height: 28)
                .contentShape(Rectangle())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in handleDragChanged(value, width: width) }
                        .onEnded { value in handleDragEnded(value, width: width) }
                )
                .animation(.spring(response: 0.2, dampingFraction: 0.8), value: isActiveScrubbing)
                .onAppear {
                    snapSmoothedProgress(to: progress)
                }
                .onChange(of: progress) { _, newValue in
                    let clamped = min(max(0, newValue), 1)
                    if isActiveScrubbing || dragProgress != nil {
                        snapSmoothedProgress(to: clamped)
                    } else if PillProgressTrackGeometry.isSmallContinuousAdvance(from: smoothedProgress, to: clamped, duration: nil) {
                        withAnimation(.linear(duration: 0.48)) {
                            smoothedProgress = clamped
                        }
                    } else {
                        snapSmoothedProgress(to: clamped)
                    }
                }
                .onChange(of: dragProgress) { _, newDrag in
                    guard let newDrag else { return }
                    snapSmoothedProgress(to: newDrag)
                }
                .onDisappear {
                    isScrubbing = false
                    dragProgress = nil
                    scrubSession.reset()
                    onPrecisionChanged?(.normal)
                    onPreviewProgress?(nil)
                }
        }
        .frame(height: 28)
    }

    private func snapSmoothedProgress(to target: Double) {
        let clamped = min(max(0, target), 1)
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            smoothedProgress = clamped
        }
    }

    @ViewBuilder
    private func timelineBody(width: CGFloat) -> some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isBuffering)) { context in
            let cycle = isBuffering
                ? context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.35) / 1.35
                : nil
            VideoTimelineCanvas(
                trackWidth: width,
                trackHeight: targetTrackHeight,
                currentProgress: currentProgress,
                bufferedProgress: bufferedProgress,
                shimmerPhase: cycle
            )
        }
    }

    private func handleDragChanged(_ value: DragGesture.Value, width: CGFloat) {
        guard width > 0 else { return }
        if isScrubbing {
            let result = scrubSession.update(location: value.location, width: width)
            if result.precisionChanged {
                TimelineScrubHaptics.notifyPrecisionChanged()
                onPrecisionChanged?(scrubSession.precision)
            }
            dragProgress = result.ratio
            onPreviewProgress?(result.ratio)
            return
        }
        let horizontal = abs(value.translation.width)
        let vertical = abs(value.translation.height)
        if vertical > verticalDismissTolerance, vertical > horizontal { return }
        if horizontal >= tapTolerance {
            isScrubbing = true
            TimelineScrubHaptics.prepare()
            let initial = min(max(0, Double(value.location.x / width)), 1)
            scrubSession.begin(at: CGPoint(x: value.location.x, y: value.startLocation.y), initialRatio: initial)
            dragProgress = scrubSession.ratio
            onPrecisionChanged?(.normal)
            onPreviewProgress?(scrubSession.ratio)
        }
    }

    private func handleDragEnded(_ value: DragGesture.Value, width: CGFloat) {
        guard width > 0 else { return }
        if isScrubbing {
            let result = scrubSession.update(location: value.location, width: width)
            isScrubbing = false
            dragProgress = nil
            scrubSession.reset()
            onPrecisionChanged?(.normal)
            onPreviewProgress?(nil)
            onSeek(result.ratio)
            return
        }
        let horizontal = abs(value.translation.width)
        let vertical = abs(value.translation.height)
        if vertical > verticalDismissTolerance, vertical > horizontal { return }
        let ratio = min(max(0, Double(value.location.x / width)), 1)
        dragProgress = nil
        onPrecisionChanged?(.normal)
        onPreviewProgress?(nil)
        onSeek(ratio)
    }
}

private struct VideoTimelineCanvas: View, Animatable {
    let trackWidth: CGFloat
    var trackHeight: CGFloat
    var currentProgress: Double
    let bufferedProgress: Double
    let shimmerPhase: Double?

    var animatableData: AnimatablePair<CGFloat, Double> {
        get { AnimatablePair(trackHeight, currentProgress) }
        set {
            trackHeight = newValue.first
            currentProgress = newValue.second
        }
    }

    var body: some View {
        Canvas { ctx, size in
            let midY = size.height / 2
            let progressPx = min(max(currentProgress, 0), 1) * trackWidth
            let bufferedPx = max(progressPx, min(max(bufferedProgress, 0), 1) * trackWidth)
            let railRect = CGRect(x: 0, y: midY - trackHeight / 2, width: max(trackWidth, 0), height: trackHeight)
            let railPath = Path(roundedRect: railRect, cornerRadius: trackHeight / 2)

            if trackWidth > 0 {
                ctx.fill(railPath, with: .color(NeiroTheme.mediaPrimary.opacity(0.24)))
            }
            ctx.drawLayer { layer in
                layer.clip(to: railPath)
                if bufferedPx > progressPx {
                    let bufferedRect = PillProgressTrackGeometry.pillRect(
                        rawWidth: bufferedPx, trackWidth: trackWidth, trackHeight: trackHeight, midY: midY
                    )
                    if !bufferedRect.isEmpty {
                        layer.fill(Path(roundedRect: bufferedRect, cornerRadius: trackHeight / 2),
                                   with: .color(NeiroTheme.bufferNeutral))
                    }
                }
                if let shimmerPhase, trackWidth > 0 {
                    let sweepWidth = max(trackWidth * 0.36, 48)
                    let minX = -sweepWidth
                    let maxX = trackWidth
                    let startX = minX + (maxX - minX) * shimmerPhase
                    let sweepRect = CGRect(x: startX, y: railRect.minY, width: sweepWidth, height: trackHeight)
                    let gradient = Gradient(colors: [
                        .clear,
                        NeiroTheme.mediaPrimary.opacity(0.30),
                        .clear
                    ])
                    layer.fill(
                        Path(sweepRect),
                        with: .linearGradient(
                            gradient,
                            startPoint: CGPoint(x: sweepRect.minX, y: midY),
                            endPoint: CGPoint(x: sweepRect.maxX, y: midY)
                        )
                    )
                }
                if progressPx > 0 {
                    let playedRect = PillProgressTrackGeometry.pillRect(
                        rawWidth: progressPx, trackWidth: trackWidth, trackHeight: trackHeight, midY: midY
                    )
                    if !playedRect.isEmpty {
                        layer.fill(Path(roundedRect: playedRect, cornerRadius: trackHeight / 2),
                                   with: .color(NeiroTheme.mediaPrimary.opacity(0.92)))
                    }
                }
            }
        }
    }
}

// MARK: - 底层视频画布视图（共享 AVPlayerLayer）

private final class NeiroPlayerLayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer {
        // `layerClass` 固定返回 `AVPlayerLayer.self`。
        layer as! AVPlayerLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        playerLayer.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class NeiroSurfaceHostContainerView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        for subview in subviews where subview.frame != bounds {
            subview.frame = bounds
        }
    }
}

private struct NeiroSharedVideoSurfaceView: UIViewRepresentable {
    let model: NeiroVideoPlayerModel
    let hostToken: UUID
    let videoGravity: AVLayerVideoGravity
    var isActiveHost: Bool = true
    var isBackgroundPiPHost: Bool = false
    var onContainerReady: ((UIView) -> Void)? = nil

    func makeUIView(context: Context) -> NeiroSurfaceHostContainerView {
        let container = NeiroSurfaceHostContainerView()
        onContainerReady?(container)
        if isActiveHost {
            model.attachSurface(
                to: container,
                hostToken: hostToken,
                videoGravity: videoGravity,
                isBackgroundPiPHost: isBackgroundPiPHost
            )
        }
        return container
    }

    func updateUIView(_ uiView: NeiroSurfaceHostContainerView, context: Context) {
        onContainerReady?(uiView)
        if isActiveHost {
            model.attachSurface(
                to: uiView,
                hostToken: hostToken,
                videoGravity: videoGravity,
                isBackgroundPiPHost: isBackgroundPiPHost
            )
        } else {
            model.detachSurfaceIfOwned(by: hostToken)
        }
    }
}

// MARK: - 应用级视频画中画协调器

/// 托管离开预览页/全屏页后仍处于画中画悬浮态的视频控制器，实现跨页面与退后台持续播放及一键恢复全屏。
@MainActor
@Observable
final class NeiroVideoPlaybackCoordinator {
    static let shared = NeiroVideoPlaybackCoordinator()

    private(set) var activePiPModel: NeiroVideoPlayerModel?
    var restoredFullscreenModel: NeiroVideoPlayerModel?
    private(set) var activeAudioOnlyHandler: ((_ currentTime: Double, _ episodeIndex: Int) -> Void)?
    @ObservationIgnored private var pendingAudioExpandTask: Task<Void, Never>?

    private init() {}

    func scheduleExpandedAudioPlayer(playerCoordinator: PlayerPresentationCoordinator?, delayMilliseconds: Int = 300) {
        pendingAudioExpandTask?.cancel()
        pendingAudioExpandTask = Task { @MainActor in
            // 等待全屏视频与半屏预览窗完整收起且窗口归位竖屏后，再由底部迷你条平稳拉起音频全屏页。
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            guard !Task.isCancelled else { return }
            playerCoordinator?.expand()
        }
    }

    func retainForBackgroundPiP(
        _ model: NeiroVideoPlayerModel,
        onSwitchToAudioOnly: ((_ currentTime: Double, _ episodeIndex: Int) -> Void)? = nil
    ) {
        guard !model.isTornDown else { return }
        if let existing = activePiPModel, existing !== model {
            existing.tearDown()
        }
        activePiPModel = model
        if let onSwitchToAudioOnly {
            activeAudioOnlyHandler = onSwitchToAudioOnly
        }
    }

    func clearActivePiP(for model: NeiroVideoPlayerModel) {
        if activePiPModel === model {
            activePiPModel = nil
            activeAudioOnlyHandler = nil
        }
        if restoredFullscreenModel === model {
            restoredFullscreenModel = nil
        }
    }

    func stopOtherPiPIfNeeded(starting model: NeiroVideoPlayerModel) {
        pendingAudioExpandTask?.cancel()
        guard let existing = activePiPModel, existing !== model else { return }
        activePiPModel = nil
        activeAudioOnlyHandler = nil
        if restoredFullscreenModel === existing {
            restoredFullscreenModel = nil
        }
        existing.tearDown()
    }

    func stopAllPiP() {
        guard let existing = activePiPModel else {
            restoredFullscreenModel = nil
            activeAudioOnlyHandler = nil
            return
        }
        activePiPModel = nil
        restoredFullscreenModel = nil
        activeAudioOnlyHandler = nil
        existing.tearDown()
    }

    func handleRestoreRequest(for model: NeiroVideoPlayerModel) {
        guard !model.hasVisiblePlayerUI else { return }
        activePiPModel = model
        restoredFullscreenModel = model
    }

    func dismissRestoredFullscreen(for model: NeiroVideoPlayerModel) {
        if restoredFullscreenModel === model {
            restoredFullscreenModel = nil
        }
        if model.isPiPActive && !model.isTornDown {
            retainForBackgroundPiP(model, onSwitchToAudioOnly: activeAudioOnlyHandler)
        } else {
            clearActivePiP(for: model)
            model.tearDown()
        }
    }
}

/// 挂载在根窗口底层的 1pt 隐形画中画层宿主：关闭半屏 Sheet 后保持 `AVPlayerLayer` 在窗口树内存活，防止系统中止画中画。
struct NeiroPersistentVideoPiPHostOverlay: View {
    @State private var coordinator = NeiroVideoPlaybackCoordinator.shared
    @State private var audioPlayer = AudioPlayerService.shared
    @State private var hostToken = UUID()
    @State private var orientationToken = UUID()

    var body: some View {
        ZStack {
            // 将全屏恢复宿主挂载在恒定零尺寸锚点上，避免 hasVisiblePlayerUI 切换移除宿主视图导致 fullScreenCover 反复拉起与关闭闪烁。
            Color.clear
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .onChange(of: audioPlayer.isPlaying) { _, playing in
                    guard playing else { return }
                    coordinator.stopAllPiP()
                }
                .background {
                    NeiroFullscreenItemPresentationBridge(
                        item: $coordinator.restoredFullscreenModel,
                        orientationToken: orientationToken,
                        audioOnlyHandler: coordinator.activeAudioOnlyHandler,
                        onDismissed: { model in
                            InterfaceOrientationController.shared.endFullscreenVideo(token: orientationToken)
                            coordinator.dismissRestoredFullscreen(for: model)
                        }
                    )
                }

            if let model = coordinator.activePiPModel {
                NeiroSharedVideoSurfaceView(
                    model: model,
                    hostToken: hostToken,
                    videoGravity: model.isAspectFill ? .resizeAspectFill : .resizeAspect,
                    isActiveHost: !model.hasVisiblePlayerUI,
                    isBackgroundPiPHost: true
                )
                .frame(width: 1, height: 1)
                .opacity(0.001)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }
}

// MARK: - 视频播放控制器（支持行内半屏、全屏与持久化画中画共享同一 AVPlayer）

@MainActor
@Observable
final class NeiroVideoPlayerModel: NSObject, Identifiable, AVPictureInPictureControllerDelegate {
    nonisolated let id = UUID()

    private(set) var player: AVPlayer?
    private(set) var playbackFailure: VideoPreviewFailure?
    private(set) var isPreparing = false
    private(set) var isBuffering = false
    private(set) var isPlaying = false
    private(set) var wantsToPlay = false
    private(set) var isMuted = false
    private(set) var isAspectFill = false
    private(set) var playbackRate: Float = 1.0
    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    private(set) var bufferedProgress: Double = 0
    private(set) var preferredLandscape: Bool = true
    private(set) var hasRenderedFirstFrame = false
    private(set) var isVideoDisplayUnsupported = false
    private(set) var isDismissingForAudioOnly = false
    private(set) var isPiPActive = false
    private(set) var isPiPSupported = false

    private(set) var currentEpisodeIndex: Int = 0
    let episodes: [NeiroVideoEpisode]
    let isExternalSource: Bool
    let defaultContext: SourceRequestContext

    var currentEpisode: NeiroVideoEpisode {
        episodes.indices.contains(currentEpisodeIndex) ? episodes[currentEpisodeIndex] : episodes[0]
    }

    var hasVisiblePlayerUI: Bool { !visibleHostTokens.isEmpty }
    var isPiPRunningOrRestoring: Bool { !isTornDown && (isPiPActive || isRestoringFromPiP) }

    private var visibleHostTokens: Set<UUID> = []
    @ObservationIgnored private lazy var sharedLayerView = NeiroPlayerLayerUIView()
    @ObservationIgnored private var currentSurfaceHostToken: UUID?
    @ObservationIgnored private var isRestoringFromPiP = false
    @ObservationIgnored private var activePlaylist: HLSPlaylistPlayback?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var timeObserverOwner: AVPlayer?
    @ObservationIgnored private var statusObserver: NSKeyValueObservation?
    @ObservationIgnored private var rateObserver: NSKeyValueObservation?
    @ObservationIgnored private var loadedRangesObserver: NSKeyValueObservation?
    @ObservationIgnored private var readyForDisplayObserver: NSKeyValueObservation?
    @ObservationIgnored private var endFailedObserver: NSObjectProtocol?
    @ObservationIgnored private var endReachedObserver: NSObjectProtocol?
    /// 随控制器生命周期自动停止 NWPathMonitor，避免未显式 tearDown 时残留监听器。
    private final class NetworkPathMonitorLease: @unchecked Sendable {
        let monitor = NWPathMonitor()

        func start(queue: DispatchQueue, onUpdate: @escaping @Sendable (NWPath) -> Void) {
            monitor.pathUpdateHandler = onUpdate
            monitor.start(queue: queue)
        }

        func cancel() {
            monitor.cancel()
        }

        deinit {
            monitor.cancel()
        }
    }

    @ObservationIgnored private var pipController: AVPictureInPictureController?
    @ObservationIgnored private var networkPathMonitor: NetworkPathMonitorLease?
    @ObservationIgnored private var resolvedMediaURL: URL?
    @ObservationIgnored private var trackInspectionTask: Task<Void, Never>?
    @ObservationIgnored private var firstFrameWatchdogTask: Task<Void, Never>?
    @ObservationIgnored private var seekGate = NeiroVideoSeekGate()
    @ObservationIgnored private var seekWatchdogTask: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration: UInt64 = 0
    @ObservationIgnored private var initialSeekSeconds: Double?
    @ObservationIgnored private(set) var isTornDown = false
    @ObservationIgnored private var activeTrackedEpisodeID: String?
    @ObservationIgnored private var activeTrackingTrack: AudioTrack?
    @ObservationIgnored private var isTrackingActivelyPlaying = false
    @ObservationIgnored private var lastTrackingTickUptimeMs: Int64 = 0

    init(episodes: [NeiroVideoEpisode],
         initialIndex: Int = 0,
         initialSeekSeconds: Double? = nil,
         isExternalSource: Bool,
         defaultContext: SourceRequestContext) {
        self.episodes = episodes
        self.currentEpisodeIndex = episodes.indices.contains(initialIndex) ? initialIndex : 0
        self.initialSeekSeconds = initialSeekSeconds
        self.isExternalSource = isExternalSource
        self.defaultContext = defaultContext
        super.init()
    }

    func prepareInitialIfNeeded() async {
        guard player == nil, playbackFailure == nil, !isPreparing else { return }
        await loadEpisode(at: currentEpisodeIndex, seekTo: initialSeekSeconds)
    }

    func retry() {
        let seek = currentTime > 1 ? currentTime : initialSeekSeconds
        playbackFailure = nil
        Task { await loadEpisode(at: currentEpisodeIndex, seekTo: seek) }
    }

    func selectEpisode(at index: Int) {
        guard episodes.indices.contains(index), index != currentEpisodeIndex else { return }
        initialSeekSeconds = nil
        Task { await loadEpisode(at: index, seekTo: nil) }
    }

    func loadEpisode(at index: Int, seekTo: Double?) async {
        guard episodes.indices.contains(index), !isTornDown else { return }
        loadGeneration &+= 1
        let expectedGen = loadGeneration
        currentEpisodeIndex = index
        isPreparing = true
        isBuffering = false
        hasRenderedFirstFrame = false
        isVideoDisplayUnsupported = false
        playbackFailure = nil
        currentTime = max(0, seekTo ?? 0)
        duration = max(0, episodes[index].node.duration ?? 0)
        bufferedProgress = 0
        NeiroVideoPlaybackCoordinator.shared.stopOtherPiPIfNeeded(starting: self)
        teardownActivePlayer()

        defer {
            if loadGeneration == expectedGen { isPreparing = false }
        }

        let episode = episodes[index]
        do {
            let resolvedURL: URL
            let context: SourceRequestContext
            if let resolver = episode.resolveMedia {
                let media = try await resolver()
                guard !Task.isCancelled, !isTornDown, loadGeneration == expectedGen else { return }
                guard media.url.scheme?.lowercased() == "https", media.url.host?.isEmpty == false else {
                    throw ExternalSourceError.unsupportedMedia
                }
                resolvedURL = media.url
                context = SourceRequestContext(userAgent: media.userAgent, referer: nil,
                                               additionalHeaders: media.headers)
            } else if let direct = Self.mediaURL(for: episode.node) {
                resolvedURL = direct
                context = defaultContext
            } else {
                throw ExternalSourceError.mediaNotFound
            }

            let isHLS = episode.node.fileExtension == "m3u8" || resolvedURL.pathExtension.lowercased() == "m3u8"
            let playlist: HLSPlaylistPlayback?
            if isExternalSource && isHLS {
                playlist = try await HLSPlaylistPlayback.prepare(url: resolvedURL, context: context)
            } else {
                playlist = nil
            }
            guard !Task.isCancelled, !isTornDown, loadGeneration == expectedGen else {
                playlist?.stop()
                return
            }

            var request = URLRequest(url: resolvedURL)
            context.apply(to: &request)
            let asset = AVURLAsset(url: playlist?.url ?? resolvedURL, options: [
                AVURLAssetHTTPUserAgentKey: request.value(forHTTPHeaderField: "User-Agent") ?? context.userAgent,
                "AVURLAssetHTTPHeaderFieldsKey": request.allHTTPHeaderFields ?? [:]
            ])
            let item = AVPlayerItem(asset: asset)
            ensureNetworkPathMonitorStarted()
            item.preferredForwardBufferDuration = NeiroVideoBufferPolicy.preferredForwardBufferDuration(
                for: networkPathMonitor?.monitor.currentPath
            )
            let newPlayer = AVPlayer(playerItem: item)
            newPlayer.automaticallyWaitsToMinimizeStalling = true
            newPlayer.isMuted = isMuted
            newPlayer.defaultRate = playbackRate

            activePlaylist = playlist
            resolvedMediaURL = resolvedURL
            player = newPlayer
            sharedLayerView.playerLayer.player = newPlayer
            setupPiPController(for: sharedLayerView.playerLayer)
            installObservers(player: newPlayer, item: item, isHLS: isHLS, expectedGen: expectedGen)
            inspectVideoTracks(asset: asset, isHLS: isHLS, expectedGen: expectedGen)

            AudioPlayerService.shared.pause()
            Self.activateAudioSessionIfNeeded(isMuted: isMuted)
            if let seekTo, seekTo > 0.5 {
                let clamped = duration > 0 ? min(max(0, seekTo), duration) : max(0, seekTo)
                let seekRevision = beginSeekGate(target: clamped, expectedGen: expectedGen, player: newPlayer)
                let cm = CMTime(seconds: clamped, preferredTimescale: 600)
                let finished = await newPlayer.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
                if loadGeneration == expectedGen, self.player === newPlayer {
                    finishSeekGate(revision: seekRevision, finished: finished, player: newPlayer, autoResumeOnSettle: false)
                }
                guard !Task.isCancelled, !isTornDown, loadGeneration == expectedGen else { return }
            }
            if isVideoDisplayUnsupported {
                pause()
            } else {
                wantsToPlay = true
                isPlaying = true
                newPlayer.defaultRate = playbackRate
                newPlayer.play()
            }
        } catch {
            guard !Task.isCancelled, !isTornDown, loadGeneration == expectedGen else { return }
            wantsToPlay = false
            playbackFailure = VideoPreviewFailure(
                error: error,
                isExternalHLS: isExternalSource && episode.node.fileExtension == "m3u8"
            )
        }
    }

    func play() {
        guard let player, !isVideoDisplayUnsupported else { return }
        AudioPlayerService.shared.pause()
        Self.activateAudioSessionIfNeeded(isMuted: isMuted)
        wantsToPlay = true
        isPlaying = true
        player.defaultRate = playbackRate
        if duration > 0 && currentTime >= duration - 0.3 {
            player.pause()
            performSeek(on: player, to: 0, tolerance: .zero, autoResumeOnSettle: true)
            return
        }
        player.play()
    }

    func togglePlayPause() {
        guard let player else { return }
        if wantsToPlay && player.timeControlStatus != .paused {
            pause()
        } else {
            play()
        }
    }

    func pause() {
        wantsToPlay = false
        player?.pause()
        isPlaying = false
        isBuffering = false
    }

    /// 画面无法原生解码（如 `hev1`）时暂停视频音频，交由用户选择「只听音频」或外部下载打开。
    func markVideoDisplayUnsupported() {
        guard !isTornDown, !hasRenderedFirstFrame else { return }
        cancelFirstFrameWatchdog()
        guard !isVideoDisplayUnsupported else { return }
        isVideoDisplayUnsupported = true
        pause()
    }

    var unsupportedFallbackActionURL: URL? {
        let baseURL = SelfHostedServerStore.shared.activeServer?.baseURL
        let candidates = [
            currentEpisode.node.mediaDownloadUrl.flatMap { SelfHostedServerStore.resolveURLString($0, against: baseURL) },
            resolvedMediaURL,
            currentEpisode.node.mediaStreamUrl.flatMap { SelfHostedServerStore.resolveURLString($0, against: baseURL) },
        ]
        for case let candidate? in candidates {
            let isHLS = currentEpisode.node.fileExtension == "m3u8"
                || candidate.pathExtension.lowercased() == "m3u8"
            if !isHLS {
                return candidate
            }
        }
        return currentEpisode.sourcePageURL
    }

    private func cancelFirstFrameWatchdog() {
        firstFrameWatchdogTask?.cancel()
        firstFrameWatchdogTask = nil
    }

    private func scheduleFirstFrameWatchdog(expectedGen: UInt64, player targetPlayer: AVPlayer) {
        guard firstFrameWatchdogTask == nil,
              !hasRenderedFirstFrame,
              !isVideoDisplayUnsupported,
              playbackFailure == nil else { return }
        firstFrameWatchdogTask = Task { @MainActor [weak self, weak targetPlayer] in
            try? await Task.sleep(nanoseconds: NeiroVideoTrackSupportPolicy.firstFrameWatchdogNanoseconds)
            guard !Task.isCancelled, let self, let targetPlayer,
                  self.loadGeneration == expectedGen,
                  self.player === targetPlayer,
                  !self.hasRenderedFirstFrame,
                  self.playbackFailure == nil,
                  targetPlayer.timeControlStatus == .playing else { return }
            self.markVideoDisplayUnsupported()
        }
    }

    func prepareForAudioOnlyDismissal() {
        isDismissingForAudioOnly = true
        finishActiveVideoTracking(completed: false)
        pause()
    }

    func seek(by delta: Double) {
        guard delta.isFinite else { return }
        let upper = duration > 0 ? duration : Double.greatestFiniteMagnitude
        let target = min(max(0, currentTime + delta), upper)
        seek(to: target)
    }

    func seek(to seconds: Double) {
        guard let player, seconds.isFinite else { return }
        performSeek(
            on: player,
            to: seconds,
            tolerance: CMTime(seconds: 0.15, preferredTimescale: 600),
            autoResumeOnSettle: true
        )
    }

    private func performSeek(
        on targetPlayer: AVPlayer,
        to seconds: Double,
        tolerance: CMTime,
        autoResumeOnSettle: Bool
    ) {
        let expectedGen = loadGeneration
        let clamped = duration > 0 ? min(max(0, seconds), duration) : max(0, seconds)
        let seekRevision = beginSeekGate(target: clamped, expectedGen: expectedGen, player: targetPlayer)
        let cm = CMTime(seconds: clamped, preferredTimescale: 600)
        targetPlayer.seek(to: cm, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self, weak targetPlayer] finished in
            Task { @MainActor [weak self, weak targetPlayer] in
                guard let self, let targetPlayer,
                      self.loadGeneration == expectedGen,
                      self.player === targetPlayer else { return }
                self.finishSeekGate(
                    revision: seekRevision,
                    finished: finished,
                    player: targetPlayer,
                    autoResumeOnSettle: autoResumeOnSettle
                )
            }
        }
    }

    @discardableResult
    func beginSeekGate(
        target seconds: Double,
        expectedGen: UInt64? = nil,
        player targetPlayer: AVPlayer? = nil
    ) -> UInt64 {
        let clamped = duration > 0 ? min(max(0, seconds), duration) : max(0, seconds)
        let seekRevision = seekGate.beginSeek(target: clamped)
        currentTime = clamped
        if let ranges = (targetPlayer ?? player)?.currentItem?.loadedTimeRanges.map(\.timeRangeValue) {
            bufferedProgress = NeiroVideoBufferPolicy.bufferedProgress(
                for: ranges,
                currentTime: clamped,
                duration: duration
            )
        }
        if let targetPlayer {
            scheduleSeekWatchdog(
                revision: seekRevision,
                expectedGen: expectedGen ?? loadGeneration,
                player: targetPlayer
            )
        } else {
            cancelSeekWatchdog()
        }
        return seekRevision
    }

    func finishSeekGate(
        revision completedRevision: UInt64,
        finished: Bool,
        player targetPlayer: AVPlayer? = nil,
        autoResumeOnSettle: Bool = true
    ) {
        let outcome = seekGate.completeSeek(revision: completedRevision, finished: finished)
        switch outcome {
        case .ignoredStale:
            return
        case .abortedLatest:
            cancelSeekWatchdog()
            let active = targetPlayer ?? player
            if let actual = active?.currentTime().seconds, actual.isFinite, actual >= 0 {
                currentTime = actual
            }
            if let active {
                isPlaying = active.timeControlStatus != .paused
                isBuffering = active.timeControlStatus == .waitingToPlayAtSpecifiedRate
                if active.timeControlStatus == .paused, active.rate == 0 {
                    wantsToPlay = false
                }
            }
        case .settled:
            cancelSeekWatchdog()
            if autoResumeOnSettle, wantsToPlay,
               let active = targetPlayer ?? player,
               active.timeControlStatus == .paused {
                active.defaultRate = playbackRate
                active.play()
            }
        }
    }

    func handlePeriodicTime(
        _ secs: Double,
        hostTime: Double = CMClockGetTime(CMClockGetHostTimeClock()).seconds
    ) {
        guard let resolved = seekGate.resolvedPeriodicTime(secs, hostTime: hostTime) else { return }
        currentTime = resolved
        if let itemDur = player?.currentItem?.duration.seconds,
           itemDur.isFinite && itemDur > 0 {
            duration = itemDur
        }
        if isTrackingActivelyPlaying, let track = activeTrackingTrack {
            let nowMs = Self.monotonicUptimeMs()
            if nowMs - lastTrackingTickUptimeMs >= 15_000 {
                lastTrackingTickUptimeMs = nowMs
                AudioPlayerService.shared.tickDirectVideoPersistence(
                    for: track,
                    position: resolved,
                    duration: duration
                )
            }
        }
    }

    private func cancelSeekWatchdog() {
        seekWatchdogTask?.cancel()
        seekWatchdogTask = nil
    }

    private func scheduleSeekWatchdog(revision targetRevision: UInt64, expectedGen: UInt64, player targetPlayer: AVPlayer) {
        seekWatchdogTask?.cancel()
        seekWatchdogTask = Task { @MainActor [weak self, weak targetPlayer] in
            try? await Task.sleep(nanoseconds: NeiroVideoSeekGate.watchdogBudgetNanoseconds)
            guard !Task.isCancelled, let self, let targetPlayer,
                  self.loadGeneration == expectedGen,
                  self.player === targetPlayer else { return }
            let hostNow = CMClockGetTime(CMClockGetHostTimeClock()).seconds
            guard self.seekGate.releaseByWatchdog(revision: targetRevision, hostTime: hostNow) else { return }
            self.seekWatchdogTask = nil
            if self.wantsToPlay && targetPlayer.timeControlStatus == .paused {
                targetPlayer.defaultRate = self.playbackRate
                targetPlayer.play()
            }
        }
    }

    func setPlaybackRate(_ rate: Float, temporaryBoost: Bool = false) {
        if !temporaryBoost {
            playbackRate = rate
            player?.defaultRate = rate
        }
        guard let player, wantsToPlay else { return }
        player.rate = rate
    }

    func toggleMute() {
        isMuted.toggle()
        player?.isMuted = isMuted
        if !isMuted {
            Self.activateAudioSessionIfNeeded(isMuted: false)
        }
    }

    func toggleAspectFill() {
        isAspectFill.toggle()
        syncPlayerLayerGravity()
    }

    func setAspectFill(_ fill: Bool) {
        isAspectFill = fill
        syncPlayerLayerGravity()
    }

    private func syncPlayerLayerGravity() {
        let targetGravity: AVLayerVideoGravity = isAspectFill ? .resizeAspectFill : .resizeAspect
        if sharedLayerView.playerLayer.videoGravity != targetGravity {
            sharedLayerView.playerLayer.videoGravity = targetGravity
        }
    }

    func registerVisibleHost(_ token: UUID) {
        visibleHostTokens.insert(token)
    }

    func unregisterVisibleHost(_ token: UUID) {
        visibleHostTokens.remove(token)
    }

    func attachSurface(
        to container: UIView,
        hostToken: UUID,
        videoGravity: AVLayerVideoGravity,
        isBackgroundPiPHost: Bool = false
    ) {
        if isBackgroundPiPHost && hasVisiblePlayerUI {
            return
        }
        if sharedLayerView.superview !== container {
            sharedLayerView.removeFromSuperview()
            sharedLayerView.frame = container.bounds
            sharedLayerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(sharedLayerView)
            sharedLayerView.layoutIfNeeded()
        }
        if sharedLayerView.playerLayer.player !== player {
            sharedLayerView.playerLayer.player = player
        }
        if sharedLayerView.playerLayer.videoGravity != videoGravity {
            sharedLayerView.playerLayer.videoGravity = videoGravity
        }
        currentSurfaceHostToken = hostToken
        setupPiPController(for: sharedLayerView.playerLayer)
    }

    func detachSurfaceIfOwned(by hostToken: UUID) {
        guard currentSurfaceHostToken == hostToken else { return }
        currentSurfaceHostToken = nil
    }

    private func setupPiPController(for layer: AVPlayerLayer) {
        let supported = AVPictureInPictureController.isPictureInPictureSupported()
        if isPiPSupported != supported {
            isPiPSupported = supported
        }
        guard supported else { return }
        if pipController?.playerLayer === layer { return }
        pipController?.delegate = nil
        let controller = AVPictureInPictureController(playerLayer: layer)
        controller?.delegate = self
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        pipController = controller
    }

    func togglePiP() {
        guard let pipController, AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if pipController.isPictureInPictureActive {
            pipController.stopPictureInPicture()
        } else {
            pipController.startPictureInPicture()
        }
    }

    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        loadGeneration &+= 1
        if pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        }
        pipController?.delegate = nil
        pipController = nil
        networkPathMonitor?.cancel()
        networkPathMonitor = nil
        isPiPActive = false
        isRestoringFromPiP = false
        visibleHostTokens.removeAll()
        sharedLayerView.removeFromSuperview()
        sharedLayerView.playerLayer.player = nil
        NeiroVideoPlaybackCoordinator.shared.clearActivePiP(for: self)
        teardownActivePlayer()
    }

    // MARK: - AVPictureInPictureControllerDelegate

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor in
            self.isPiPActive = true
            NeiroVideoPlaybackCoordinator.shared.retainForBackgroundPiP(self)
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        MainActor.assumeIsolated {
            self.isRestoringFromPiP = true
            NeiroVideoPlaybackCoordinator.shared.handleRestoreRequest(for: self)
        }
        completionHandler(true)
    }

    func handlePiPDidStop() {
        isPiPActive = false
        isRestoringFromPiP = false
        let coordinator = NeiroVideoPlaybackCoordinator.shared
        guard coordinator.restoredFullscreenModel !== self else { return }
        coordinator.clearActivePiP(for: self)
        if !hasVisiblePlayerUI {
            tearDown()
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor in
            self.handlePiPDidStop()
        }
    }

    // MARK: - 内部监听

    private func installObservers(player: AVPlayer, item: AVPlayerItem, isHLS: Bool, expectedGen: UInt64) {
        let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let secs = time.seconds
            MainActor.assumeIsolated {
                guard let self, self.loadGeneration == expectedGen else { return }
                self.handlePeriodicTime(secs)
            }
        }
        timeObserverOwner = player

        statusObserver = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            let status = observed.status
            let secs = observed.duration.seconds
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == expectedGen else { return }
                switch status {
                case .readyToPlay:
                    if secs.isFinite && secs > 0 {
                        self.duration = secs
                    }
                case .failed:
                    let currentItem = self.player?.currentItem
                    self.wantsToPlay = false
                    self.player?.pause()
                    self.isPlaying = false
                    self.isBuffering = false
                    self.activePlaylist?.stop()
                    self.playbackFailure = VideoPreviewFailure(
                        error: currentItem?.error,
                        isExternalHLS: self.isExternalSource && isHLS,
                        comments: currentItem?.errorLog()?.events.map(\.errorComment) ?? []
                    )
                default:
                    break
                }
            }
        }

        rateObserver = player.observe(\.timeControlStatus, options: [.initial, .new, .old]) { [weak self] observed, change in
            let oldStatus = change.oldValue
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == expectedGen, self.player === observed else { return }
                let status = observed.timeControlStatus
                self.isPlaying = status != .paused
                self.isBuffering = status == .waitingToPlayAtSpecifiedRate
                // 仅在真正起播音频且仍无首帧时才启动超时兜底，避免弱网缓冲期间误报编码不支持。
                if status == .playing, !self.hasRenderedFirstFrame, !self.isVideoDisplayUnsupported, self.playbackFailure == nil {
                    self.scheduleFirstFrameWatchdog(expectedGen: expectedGen, player: observed)
                } else {
                    self.cancelFirstFrameWatchdog()
                }
                // 仅在播放过程中被系统（如断开耳机、来电打断）意外暂停时同步清除播放意图，定位缓冲途中不误清。
                if status == .paused, let oldStatus, oldStatus != .paused, observed.rate == 0,
                   self.wantsToPlay, !self.seekGate.isSeekInFlight {
                    self.wantsToPlay = false
                }
                self.syncVideoPlaybackTracking(for: status)
            }
        }

        loadedRangesObserver = item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] observed, _ in
            let ranges = observed.loadedTimeRanges.map(\.timeRangeValue)
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == expectedGen else { return }
                self.bufferedProgress = NeiroVideoBufferPolicy.bufferedProgress(
                    for: ranges,
                    currentTime: self.currentTime,
                    duration: self.duration
                )
            }
        }

        readyForDisplayObserver = sharedLayerView.playerLayer.observe(
            \.isReadyForDisplay,
            options: [.initial, .new]
        ) { [weak self] layer, _ in
            let ready = layer.isReadyForDisplay
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == expectedGen else { return }
                if ready {
                    self.hasRenderedFirstFrame = true
                    self.isVideoDisplayUnsupported = false
                    self.cancelFirstFrameWatchdog()
                }
            }
        }

        endFailedObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self, self.loadGeneration == expectedGen else { return }
                let err = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                let currentItem = self.player?.currentItem
                let comments = currentItem?.errorLog()?.events.map(\.errorComment) ?? []
                self.wantsToPlay = false
                self.player?.pause()
                self.isPlaying = false
                self.isBuffering = false
                self.activePlaylist?.stop()
                self.playbackFailure = VideoPreviewFailure(
                    error: err ?? currentItem?.error,
                    isExternalHLS: self.isExternalSource && isHLS,
                    comments: comments
                )
            }
        }

        endReachedObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.loadGeneration == expectedGen, !self.seekGate.isSeekInFlight else { return }
                self.finishActiveVideoTracking(completed: true)
                self.wantsToPlay = false
                self.isPlaying = false
                self.isBuffering = false
            }
        }
    }

    private func inspectVideoTracks(asset: AVURLAsset, isHLS: Bool, expectedGen: UInt64) {
        trackInspectionTask?.cancel()
        trackInspectionTask = Task { @MainActor [weak self] in
            guard let tracks = try? await asset.load(.tracks),
                  !Task.isCancelled,
                  let self,
                  self.loadGeneration == expectedGen else { return }
            let videoTrack = tracks.first(where: { $0.mediaType == .video })
            guard let videoTrack else {
                if NeiroVideoTrackSupportPolicy.isDisplayUnsupported(
                    hasVideoTrack: false,
                    isPrimaryVideoPlayable: false,
                    isHLS: isHLS
                ) {
                    self.markVideoDisplayUnsupported()
                }
                return
            }
            let natural = (try? await videoTrack.load(.naturalSize)) ?? .zero
            let transform = (try? await videoTrack.load(.preferredTransform)) ?? .identity
            let landscape = NeiroVideoAspectPolicy.prefersLandscape(naturalSize: natural, preferredTransform: transform)
            let playable = (try? await videoTrack.load(.isPlayable)) ?? true
            guard !Task.isCancelled, self.loadGeneration == expectedGen else { return }
            self.preferredLandscape = landscape
            if NeiroVideoTrackSupportPolicy.isDisplayUnsupported(
                hasVideoTrack: true,
                isPrimaryVideoPlayable: playable,
                isHLS: isHLS
            ) {
                self.markVideoDisplayUnsupported()
            }
        }
    }

    private func ensureNetworkPathMonitorStarted() {
        guard networkPathMonitor == nil else { return }
        let lease = NetworkPathMonitorLease()
        let queue = DispatchQueue(label: "com.neiro.video-buffer-path", qos: .utility)
        lease.start(queue: queue) { [weak self] path in
            let targetDuration = NeiroVideoBufferPolicy.preferredForwardBufferDuration(for: path)
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                self.player?.currentItem?.preferredForwardBufferDuration = targetDuration
            }
        }
        networkPathMonitor = lease
    }

    private static func monotonicUptimeMs() -> Int64 {
        Int64((ProcessInfo.processInfo.systemUptime * 1000.0).rounded())
    }

    private func syncVideoPlaybackTracking(for status: AVPlayer.TimeControlStatus) {
        if status == .playing {
            guard !isDismissingForAudioOnly, let track = currentEpisode.trackingTrack else { return }
            let nowMs = Self.monotonicUptimeMs()
            if activeTrackedEpisodeID != currentEpisode.id || activeTrackingTrack == nil {
                finishActiveVideoTracking(completed: false)
                activeTrackedEpisodeID = currentEpisode.id
                activeTrackingTrack = track
                isTrackingActivelyPlaying = true
                lastTrackingTickUptimeMs = nowMs
                AudioPlayerService.shared.beginDirectVideoPersistence(
                    for: track,
                    position: currentTime,
                    duration: duration
                )
            } else if !isTrackingActivelyPlaying {
                isTrackingActivelyPlaying = true
                lastTrackingTickUptimeMs = nowMs
                AudioPlayerService.shared.resumeDirectVideoPersistence(
                    for: track,
                    position: currentTime,
                    duration: duration
                )
            }
        } else if isTrackingActivelyPlaying, let track = activeTrackingTrack {
            isTrackingActivelyPlaying = false
            AudioPlayerService.shared.pauseDirectVideoPersistence(
                for: track,
                wasPlaying: true,
                position: currentTime,
                duration: duration
            )
        }
    }

    private func finishActiveVideoTracking(completed: Bool) {
        guard let track = activeTrackingTrack else {
            activeTrackedEpisodeID = nil
            isTrackingActivelyPlaying = false
            lastTrackingTickUptimeMs = 0
            return
        }
        let wasPlaying = isTrackingActivelyPlaying
        activeTrackedEpisodeID = nil
        activeTrackingTrack = nil
        isTrackingActivelyPlaying = false
        lastTrackingTickUptimeMs = 0
        AudioPlayerService.shared.endDirectVideoPersistence(
            for: track,
            wasPlaying: wasPlaying,
            completed: completed,
            position: currentTime,
            duration: duration
        )
    }

    private func teardownActivePlayer() {
        finishActiveVideoTracking(completed: false)
        trackInspectionTask?.cancel()
        trackInspectionTask = nil
        cancelFirstFrameWatchdog()
        cancelSeekWatchdog()
        seekGate.reset()
        resolvedMediaURL = nil
        isVideoDisplayUnsupported = false
        sharedLayerView.playerLayer.player = nil
        if let observer = timeObserver, let owner = timeObserverOwner {
            owner.removeTimeObserver(observer)
        }
        timeObserver = nil
        timeObserverOwner = nil
        statusObserver?.invalidate()
        statusObserver = nil
        rateObserver?.invalidate()
        rateObserver = nil
        loadedRangesObserver?.invalidate()
        loadedRangesObserver = nil
        readyForDisplayObserver?.invalidate()
        readyForDisplayObserver = nil
        if let obs = endFailedObserver { NotificationCenter.default.removeObserver(obs) }
        endFailedObserver = nil
        if let obs = endReachedObserver { NotificationCenter.default.removeObserver(obs) }
        endReachedObserver = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        wantsToPlay = false
        isPlaying = false
        isBuffering = false
        activePlaylist?.stop()
        activePlaylist = nil
    }

    private static func activateAudioSessionIfNeeded(isMuted: Bool) {
        guard !isMuted else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true)
    }

    private static func mediaURL(for node: TrackNode) -> URL? {
        let baseURL = SelfHostedServerStore.shared.activeServer?.baseURL
        if let stream = node.mediaStreamUrl,
           let url = SelfHostedServerStore.resolveURLString(stream, against: baseURL) {
            return url
        }
        if let download = node.mediaDownloadUrl,
           let url = SelfHostedServerStore.resolveURLString(download, against: baseURL) {
            return url
        }
        return nil
    }
}

// MARK: - 嵌入式视频预览（半屏 Sheet 内部 + 一键全屏/只听音频）

struct NeiroVideoPreviewPlayer: View {
    @Bindable var model: NeiroVideoPlayerModel
    let onRetry: (() -> Void)?
    let onSwitchToAudioOnly: ((_ currentTime: Double, _ episodeIndex: Int) -> Void)?

    @State private var isFullscreenPresented = false
    @State private var showInlineControls = true
    @State private var isSpeedMenuPresented = false
    @State private var autoHideTask: Task<Void, Never>?
    @State private var scrubbingRatio: Double?
    @State private var scrubbingPrecision: TimelineScrubPrecision = .normal
    @State private var orientationToken = UUID()
    @State private var surfaceHostToken = UUID()
    @State private var inlineContainerBox = NeiroWeakViewBox()

    private var displayedTime: Double {
        if let ratio = scrubbingRatio, model.duration > 0 {
            return ratio * model.duration
        }
        return model.currentTime
    }

    private var progressRatio: Double {
        guard model.duration > 0 else { return 0 }
        return min(max(0, displayedTime / model.duration), 1)
    }

    var body: some View {
        ZStack {
            if model.isTornDown || model.isDismissingForAudioOnly {
                Color.black
            } else if let failure = model.playbackFailure {
                FilePreviewErrorView(
                    title: "视频无法播放",
                    message: LocalizedStringKey(failure.message),
                    onRetry: {
                        if let onRetry { onRetry() } else { model.retry() }
                    },
                    secondaryLinkTitle: model.currentEpisode.sourcePageURL == nil ? nil : "在源站查看",
                    secondaryLinkURL: model.currentEpisode.sourcePageURL,
                    diagnostics: failure.diagnostics
                )
            } else if model.isVideoDisplayUnsupported {
                NeiroVideoUnsupportedCard(
                    model: model,
                    onSwitchToAudioOnly: onSwitchToAudioOnly.map { callback in
                        {
                            let secs = model.currentTime
                            let idx = model.currentEpisodeIndex
                            model.prepareForAudioOnlyDismissal()
                            NeiroVideoPlaybackCoordinator.shared.stopAllPiP()
                            callback(secs, idx)
                        }
                    }
                )
                .accessibilityIdentifier("video-codec-unsupported")
            } else if let player = model.player {
                inlineViewport(player: player)
            } else if model.isPreparing {
                FilePreviewSkeleton(kind: .video)
            } else {
                FilePreviewErrorView(title: "视频无法播放", message: "视频地址不可用", onRetry: nil)
            }
        }
        .task {
            await model.prepareInitialIfNeeded()
        }
        .onAppear {
            model.registerVisibleHost(surfaceHostToken)
            scheduleInlineAutoHide()
        }
        .onChange(of: isFullscreenPresented) { _, presented in
            if presented {
                model.unregisterVisibleHost(surfaceHostToken)
            } else {
                model.registerVisibleHost(surfaceHostToken)
            }
        }
        .onChange(of: model.isPlaying) { _, playing in
            if playing {
                scheduleInlineAutoHide()
            } else {
                autoHideTask?.cancel()
            }
        }
        .onDisappear {
            autoHideTask?.cancel()
            if !isFullscreenPresented {
                model.unregisterVisibleHost(surfaceHostToken)
                InterfaceOrientationController.shared.endFullscreenVideo(token: orientationToken)
                if model.isPiPRunningOrRestoring {
                    NeiroVideoPlaybackCoordinator.shared.retainForBackgroundPiP(
                        model,
                        onSwitchToAudioOnly: onSwitchToAudioOnly
                    )
                } else {
                    model.tearDown()
                }
            }
        }
        .background {
            NeiroFullscreenVideoPresentationBridge(
                isPresented: $isFullscreenPresented,
                model: model,
                orientationToken: orientationToken,
                sourceContainerProvider: { [inlineContainerBox] in inlineContainerBox.view },
                sourceCornerRadius: 12,
                onSwitchToAudioOnly: onSwitchToAudioOnly.map { callback in
                    { time, index in
                        model.prepareForAudioOnlyDismissal()
                        NeiroVideoPlaybackCoordinator.shared.stopAllPiP()
                        InterfaceOrientationController.shared.endFullscreenVideo(token: orientationToken)
                        callback(time, index)
                    }
                }
            )
        }
    }

    private func inlineViewport(player: AVPlayer) -> some View {
        ZStack {
            NeiroSharedVideoSurfaceView(
                model: model,
                hostToken: surfaceHostToken,
                videoGravity: model.isAspectFill ? .resizeAspectFill : .resizeAspect,
                isActiveHost: !isFullscreenPresented,
                onContainerReady: { [inlineContainerBox] container in
                    if inlineContainerBox.view !== container {
                        inlineContainerBox.view = container
                    }
                }
            )
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.18)) { showInlineControls.toggle() }
                if showInlineControls { scheduleInlineAutoHide() }
            }

            if !model.hasRenderedFirstFrame {
                NeiroSkeletonBlock(cornerRadius: 12)
                    .allowsHitTesting(false)
            }

            if scrubbingRatio != nil && scrubbingPrecision != .normal {
                VideoPrecisionBadge(precision: scrubbingPrecision)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, 12)
                    .allowsHitTesting(false)
            }

            if showInlineControls {
                inlineControlsOverlay
                    .transition(.opacity)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(10)
    }

    private var inlineControlsOverlay: some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.55), location: 0.0),
                    .init(color: .black.opacity(0.04), location: 0.32),
                    .init(color: .black.opacity(0.06), location: 0.65),
                    .init(color: .black.opacity(0.72), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                HStack(spacing: 14) {
                    if let onSwitchToAudioOnly {
                        Button {
                            let secs = model.currentTime
                            let idx = model.currentEpisodeIndex
                            model.prepareForAudioOnlyDismissal()
                            NeiroVideoPlaybackCoordinator.shared.stopAllPiP()
                            onSwitchToAudioOnly(secs, idx)
                        } label: {
                            Image(systemName: "headphones")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(NeiroTheme.mediaPrimary)
                                .frame(width: 34, height: 34)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("只听音频")
                    }

                    Spacer()

                    Button {
                        model.toggleMute()
                        scheduleInlineAutoHide()
                    } label: {
                        Image(systemName: model.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(NeiroTheme.mediaPrimary)
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(model.isMuted ? "取消静音" : "静音")

                    Button {
                        enterFullscreen()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(NeiroTheme.mediaPrimary)
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("全屏播放")
                }
                .padding(.horizontal, 10)
                .padding(.top, 8)

                Spacer()

                HStack(spacing: 32) {
                    bareIconButton("gobackward.10", size: 22, touch: 40, label: "快退 10 秒") {
                        model.seek(by: -10)
                        scheduleInlineAutoHide()
                    }
                    bareIconButton(model.isPlaying ? "pause.fill" : "play.fill", size: 30, touch: 46,
                                   label: model.isPlaying ? "暂停" : "播放") {
                        model.togglePlayPause()
                        scheduleInlineAutoHide()
                    }
                    bareIconButton("goforward.10", size: 22, touch: 40, label: "快进 10 秒") {
                        model.seek(by: 10)
                        scheduleInlineAutoHide()
                    }
                }

                Spacer()

                HStack(spacing: 8) {
                    Text(VideoTimeFormatting.string(for: displayedTime))
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(NeiroTheme.mediaSecondary)

                    VideoTimelineBar(
                        progress: progressRatio,
                        bufferedProgress: model.bufferedProgress,
                        isBuffering: model.isBuffering,
                        onPrecisionChanged: { scrubbingPrecision = $0 },
                        onPreviewProgress: { ratio in
                            scrubbingRatio = ratio
                            if ratio != nil { autoHideTask?.cancel() } else { scheduleInlineAutoHide() }
                        },
                        onSeek: { ratio in
                            if model.duration > 0 { model.seek(to: ratio * model.duration) }
                            scheduleInlineAutoHide()
                        }
                    )

                    Text("-" + VideoTimeFormatting.string(for: max(0, model.duration - displayedTime)))
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(NeiroTheme.mediaSecondary)

                    NeiroCompactMenu(minHitWidth: 42, minHitHeight: 32, onPresentedChange: { presented in
                        isSpeedMenuPresented = presented
                        if presented {
                            autoHideTask?.cancel()
                        } else {
                            scheduleInlineAutoHide()
                        }
                    }) {
                        VideoSpeedMenuItems(selectedRate: model.playbackRate) { rate in
                            model.setPlaybackRate(rate)
                            scheduleInlineAutoHide()
                        }
                    } label: {
                        Text(VideoTimeFormatting.rateLabel(model.playbackRate))
                            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(NeiroTheme.mediaPrimary)
                    }
                    .accessibilityLabel("播放速度")
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
            .shadow(color: .black.opacity(0.65), radius: 3, y: 1)
        }
    }

    private func enterFullscreen() {
        autoHideTask?.cancel()
        // 统一先平滑进入竖屏全屏，避免横竖屏方向同时切换造成闪烁；需要横屏可由右下角旋转键触发。
        InterfaceOrientationController.shared.beginFullscreenVideo(
            token: orientationToken,
            preferredLandscape: false
        )
        isFullscreenPresented = true
    }

    private func scheduleInlineAutoHide() {
        autoHideTask?.cancel()
        guard model.isPlaying, !isSpeedMenuPresented else { return }
        autoHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, scrubbingRatio == nil, model.isPlaying, !isSpeedMenuPresented else { return }
            withAnimation(.easeInOut(duration: 0.2)) { showInlineControls = false }
        }
    }

    private func bareIconButton(_ symbol: String, size: CGFloat, touch: CGFloat,
                                label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(NeiroTheme.mediaPrimary)
                .frame(width: touch, height: touch)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: - 独立全屏视频控制器（UIKit 原生旋转协奏 + 卡片形态无缝收放）

@MainActor
final class NeiroWeakViewBox {
    weak var view: UIView?
}

@MainActor
@Observable
final class NeiroFullscreenHostBridge {
    @ObservationIgnored weak var controller: NeiroFullscreenVideoViewController?
    var isLandscapeMode = false
    var zoomResetToken = 0
}

@MainActor
final class NeiroFullscreenVideoViewController: UIViewController, UIViewControllerTransitioningDelegate {
    let model: NeiroVideoPlayerModel
    let orientationToken: UUID
    let startsInLandscape: Bool
    weak var sourceContainerView: UIView?
    let sourceCornerRadius: CGFloat
    let hostBridge: NeiroFullscreenHostBridge

    private let onDidEnterFullscreen: () -> Void
    private let onDidExitFullscreen: () -> Void
    private let onSwitchToAudioOnly: ((_ currentTime: Double, _ episodeIndex: Int) -> Void)?

    let backdropView = UIView()
    let cardContainerView = UIView()
    let videoCanvasView = NeiroSurfaceHostContainerView()
    private(set) var overlayHostingController: UIHostingController<NeiroFullscreenVideoPlayerView>!

    var isCustomTransitionAnimating = false
    var dismissUsesSourceShrink = true
    private var isSwitchingAudioOnly = false
    private let surfaceHostToken = UUID()
    private var isSurfaceAttached = false
    private var isDismissingController = false
    private var hasNotifiedExit = false
    private var orientationSettledContinuations: [CheckedContinuation<Void, Never>] = []

    init(
        model: NeiroVideoPlayerModel,
        orientationToken: UUID,
        startsInLandscape: Bool = false,
        sourceContainerView: UIView? = nil,
        sourceCornerRadius: CGFloat = 0,
        onDidEnterFullscreen: @escaping () -> Void,
        onDidExitFullscreen: @escaping () -> Void,
        onSwitchToAudioOnly: ((_ currentTime: Double, _ episodeIndex: Int) -> Void)? = nil
    ) {
        self.model = model
        self.orientationToken = orientationToken
        self.startsInLandscape = startsInLandscape
        self.sourceContainerView = sourceContainerView
        self.sourceCornerRadius = sourceCornerRadius
        self.onDidEnterFullscreen = onDidEnterFullscreen
        self.onDidExitFullscreen = onDidExitFullscreen
        self.onSwitchToAudioOnly = onSwitchToAudioOnly
        self.hostBridge = NeiroFullscreenHostBridge()
        super.init(nibName: nil, bundle: nil)
        self.hostBridge.controller = self
        self.hostBridge.isLandscapeMode = startsInLandscape
        modalPresentationStyle = .custom
        modalPresentationCapturesStatusBarAppearance = true
        transitioningDelegate = self
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        InterfaceOrientationController.shared.supportedInterfaceOrientations
    }

    override func loadView() {
        let root = UIView()
        root.backgroundColor = .clear
        root.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        backdropView.backgroundColor = .black
        backdropView.frame = view.bounds
        backdropView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(backdropView)

        cardContainerView.backgroundColor = .black
        cardContainerView.clipsToBounds = true
        cardContainerView.layer.cornerCurve = .continuous
        cardContainerView.frame = view.bounds
        view.addSubview(cardContainerView)

        videoCanvasView.isUserInteractionEnabled = false
        videoCanvasView.bounds = cardContainerView.bounds
        videoCanvasView.center = CGPoint(x: cardContainerView.bounds.midX, y: cardContainerView.bounds.midY)
        cardContainerView.addSubview(videoCanvasView)

        let overlayView = NeiroFullscreenVideoPlayerView(
            model: model,
            hostBridge: hostBridge,
            onDismiss: { [weak self] in
                self?.performSmoothDismiss(isSwitchingToAudioOnly: false, customCompletion: nil)
            },
            onSwitchToAudioOnly: onSwitchToAudioOnly.map { callback in
                { [weak self] time, index in
                    self?.performSmoothDismiss(isSwitchingToAudioOnly: true) {
                        callback(time, index)
                    }
                }
            },
            startsInLandscape: startsInLandscape
        )
        let hosting = UIHostingController(rootView: overlayView)
        hosting.view.backgroundColor = UIColor.clear
        addChild(hosting)
        hosting.view.frame = cardContainerView.bounds
        cardContainerView.addSubview(hosting.view)
        hosting.didMove(toParent: self)
        overlayHostingController = hosting
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !isCustomTransitionAnimating else { return }
        if let window = view.window, let superview = view.superview {
            let expectedFrame = superview.convert(window.bounds, from: window)
            if view.frame != expectedFrame {
                view.frame = expectedFrame
            }
        }
        let bounds = view.bounds
        backdropView.frame = bounds
        cardContainerView.frame = bounds
        videoCanvasView.bounds = cardContainerView.bounds
        videoCanvasView.center = CGPoint(x: cardContainerView.bounds.midX, y: cardContainerView.bounds.midY)
        overlayHostingController.view.frame = cardContainerView.bounds
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        resumeOrientationContinuations()
        if isBeingDismissed || parent == nil {
            InterfaceOrientationController.shared.finishOrientationTransition()
            notifyExitOnce()
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        videoCanvasView.transform = .identity
        hostBridge.zoomResetToken &+= 1
        hostBridge.isLandscapeMode = size.width > size.height

        coordinator.animate(alongsideTransition: { [weak self] _ in
            guard let self else { return }
            let targetBounds = CGRect(origin: .zero, size: size)
            if self.view.bounds.size != size {
                self.view.frame = targetBounds
            }
            self.backdropView.frame = targetBounds
            self.cardContainerView.frame = targetBounds
            self.videoCanvasView.bounds = targetBounds
            self.videoCanvasView.center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
            self.videoCanvasView.layoutIfNeeded()
            self.overlayHostingController.view.frame = targetBounds
            self.overlayHostingController.view.layoutIfNeeded()
        }, completion: { [weak self] _ in
            InterfaceOrientationController.shared.finishOrientationTransition()
            self?.resumeOrientationContinuations()
        })
    }

    func attachSurfaceImmediately() {
        if !isSurfaceAttached {
            isSurfaceAttached = true
            model.registerVisibleHost(surfaceHostToken)
            onDidEnterFullscreen()
        }
        model.attachSurface(
            to: videoCanvasView,
            hostToken: surfaceHostToken,
            videoGravity: model.isAspectFill ? .resizeAspectFill : .resizeAspect
        )
    }

    func detachSurfaceAfterDismissal() {
        if isSurfaceAttached {
            isSurfaceAttached = false
            model.detachSurfaceIfOwned(by: surfaceHostToken)
            model.unregisterVisibleHost(surfaceHostToken)
        }
        notifyExitOnce()
    }

    private func notifyExitOnce() {
        guard !hasNotifiedExit else { return }
        hasNotifiedExit = true
        guard !isSwitchingAudioOnly else { return }
        onDidExitFullscreen()
    }

    func requestOrientationToggle(landscape: Bool) {
        hostBridge.isLandscapeMode = landscape
        InterfaceOrientationController.shared.requestSmoothFullscreenOrientation(landscape: landscape)
    }

    func rotateToPortraitAndWait(currentlyLandscape: Bool) async {
        guard currentlyLandscape || InterfaceOrientationController.shared.isSceneCurrentlyLandscape else {
            return
        }
        hostBridge.isLandscapeMode = false
        InterfaceOrientationController.shared.requestSmoothFullscreenOrientation(landscape: false)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            orientationSettledContinuations.append(continuation)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(480))
                self?.resumeOrientationContinuations()
            }
        }
        try? await Task.sleep(for: .milliseconds(24))
    }

    private func resumeOrientationContinuations() {
        guard !orientationSettledContinuations.isEmpty else { return }
        let pending = orientationSettledContinuations
        orientationSettledContinuations.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    func updateZoomTransform(scale: CGFloat, offset: CGSize) {
        if scale <= NeiroVideoZoomState.snapResetThreshold {
            videoCanvasView.transform = .identity
        } else {
            videoCanvasView.transform = CGAffineTransform(translationX: offset.width, y: offset.height)
                .scaledBy(x: scale, y: scale)
        }
    }

    func performSmoothDismiss(isSwitchingToAudioOnly: Bool, customCompletion: (() -> Void)?) {
        guard !isDismissingController else { return }
        isDismissingController = true
        isSwitchingAudioOnly = isSwitchingToAudioOnly
        dismissUsesSourceShrink = !isSwitchingToAudioOnly
        let token = orientationToken
        let finalize: () -> Void = { [weak self] in
            self?.detachSurfaceAfterDismissal()
            InterfaceOrientationController.shared.endFullscreenVideo(token: token)
            customCompletion?()
        }
        if presentingViewController != nil {
            dismiss(animated: true) {
                finalize()
            }
        } else {
            finalize()
        }
    }

    func presentationController(forPresented presented: UIViewController,
                                presenting: UIViewController?,
                                source: UIViewController) -> UIPresentationController? {
        NeiroFullscreenPresentationController(presentedViewController: presented, presenting: presenting)
    }

    func animationController(forPresented presented: UIViewController,
                             presenting: UIViewController,
                             source: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        NeiroFullscreenTransitionAnimator(presenting: true, controller: self)
    }

    func animationController(forDismissed dismissed: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        NeiroFullscreenTransitionAnimator(presenting: false, controller: self)
    }
}

/// 保证自定义全屏视频容器在横竖屏切换及底层半屏 Sheet 触发容器布局时，始终铺满完整窗口边界。
@MainActor
private final class NeiroFullscreenPresentationController: UIPresentationController {
    override var frameOfPresentedViewInContainerView: CGRect {
        guard let containerView else { return .zero }
        if let window = containerView.window {
            return containerView.convert(window.bounds, from: window)
        }
        return containerView.bounds
    }

    override var shouldPresentInFullscreen: Bool { true }
    override var shouldRemovePresentersView: Bool { false }

    override func containerViewWillLayoutSubviews() {
        super.containerViewWillLayoutSubviews()
        syncPresentedFrame()
    }

    override func containerViewDidLayoutSubviews() {
        super.containerViewDidLayoutSubviews()
        syncPresentedFrame()
    }

    private func syncPresentedFrame() {
        guard let presentedView else { return }
        let target = frameOfPresentedViewInContainerView
        if presentedView.frame != target {
            presentedView.frame = target
        }
    }
}

@MainActor
private final class NeiroFullscreenTransitionAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    private let presenting: Bool
    private weak var controller: NeiroFullscreenVideoViewController?

    init(presenting: Bool, controller: NeiroFullscreenVideoViewController) {
        self.presenting = presenting
        self.controller = controller
    }

    func transitionDuration(using transitionContext: (any UIViewControllerContextTransitioning)?) -> TimeInterval {
        presenting ? 0.34 : 0.28
    }

    func animateTransition(using context: any UIViewControllerContextTransitioning) {
        guard let controller else {
            context.completeTransition(false)
            return
        }
        let containerView = context.containerView
        let fullFrame = containerView.bounds

        if presenting {
            controller.view.frame = fullFrame
            containerView.addSubview(controller.view)
            controller.view.layoutIfNeeded()
            controller.attachSurfaceImmediately()

            let sourceFrame = resolvedSourceFrame(in: containerView, controller: controller)
            if let sourceFrame {
                controller.isCustomTransitionAnimating = true
                controller.backdropView.alpha = 0
                controller.cardContainerView.frame = sourceFrame
                controller.cardContainerView.layer.cornerRadius = controller.sourceCornerRadius
                controller.videoCanvasView.bounds = CGRect(origin: .zero, size: sourceFrame.size)
                controller.videoCanvasView.center = CGPoint(x: sourceFrame.width * 0.5, y: sourceFrame.height * 0.5)
                controller.videoCanvasView.layoutIfNeeded()
                controller.overlayHostingController.view.frame = CGRect(origin: .zero, size: fullFrame.size)
                controller.overlayHostingController.view.alpha = 0

                UIView.animate(
                    withDuration: 0.34,
                    delay: 0,
                    usingSpringWithDamping: 0.92,
                    initialSpringVelocity: 0.15,
                    options: [.beginFromCurrentState, .allowUserInteraction]
                ) {
                    controller.backdropView.alpha = 1
                    controller.cardContainerView.frame = fullFrame
                    controller.cardContainerView.layer.cornerRadius = 0
                    controller.videoCanvasView.bounds = CGRect(origin: .zero, size: fullFrame.size)
                    controller.videoCanvasView.center = CGPoint(x: fullFrame.width * 0.5, y: fullFrame.height * 0.5)
                    controller.videoCanvasView.layoutIfNeeded()
                } completion: { _ in
                    controller.isCustomTransitionAnimating = false
                    controller.view.setNeedsLayout()
                    context.completeTransition(!context.transitionWasCancelled)
                }

                UIView.animate(withDuration: 0.22, delay: 0.08, options: [.curveEaseOut]) {
                    controller.overlayHostingController.view.alpha = 1
                }
            } else {
                controller.isCustomTransitionAnimating = true
                controller.backdropView.alpha = 0
                controller.cardContainerView.frame = fullFrame
                controller.cardContainerView.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
                controller.cardContainerView.alpha = 0

                UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                    controller.backdropView.alpha = 1
                    controller.cardContainerView.transform = .identity
                    controller.cardContainerView.alpha = 1
                } completion: { _ in
                    controller.isCustomTransitionAnimating = false
                    controller.view.setNeedsLayout()
                    context.completeTransition(!context.transitionWasCancelled)
                }
            }
            return
        }

        controller.isCustomTransitionAnimating = true
        controller.videoCanvasView.transform = .identity
        UIView.animate(withDuration: 0.12, delay: 0, options: [.curveEaseOut]) {
            controller.overlayHostingController.view.alpha = 0
        }

        if controller.dismissUsesSourceShrink,
           let targetFrame = resolvedSourceFrame(in: containerView, controller: controller) {
            UIView.animate(
                withDuration: 0.28,
                delay: 0,
                usingSpringWithDamping: 0.94,
                initialSpringVelocity: 0.1,
                options: [.beginFromCurrentState]
            ) {
                controller.backdropView.alpha = 0
                controller.cardContainerView.frame = targetFrame
                controller.cardContainerView.layer.cornerRadius = controller.sourceCornerRadius
                controller.videoCanvasView.bounds = CGRect(origin: .zero, size: targetFrame.size)
                controller.videoCanvasView.center = CGPoint(x: targetFrame.width * 0.5, y: targetFrame.height * 0.5)
                controller.videoCanvasView.layoutIfNeeded()
            } completion: { _ in
                controller.detachSurfaceAfterDismissal()
                controller.view.removeFromSuperview()
                controller.isCustomTransitionAnimating = false
                context.completeTransition(!context.transitionWasCancelled)
            }
        } else {
            UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                controller.backdropView.alpha = 0
                controller.cardContainerView.transform = CGAffineTransform(scaleX: 0.92, y: 0.92)
                controller.cardContainerView.alpha = 0
            } completion: { _ in
                controller.detachSurfaceAfterDismissal()
                controller.view.removeFromSuperview()
                controller.isCustomTransitionAnimating = false
                context.completeTransition(!context.transitionWasCancelled)
            }
        }
    }

    private func resolvedSourceFrame(in containerView: UIView,
                                     controller: NeiroFullscreenVideoViewController) -> CGRect? {
        guard let source = controller.sourceContainerView,
              let sourceWindow = source.window,
              let targetWindow = containerView.window,
              sourceWindow === targetWindow,
              !source.bounds.isEmpty else {
            return nil
        }
        let rect = source.convert(source.bounds, to: containerView)
        guard rect.width > 16, rect.height > 16 else { return nil }
        return rect
    }
}

final class NeiroFullscreenAnchorController: UIViewController {
    weak var activeFullscreenController: NeiroFullscreenVideoViewController?
    private var isLaunchingPresentation = false
    private var pendingMakeController: (() -> NeiroFullscreenVideoViewController)?
    private var pendingCleanupBinding: (() -> Void)?
    var onDeferredExitAction: (() -> Void)?
    var onDeferredAudioOnlyAction: ((_ currentTime: Double, _ episodeIndex: Int) -> Void)?

    override func loadView() {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        self.view = view
    }

    func topPresentingController() -> UIViewController {
        var host: UIViewController = self
        while let ancestor = host.parent {
            host = ancestor
        }
        while let presented = host.presentedViewController, !presented.isBeingDismissed {
            host = presented
        }
        return host
    }

    func scheduleDeferredExit() {
        activeFullscreenController = nil
        Task { @MainActor [weak self] in
            self?.onDeferredExitAction?()
        }
    }

    func scheduleDeferredAudioOnly(time: Double, index: Int) {
        activeFullscreenController = nil
        Task { @MainActor [weak self] in
            self?.onDeferredAudioOnlyAction?(time, index)
        }
    }

    func syncBooleanPresentation(
        shouldPresent: Bool,
        makeController: (() -> NeiroFullscreenVideoViewController)?,
        onCleanupBinding: (() -> Void)?
    ) {
        pendingMakeController = makeController
        pendingCleanupBinding = onCleanupBinding
        if shouldPresent {
            guard activeFullscreenController == nil, !isLaunchingPresentation else { return }
            isLaunchingPresentation = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isLaunchingPresentation = false
                guard self.viewIfLoaded?.window != nil, self.activeFullscreenController == nil else {
                    self.pendingCleanupBinding?()
                    return
                }
                let presenter = self.topPresentingController()
                guard presenter.presentedViewController == nil, let builder = self.pendingMakeController else {
                    self.pendingCleanupBinding?()
                    return
                }
                let vc = builder()
                self.activeFullscreenController = vc
                presenter.present(vc, animated: true)
            }
        } else if let active = activeFullscreenController, !active.isBeingDismissed {
            activeFullscreenController = nil
            active.performSmoothDismiss(isSwitchingToAudioOnly: false, customCompletion: nil)
        }
    }
}

private struct NeiroFullscreenVideoPresentationBridge: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let model: NeiroVideoPlayerModel
    let orientationToken: UUID
    let sourceContainerProvider: () -> UIView?
    var sourceCornerRadius: CGFloat = 12
    let onSwitchToAudioOnly: ((_ currentTime: Double, _ episodeIndex: Int) -> Void)?

    func makeUIViewController(context: Context) -> NeiroFullscreenAnchorController {
        NeiroFullscreenAnchorController()
    }

    func updateUIViewController(_ controller: NeiroFullscreenAnchorController, context: Context) {
        controller.onDeferredExitAction = {
            if isPresented { isPresented = false }
        }
        controller.onDeferredAudioOnlyAction = onSwitchToAudioOnly.map { callback in
            { time, index in
                if isPresented { isPresented = false }
                callback(time, index)
            }
        }

        controller.syncBooleanPresentation(
            shouldPresent: isPresented,
            makeController: {
                NeiroFullscreenVideoViewController(
                    model: model,
                    orientationToken: orientationToken,
                    startsInLandscape: false,
                    sourceContainerView: sourceContainerProvider(),
                    sourceCornerRadius: sourceCornerRadius,
                    onDidEnterFullscreen: {},
                    onDidExitFullscreen: { [weak controller] in
                        controller?.scheduleDeferredExit()
                    },
                    onSwitchToAudioOnly: onSwitchToAudioOnly == nil ? nil : { [weak controller] time, index in
                        controller?.scheduleDeferredAudioOnly(time: time, index: index)
                    }
                )
            },
            onCleanupBinding: {
                if isPresented { isPresented = false }
            }
        )
    }
}

private struct NeiroFullscreenItemPresentationBridge: UIViewControllerRepresentable {
    @Binding var item: NeiroVideoPlayerModel?
    let orientationToken: UUID
    let audioOnlyHandler: ((_ currentTime: Double, _ episodeIndex: Int) -> Void)?
    let onDismissed: (NeiroVideoPlayerModel) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> NeiroFullscreenAnchorController {
        NeiroFullscreenAnchorController()
    }

    func updateUIViewController(_ controller: NeiroFullscreenAnchorController, context: Context) {
        let coordinator = context.coordinator
        if let model = item {
            controller.onDeferredExitAction = {
                coordinator.presentedModelID = nil
                onDismissed(model)
            }
            controller.onDeferredAudioOnlyAction = audioOnlyHandler.map { callback in
                { time, index in
                    coordinator.presentedModelID = nil
                    model.prepareForAudioOnlyDismissal()
                    NeiroVideoPlaybackCoordinator.shared.stopAllPiP()
                    InterfaceOrientationController.shared.endFullscreenVideo(token: orientationToken)
                    if item === model { item = nil }
                    callback(time, index)
                }
            }
            if coordinator.presentedModelID != model.id {
                coordinator.presentedModelID = model.id
                controller.syncBooleanPresentation(
                    shouldPresent: true,
                    makeController: {
                        InterfaceOrientationController.shared.beginFullscreenVideo(
                            token: orientationToken,
                            preferredLandscape: false
                        )
                        return NeiroFullscreenVideoViewController(
                            model: model,
                            orientationToken: orientationToken,
                            startsInLandscape: false,
                            onDidEnterFullscreen: {},
                            onDidExitFullscreen: { [weak controller] in
                                controller?.scheduleDeferredExit()
                            },
                            onSwitchToAudioOnly: audioOnlyHandler == nil ? nil : { [weak controller] time, index in
                                controller?.scheduleDeferredAudioOnly(time: time, index: index)
                            }
                        )
                    },
                    onCleanupBinding: {
                        coordinator.presentedModelID = nil
                        if item === model { item = nil }
                    }
                )
            }
        } else if coordinator.presentedModelID != nil {
            coordinator.presentedModelID = nil
            controller.syncBooleanPresentation(shouldPresent: false, makeController: nil, onCleanupBinding: nil)
        }
    }

    @MainActor
    final class Coordinator {
        var presentedModelID: UUID?
    }
}

struct NeiroFullscreenVideoPlayerView: View {
    @Bindable var model: NeiroVideoPlayerModel
    @Bindable var hostBridge: NeiroFullscreenHostBridge
    let onDismiss: () -> Void
    let onSwitchToAudioOnly: ((_ currentTime: Double, _ episodeIndex: Int) -> Void)?
    var startsInLandscape: Bool = false

    @State private var showControls = true
    @State private var isLocked = false
    @State private var showLockButtonWhenLocked = false
    @State private var isDismissingFullscreen = false
    @State private var isEpisodeMenuPresented = false
    @State private var isSpeedMenuPresented = false
    @State private var zoomState = NeiroVideoZoomState()
    @State private var scrubbingRatio: Double?
    @State private var timelinePrecision: TimelineScrubPrecision = .normal
    @State private var gestureHUD: FullscreenGestureHUD?
    @State private var speedBoostState: VideoSpeedBoostState = .inactive
    @State private var autoHideTask: Task<Void, Never>?
    @State private var lockAutoHideTask: Task<Void, Never>?
    @State private var hudHideTask: Task<Void, Never>?

    @State private var dragAxis: DragAxis?
    @State private var dragStartTime: Double = 0
    @State private var dragStartBrightness: CGFloat = 0.5
    @State private var dragStartVolume: Float = 0.5
    @State private var panEdgeHit: GestureEdgeHit?
    @State private var systemVolumeBridge = SystemVolumeBridge.shared

    private var isAnyMenuPresented: Bool { isEpisodeMenuPresented || isSpeedMenuPresented }
    private var isLandscapeMode: Bool { hostBridge.isLandscapeMode }

    private enum DragAxis { case horizontal, brightness, volume }
    private enum GestureEdgeHit: Equatable { case min, max }

    private enum FullscreenGestureHUD: Equatable {
        case localized(LocalizedStringKey)
        case dynamic(String)
        case precision(time: String, precision: TimelineScrubPrecision)
        case meter(symbol: String, value: Double, percentText: String)
    }

    private struct NeiroFullscreenTimelineRow: View {
        @Bindable var model: NeiroVideoPlayerModel
        @Binding var scrubbingRatio: Double?
        let isExternallyScrubbing: Bool
        @Binding var timelinePrecision: TimelineScrubPrecision
        @Binding var gestureHUD: FullscreenGestureHUD?
        let onCancelAutoHide: () -> Void
        let onScheduleAutoHide: () -> Void

        private var rowDisplayedTime: Double {
            if let ratio = scrubbingRatio, model.duration > 0 {
                return ratio * model.duration
            }
            return model.currentTime
        }

        private var rowProgressRatio: Double {
            guard model.duration > 0 else { return 0 }
            return min(max(0, rowDisplayedTime / model.duration), 1)
        }

        var body: some View {
            HStack(spacing: 10) {
                Text(VideoTimeFormatting.string(for: rowDisplayedTime))
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(NeiroTheme.mediaSecondary)

                VideoTimelineBar(
                    progress: rowProgressRatio,
                    bufferedProgress: model.bufferedProgress,
                    isBuffering: model.isBuffering,
                    isExternallyScrubbing: isExternallyScrubbing,
                    onPrecisionChanged: { precision in
                        timelinePrecision = precision
                        if precision != .normal {
                            gestureHUD = .precision(
                                time: VideoTimeFormatting.string(for: rowDisplayedTime),
                                precision: precision
                            )
                        } else if case .precision = gestureHUD {
                            gestureHUD = nil
                        }
                    },
                    onPreviewProgress: { ratio in
                        scrubbingRatio = ratio
                        if let ratio, model.duration > 0, timelinePrecision != .normal {
                            gestureHUD = .precision(
                                time: VideoTimeFormatting.string(for: ratio * model.duration),
                                precision: timelinePrecision
                            )
                        }
                        if ratio != nil {
                            onCancelAutoHide()
                        } else {
                            timelinePrecision = .normal
                            if case .precision = gestureHUD { gestureHUD = nil }
                            onScheduleAutoHide()
                        }
                    },
                    onSeek: { ratio in
                        if model.duration > 0 { model.seek(to: ratio * model.duration) }
                        onScheduleAutoHide()
                    }
                )

                Text("-" + VideoTimeFormatting.string(for: max(0, model.duration - rowDisplayedTime)))
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(NeiroTheme.mediaSecondary)
            }
        }
    }

    var body: some View {
        ZStack {
            SystemVolumeHiddenHost()
                .frame(width: 1, height: 1)
                .opacity(0.001)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            let hidesFullscreenPlaybackOverlay = model.playbackFailure != nil || model.isVideoDisplayUnsupported

            if !hidesFullscreenPlaybackOverlay {
                NeiroFullscreenGestureView(
                    isLocked: isLocked,
                    isZoomed: zoomState.isZoomed,
                    onSingleTap: handleSingleTap,
                    onDoubleTap: handleDoubleTap,
                    onLongPressChanged: handleLongPressChanged,
                    onLongPressDragChanged: handleLongPressDragChanged,
                    onLockedPinchChanged: { scale, anchor, size in
                        handleLockedPinchChanged(incrementalScale: scale, anchorPoint: anchor, in: size)
                    },
                    onLockedPanChanged: { delta, size in
                        handleLockedPanChanged(delta: delta, in: size)
                    },
                    onPanChanged: handlePanChanged,
                    onPanEnded: handlePanEnded
                )
                .ignoresSafeArea()
            }

            if let failure = model.playbackFailure {
                ZStack(alignment: .topLeading) {
                    FilePreviewErrorView(
                        title: "视频无法播放",
                        message: LocalizedStringKey(failure.message),
                        onRetry: { model.retry() },
                        secondaryLinkTitle: model.currentEpisode.sourcePageURL == nil ? nil : "在源站查看",
                        secondaryLinkURL: model.currentEpisode.sourcePageURL,
                        diagnostics: failure.diagnostics
                    )
                    .contentShape(Rectangle())
                    fullscreenErrorDismissButton
                }
                .background(NeiroTheme.background.ignoresSafeArea())
            } else if model.isVideoDisplayUnsupported {
                ZStack(alignment: .topLeading) {
                    NeiroVideoUnsupportedCard(
                        model: model,
                        onSwitchToAudioOnly: onSwitchToAudioOnly.map { callback in
                            { triggerAudioOnlySwitch(callback) }
                        }
                    )
                    .contentShape(Rectangle())
                    .accessibilityIdentifier("fullscreen-video-codec-unsupported")
                    fullscreenErrorDismissButton
                }
                .background(NeiroTheme.background.ignoresSafeArea())
            }

            if !hidesFullscreenPlaybackOverlay && !model.hasRenderedFirstFrame {
                NeiroSkeletonBlock(cornerRadius: 0)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            if !hidesFullscreenPlaybackOverlay && !showControls && model.isBuffering && model.wantsToPlay {
                VideoTimelineBufferBar(
                    progress: model.duration > 0 ? min(max(0, model.currentTime / model.duration), 1) : 0,
                    bufferedProgress: model.bufferedProgress
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .ignoresSafeArea(.container, edges: .horizontal)
                .allowsHitTesting(false)
            }

            if !hidesFullscreenPlaybackOverlay && speedBoostState.isActive {
                speedBoostBadge
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, 20)
                    .allowsHitTesting(speedBoostState.isLocked)
            }

            if !hidesFullscreenPlaybackOverlay && zoomState.isZoomed && ((!isLocked && showControls) || (isLocked && showLockButtonWhenLocked)) {
                zoomResetBadge
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, speedBoostState.isActive ? 56 : 20)
                    .transition(.opacity)
            }

            if !hidesFullscreenPlaybackOverlay, let hud = gestureHUD {
                gestureHUDView(hud)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    .offset(y: -76)
                    .allowsHitTesting(false)
            }

            if !hidesFullscreenPlaybackOverlay && !isLocked && showControls {
                controlsOverlay
                    .transition(.opacity)
            }

            if !hidesFullscreenPlaybackOverlay && ((!isLocked && showControls) || (isLocked && showLockButtonWhenLocked)) {
                lockButton
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .padding(.leading, 16)
                    .transition(.opacity)
            }
        }
        .onAppear {
            hostBridge.isLandscapeMode = startsInLandscape
            systemVolumeBridge.startObserving()
            scheduleAutoHide()
        }
        .onChange(of: zoomState) { _, next in
            hostBridge.controller?.updateZoomTransform(scale: next.scale, offset: next.offset)
        }
        .onChange(of: hostBridge.zoomResetToken) { _, _ in
            zoomState.reset()
        }
        .onChange(of: model.isPlaying) { _, playing in
            if playing {
                scheduleAutoHide()
            } else {
                autoHideTask?.cancel()
                unlockSpeedBoost()
            }
        }
        .onChange(of: model.currentEpisodeIndex) { _, _ in
            unlockSpeedBoost()
            zoomState.reset()
        }
        .onChange(of: model.playbackRate) { _, _ in
            if speedBoostState.isActive {
                speedBoostState.unlock()
            }
        }
        .onChange(of: isLocked) { _, locked in
            if locked {
                unlockSpeedBoost()
                panEdgeHit = nil
                dragAxis = nil
                scrubbingRatio = nil
            }
        }
        .onDisappear {
            autoHideTask?.cancel()
            lockAutoHideTask?.cancel()
            hudHideTask?.cancel()
            panEdgeHit = nil
            unlockSpeedBoost()
        }
    }

    private var fullscreenErrorDismissButton: some View {
        Button {
            triggerFullscreenDismiss()
        } label: {
            Image(systemName: "chevron.left")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .accessibilityLabel("退出全屏")
    }

    private func handleSingleTap() {
        if isLocked {
            withAnimation(.easeInOut(duration: 0.18)) {
                showLockButtonWhenLocked.toggle()
            }
            if showLockButtonWhenLocked {
                scheduleLockAutoHide()
            } else {
                lockAutoHideTask?.cancel()
            }
            return
        }
        withAnimation(.easeInOut(duration: 0.18)) { showControls.toggle() }
        if showControls { scheduleAutoHide() }
    }

    private func handleDoubleTap() {
        guard !isLocked else {
            withAnimation(.easeInOut(duration: 0.18)) { showLockButtonWhenLocked = true }
            scheduleLockAutoHide()
            showTransientHUD(.localized("已锁定，点击左侧解锁"))
            return
        }
        let willPlay = !model.wantsToPlay
        model.togglePlayPause()
        showTransientHUD(.localized(willPlay ? "播放" : "暂停"))
        scheduleAutoHide()
    }

    private func handleLongPressChanged(active: Bool) {
        if active {
            guard !isLocked, model.isPlaying else { return }
            speedBoostState.beginHold()
            model.setPlaybackRate(2.0, temporaryBoost: true)
            NeiroHaptics.impact(.light)
        } else if speedBoostState.isHolding {
            guard !isLocked else {
                unlockSpeedBoost()
                return
            }
            let keptLocked = speedBoostState.endHold()
            if keptLocked {
                NeiroHaptics.impact(.light)
            } else {
                model.setPlaybackRate(model.playbackRate, temporaryBoost: true)
            }
        }
    }

    private func handleLongPressDragChanged(deltaY: CGFloat) {
        guard !isLocked, speedBoostState.isHolding else { return }
        if speedBoostState.updateHoldDrag(deltaY: deltaY), speedBoostState.isArmingLock {
            NeiroHaptics.impact(.medium)
        }
    }

    private func handleLockedPinchChanged(incrementalScale: CGFloat, anchorPoint: CGPoint, in size: CGSize) {
        guard isLocked else { return }
        zoomState.applyPinch(incrementalScale: incrementalScale, anchorPoint: anchorPoint, viewportSize: size)
        gestureHUD = .dynamic(String(format: "%.1fx", zoomState.scale))
        scheduleTransientHUDHide()
        if showLockButtonWhenLocked {
            scheduleLockAutoHide()
        }
    }

    private func handleLockedPanChanged(delta: CGSize, in size: CGSize) {
        guard isLocked, zoomState.isZoomed else { return }
        zoomState.applyPanDelta(delta, viewportSize: size)
        if showLockButtonWhenLocked {
            scheduleLockAutoHide()
        }
    }

    private func unlockSpeedBoost() {
        guard speedBoostState.isActive else { return }
        speedBoostState.unlock()
        model.setPlaybackRate(model.playbackRate, temporaryBoost: true)
    }

    private func triggerEdgeHapticIfNeeded(
        at edge: GestureEdgeHit?,
        style: UIImpactFeedbackGenerator.FeedbackStyle,
        intensity: CGFloat
    ) {
        guard let edge else {
            panEdgeHit = nil
            return
        }
        guard panEdgeHit != edge else { return }
        panEdgeHit = edge
        NeiroHaptics.impact(style, intensity: intensity)
    }

    private func handlePanChanged(translation: CGPoint, startLocation: CGPoint, in size: CGSize) {
        guard !isLocked else { return }
        if dragAxis == nil {
            let dx = abs(translation.x)
            let dy = abs(translation.y)
            guard max(dx, dy) >= 8 else { return }
            panEdgeHit = nil
            if dx > dy {
                dragAxis = .horizontal
                dragStartTime = model.currentTime
                if !showControls {
                    withAnimation(.easeInOut(duration: 0.16)) { showControls = true }
                }
            } else if startLocation.x < size.width * 0.5 {
                dragAxis = .brightness
                dragStartBrightness = currentScreen?.brightness ?? 0.5
            } else {
                dragAxis = .volume
                dragStartVolume = systemVolumeBridge.systemVolume
            }
            autoHideTask?.cancel()
        }

        switch dragAxis {
        case .horizontal:
            let delta = Double(translation.x / max(size.width, 1)) * 120.0
            let upper = model.duration > 0 ? model.duration : Double.greatestFiniteMagnitude
            let target = min(max(0, dragStartTime + delta), upper)
            if model.duration > 0 { scrubbingRatio = target / model.duration }
            let diff = Int(target - dragStartTime)
            let sign = diff >= 0 ? "+" : ""
            gestureHUD = .dynamic("\(VideoTimeFormatting.string(for: target)) (\(sign)\(diff)s)")
            let seekEdge: GestureEdgeHit?
            if target <= 0.001 {
                seekEdge = .min
            } else if model.duration > 0 && target >= model.duration - 0.001 {
                seekEdge = .max
            } else {
                seekEdge = nil
            }
            triggerEdgeHapticIfNeeded(at: seekEdge, style: .rigid, intensity: 0.7)
        case .brightness:
            let delta = -translation.y / max(size.height * 0.7, 1)
            let next = min(max(0.05, dragStartBrightness + delta), 1.0)
            currentScreen?.brightness = next
            gestureHUD = .meter(
                symbol: "sun.max.fill",
                value: Double(next),
                percentText: "\(Int(round(next * 100)))%"
            )
            let brightnessEdge: GestureEdgeHit? = next <= 0.0505 ? .min : (next >= 0.9995 ? .max : nil)
            triggerEdgeHapticIfNeeded(at: brightnessEdge, style: .soft, intensity: 0.8)
        case .volume:
            let delta = Float(-translation.y / max(size.height * 0.7, 1))
            let next = min(max(0.0, dragStartVolume + delta), 1.0)
            systemVolumeBridge.setSystemVolume(next)
            gestureHUD = .meter(
                symbol: next <= 0.001 ? "speaker.slash.fill" : "speaker.wave.2.fill",
                value: Double(next),
                percentText: "\(Int(round(next * 100)))%"
            )
            let volumeEdge: GestureEdgeHit? = next <= 0.0005 ? .min : (next >= 0.9995 ? .max : nil)
            triggerEdgeHapticIfNeeded(at: volumeEdge, style: .soft, intensity: 0.8)
        case nil:
            break
        }
    }

    private func handlePanEnded(translation: CGPoint, in size: CGSize) {
        defer {
            dragAxis = nil
            panEdgeHit = nil
            scheduleTransientHUDHide()
            scheduleAutoHide()
        }
        if dragAxis == .horizontal {
            if let ratio = scrubbingRatio, model.duration > 0 {
                model.seek(to: ratio * model.duration)
            } else {
                let delta = Double(translation.x / max(size.width, 1)) * 120.0
                model.seek(to: max(0, dragStartTime + delta))
            }
            scrubbingRatio = nil
        }
    }

    private var controlsOverlay: some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.68), location: 0.0),
                    .init(color: .clear, location: 0.28),
                    .init(color: .clear, location: 0.68),
                    .init(color: .black.opacity(0.76), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
            .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                Spacer()
                bottomBar
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)

            // 播控居中保持简洁，不叠加菊花加载圈或文字提示
            HStack(spacing: 42) {
                bareControlButton("gobackward.10", size: 28, touch: 48, label: "快退 10 秒") {
                    model.seek(by: -10)
                    scheduleAutoHide()
                }
                bareControlButton(model.isPlaying ? "pause.fill" : "play.fill", size: 38, touch: 56,
                                  label: model.isPlaying ? "暂停" : "播放") {
                    model.togglePlayPause()
                    scheduleAutoHide()
                }
                bareControlButton("goforward.10", size: 28, touch: 48, label: "快进 10 秒") {
                    model.seek(by: 10)
                    scheduleAutoHide()
                }
            }
            .shadow(color: .black.opacity(0.72), radius: 4, y: 1)
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                triggerFullscreenDismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(NeiroTheme.mediaPrimary)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("退出全屏")

            Text(TrackNodeFileStyle.displayTitle(for: model.currentEpisode.node))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(NeiroTheme.mediaPrimary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 12)

            HStack(spacing: 14) {
                Button {
                    model.toggleMute()
                    scheduleAutoHide()
                } label: {
                    Image(systemName: model.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(NeiroTheme.mediaPrimary)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(model.isMuted ? "取消静音" : "静音")

                if model.isPiPSupported {
                    Button {
                        model.togglePiP()
                        scheduleAutoHide()
                    } label: {
                        Image(systemName: model.isPiPActive ? "pip.exit" : "pip.enter")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(NeiroTheme.mediaPrimary)
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("画中画")
                }
            }
        }
        .shadow(color: .black.opacity(0.65), radius: 3, y: 1)
    }

    private var bottomBar: some View {
        VStack(spacing: 6) {
            NeiroFullscreenTimelineRow(
                model: model,
                scrubbingRatio: $scrubbingRatio,
                isExternallyScrubbing: dragAxis == .horizontal,
                timelinePrecision: $timelinePrecision,
                gestureHUD: $gestureHUD,
                onCancelAutoHide: { autoHideTask?.cancel() },
                onScheduleAutoHide: scheduleAutoHide
            )

            HStack(spacing: 16) {
                HStack(spacing: 14) {
                    if let onSwitchToAudioOnly {
                        Button {
                            triggerAudioOnlySwitch(onSwitchToAudioOnly)
                        } label: {
                            Image(systemName: "headphones")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(NeiroTheme.mediaPrimary)
                                .frame(width: 32, height: 30)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("只听音频")
                    }

                    if model.episodes.count > 1 {
                        NeiroCompactMenu(
                            minHitWidth: 44,
                            minHitHeight: 34,
                            sizePolicy: .fullscreenEpisodes,
                            initialScrollID: model.currentEpisode.id,
                            onPresentedChange: { presented in
                                isEpisodeMenuPresented = presented
                                if presented {
                                    autoHideTask?.cancel()
                                } else {
                                    scheduleAutoHide()
                                }
                            }
                        ) {
                            ForEach(Array(model.episodes.enumerated()), id: \.element.id) { idx, ep in
                                NeiroMenuButton(verbatim: TrackNodeFileStyle.displayTitle(for: ep.node),
                                                isSelected: idx == model.currentEpisodeIndex,
                                                singleLineTruncated: true) {
                                    model.selectEpisode(at: idx)
                                    scheduleAutoHide()
                                }
                                .id(ep.id)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(String(
                                    format: NeiroLocalization.string("选集 %lld/%lld"),
                                    model.currentEpisodeIndex + 1,
                                    model.episodes.count
                                ))
                                .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(NeiroTheme.mediaPrimary)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(NeiroTheme.mediaSecondary)
                            }
                        }
                    }
                }

                Spacer()

                NeiroCompactMenu(minHitWidth: 44, minHitHeight: 34, onPresentedChange: { presented in
                    isSpeedMenuPresented = presented
                    if presented {
                        autoHideTask?.cancel()
                    } else {
                        scheduleAutoHide()
                    }
                }) {
                    VideoSpeedMenuItems(selectedRate: model.playbackRate) { rate in
                        speedBoostState.unlock()
                        model.setPlaybackRate(rate)
                        scheduleAutoHide()
                    }
                } label: {
                    Text(VideoTimeFormatting.rateLabel(model.playbackRate))
                        .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(NeiroTheme.mediaPrimary)
                }

                Button {
                    zoomState.reset()
                    model.toggleAspectFill()
                    scheduleAutoHide()
                } label: {
                    Text(LocalizedStringKey(model.isAspectFill ? "铺满" : "适应"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(NeiroTheme.mediaPrimary)
                        .frame(minWidth: 32, minHeight: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    zoomState.reset()
                    let currentlyLandscape = isLandscapeMode || InterfaceOrientationController.shared.isSceneCurrentlyLandscape
                    hostBridge.controller?.requestOrientationToggle(landscape: !currentlyLandscape)
                    scheduleAutoHide()
                } label: {
                    Image(systemName: "rectangle.portrait.rotate")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(NeiroTheme.mediaPrimary)
                        .frame(width: 32, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切换横竖屏")

                Button {
                    triggerFullscreenDismiss()
                } label: {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(NeiroTheme.mediaPrimary)
                        .frame(width: 32, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("退出全屏")
            }
        }
        .shadow(color: .black.opacity(0.65), radius: 3, y: 1)
    }

    private var lockButton: some View {
        Button {
            isLocked.toggle()
            if isLocked {
                showControls = false
                autoHideTask?.cancel()
                withAnimation(.easeInOut(duration: 0.18)) { showLockButtonWhenLocked = true }
                scheduleLockAutoHide()
            } else {
                lockAutoHideTask?.cancel()
                showLockButtonWhenLocked = false
                showControls = true
                scheduleAutoHide()
            }
        } label: {
            Image(systemName: isLocked ? "lock.fill" : "lock.open")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(isLocked ? NeiroTheme.accentText : NeiroTheme.mediaPrimary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .shadow(color: .black.opacity(0.72), radius: 3, y: 1)
        .accessibilityLabel(isLocked ? "解锁屏幕" : "锁定屏幕")
    }

    private var speedBoostBadge: some View {
        let titleKey: LocalizedStringKey = switch speedBoostState {
        case .holding(armingLock: true):
            "松手锁定 2.0x 倍速"
        case .locked:
            "2.0x 倍速锁定 · 点按解锁"
        case .holding(armingLock: false), .inactive:
            "2.0x 倍速快进 · 上滑锁定"
        }
        return Text(titleKey)
            .font(.system(size: 12, weight: .semibold).monospacedDigit())
            .foregroundStyle(NeiroTheme.mediaPrimary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(NeiroTheme.mediaScrim, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture {
                guard speedBoostState.isLocked else { return }
                unlockSpeedBoost()
                NeiroHaptics.impact(.light)
                scheduleAutoHide()
            }
    }

    private var zoomResetBadge: some View {
        Button {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                zoomState.reset()
            }
            NeiroHaptics.impact(.light)
            if isLocked {
                scheduleLockAutoHide()
            } else {
                scheduleAutoHide()
            }
        } label: {
            Text(String(format: NeiroLocalization.string("%@ · 点按复原"), String(format: "%.1fx", zoomState.scale)))
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(NeiroTheme.mediaPrimary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(NeiroTheme.mediaScrim, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func gestureHUDView(_ hud: FullscreenGestureHUD) -> some View {
        Group {
            switch hud {
            case .localized(let key):
                Text(key)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(NeiroTheme.mediaPrimary)
            case .dynamic(let text):
                Text(verbatim: text)
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(NeiroTheme.mediaPrimary)
            case .precision(let time, let precision):
                HStack(spacing: 8) {
                    Text(verbatim: time)
                        .font(.system(size: 13, weight: .semibold).monospacedDigit())
                        .foregroundStyle(NeiroTheme.mediaPrimary)
                    if let key = VideoPrecisionBadge.labelKey(for: precision) {
                        Text(key)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(NeiroTheme.mediaSecondary)
                    }
                }
            case .meter(let symbol, let value, let percentText):
                HStack(spacing: 10) {
                    Image(systemName: symbol)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(NeiroTheme.mediaPrimary)
                    GeometryReader { barGeo in
                        let fillWidth = PillProgressTrackGeometry.clampedWidth(
                            rawWidth: max(0, min(CGFloat(value), 1)) * barGeo.size.width,
                            trackWidth: barGeo.size.width,
                            trackHeight: 4
                        )
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(NeiroTheme.mediaPrimary.opacity(0.22))
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(NeiroTheme.mediaPrimary)
                                .frame(width: fillWidth)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
                    }
                    .frame(width: 78, height: 4)
                    Text(verbatim: percentText)
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(NeiroTheme.mediaPrimary)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(NeiroTheme.mediaScrim, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func bareControlButton(_ symbol: String, size: CGFloat, touch: CGFloat,
                                   label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(NeiroTheme.mediaPrimary)
                .frame(width: touch, height: touch)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var currentScreen: UIScreen? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.screen
    }

    private func showTransientHUD(_ hud: FullscreenGestureHUD) {
        gestureHUD = hud
        scheduleTransientHUDHide()
    }

    private func triggerFullscreenDismiss() {
        guard !isDismissingFullscreen, !model.isDismissingForAudioOnly else { return }
        let wasLandscape = isLandscapeMode || InterfaceOrientationController.shared.isSceneCurrentlyLandscape
        if wasLandscape, let host = hostBridge.controller {
            isDismissingFullscreen = true
            unlockSpeedBoost()
            zoomState.reset()
            withAnimation(.easeOut(duration: 0.12)) { showControls = false }
            Task { @MainActor in
                await host.rotateToPortraitAndWait(currentlyLandscape: true)
                isDismissingFullscreen = false
                onDismiss()
            }
        } else {
            onDismiss()
        }
    }

    private func triggerAudioOnlySwitch(_ callback: @escaping (_ currentTime: Double, _ episodeIndex: Int) -> Void) {
        guard !isDismissingFullscreen, !model.isDismissingForAudioOnly else { return }
        let secs = model.currentTime
        let idx = model.currentEpisodeIndex
        let wasLandscape = isLandscapeMode || InterfaceOrientationController.shared.isSceneCurrentlyLandscape
        model.prepareForAudioOnlyDismissal()
        NeiroVideoPlaybackCoordinator.shared.stopAllPiP()
        if wasLandscape, let host = hostBridge.controller {
            isDismissingFullscreen = true
            unlockSpeedBoost()
            zoomState.reset()
            withAnimation(.easeOut(duration: 0.12)) { showControls = false }
            Task { @MainActor in
                await host.rotateToPortraitAndWait(currentlyLandscape: true)
                isDismissingFullscreen = false
                callback(secs, idx)
            }
        } else {
            callback(secs, idx)
        }
    }

    private func scheduleTransientHUDHide() {
        hudHideTask?.cancel()
        hudHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(0.8))
            guard !Task.isCancelled else { return }
            gestureHUD = nil
        }
    }

    private func scheduleLockAutoHide() {
        lockAutoHideTask?.cancel()
        guard isLocked else { return }
        lockAutoHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled, isLocked else { return }
            withAnimation(.easeInOut(duration: 0.2)) { showLockButtonWhenLocked = false }
        }
    }

    private func scheduleAutoHide() {
        autoHideTask?.cancel()
        guard model.isPlaying, !isLocked, !isAnyMenuPresented, scrubbingRatio == nil else { return }
        autoHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, scrubbingRatio == nil, model.isPlaying, !isLocked, !isAnyMenuPresented else { return }
            withAnimation(.easeInOut(duration: 0.2)) { showControls = false }
        }
    }
}

private struct VideoTimelineBufferBar: View {
    let progress: Double
    let bufferedProgress: Double

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: false)) { context in
                let cycle = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.35) / 1.35
                VideoTimelineCanvas(
                    trackWidth: geo.size.width,
                    trackHeight: 2.5,
                    currentProgress: progress,
                    bufferedProgress: bufferedProgress,
                    shimmerPhase: cycle
                )
            }
        }
        .frame(height: 3)
    }
}

// MARK: - 音频页「切回视频」独立全屏宿主

/// 当用户正在以「只听音频」模式收听视频轨时，从全屏音频页右上角直达原生全屏视频容器并续播当前秒数。
struct NeiroAudioToVideoPresentationBridge: UIViewControllerRepresentable {
    @Binding var track: AudioTrack?
    let initialSeekSeconds: Double
    let onSwitchBackToAudioOnly: (_ time: Double) -> Void
    let onDismiss: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> NeiroFullscreenAnchorController {
        NeiroFullscreenAnchorController()
    }

    func updateUIViewController(_ controller: NeiroFullscreenAnchorController, context: Context) {
        let coordinator = context.coordinator
        if let activeTrack = track {
            if coordinator.activeTrackID != activeTrack.id {
                coordinator.activeTrackID = activeTrack.id
                let model = Self.buildModel(for: activeTrack, initialSeekSeconds: initialSeekSeconds)
                let orientationToken = UUID()
                coordinator.activeModel = model
                coordinator.orientationToken = orientationToken

                var didExit = false
                let finishAudioReturn: (_ time: Double) -> Void = { time in
                    guard !didExit else { return }
                    didExit = true
                    coordinator.activeTrackID = nil
                    coordinator.activeModel = nil
                    model.prepareForAudioOnlyDismissal()
                    model.tearDown()
                    InterfaceOrientationController.shared.endFullscreenVideo(token: orientationToken)
                    if track?.id == activeTrack.id { track = nil }
                    onSwitchBackToAudioOnly(time)
                    onDismiss()
                }
                controller.onDeferredExitAction = {
                    finishAudioReturn(model.currentTime)
                }
                controller.onDeferredAudioOnlyAction = { time, _ in
                    finishAudioReturn(time)
                }

                controller.syncBooleanPresentation(
                    shouldPresent: true,
                    makeController: {
                        InterfaceOrientationController.shared.beginFullscreenVideo(
                            token: orientationToken,
                            preferredLandscape: false
                        )
                        Task { @MainActor in
                            await model.prepareInitialIfNeeded()
                        }
                        return NeiroFullscreenVideoViewController(
                            model: model,
                            orientationToken: orientationToken,
                            startsInLandscape: false,
                            onDidEnterFullscreen: {},
                            onDidExitFullscreen: { [weak controller] in
                                controller?.scheduleDeferredExit()
                            },
                            onSwitchToAudioOnly: { [weak controller] time, index in
                                controller?.scheduleDeferredAudioOnly(time: time, index: index)
                            }
                        )
                    },
                    onCleanupBinding: {
                        coordinator.activeTrackID = nil
                        coordinator.activeModel = nil
                        model.tearDown()
                        InterfaceOrientationController.shared.endFullscreenVideo(token: orientationToken)
                        if track?.id == activeTrack.id { track = nil }
                    }
                )
            }
        } else if coordinator.activeTrackID != nil {
            coordinator.activeTrackID = nil
            coordinator.activeModel = nil
            controller.syncBooleanPresentation(shouldPresent: false, makeController: nil, onCleanupBinding: nil)
        }
    }

    private static func buildModel(for track: AudioTrack, initialSeekSeconds: Double) -> NeiroVideoPlayerModel {
        let node = (try? TrackNode(
            type: .video,
            title: track.title,
            hash: track.hash,
            mediaStreamUrl: track.streamUrl,
            mediaDownloadUrl: track.streamUrl,
            duration: track.duration,
            sourceTrackMount: track.hash.map { SourceTrackMount(rawTrackKey: $0) }
        )) ?? (try! TrackNode(type: .video, title: track.title, hash: track.hash))
        let resolver: (@MainActor () async throws -> ResolvedExternalMedia)? = track.validatedSourceTrackRef.map { ref in
            { try await AudioPlayerService.shared.resolveExternalMedia(for: ref) }
        }
        let episode = NeiroVideoEpisode(node: node,
                                        sourcePageURL: track.sourceMount?.sourcePageURL,
                                        resolveMedia: resolver,
                                        trackingTrack: track)
        let context = SourceRequestContext(
            userAgent: track.mediaRoute.userAgent,
            referer: track.mediaRoute.headers["Referer"],
            additionalHeaders: track.mediaRoute.headers
        )
        return NeiroVideoPlayerModel(
            episodes: [episode],
            initialIndex: 0,
            initialSeekSeconds: initialSeekSeconds,
            isExternalSource: track.mediaRoute.isExternal,
            defaultContext: context
        )
    }

    @MainActor
    final class Coordinator {
        var activeTrackID: String?
        var activeModel: NeiroVideoPlayerModel?
        var orientationToken = UUID()
    }
}

// MARK: - 共用菜单与时间格式辅助

private struct NeiroVideoUnsupportedCard: View {
    @Bindable var model: NeiroVideoPlayerModel
    let onSwitchToAudioOnly: (() -> Void)?

    var body: some View {
        let fallbackURL = model.unsupportedFallbackActionURL
        FilePreviewErrorView(
            title: "视频画面无法解码",
            message: "当前视频编码不受系统原生解码支持，仅可收听音频",
            onRetry: nil,
            primaryActionTitle: "只听音频",
            onPrimaryAction: onSwitchToAudioOnly,
            secondaryLinkTitle: fallbackURL == nil ? nil : "下载 / 外部打开",
            secondaryLinkURL: fallbackURL,
            systemImage: "film"
        )
    }
}

private struct VideoSpeedMenuItems: View {
    let selectedRate: Float
    let onSelect: (Float) -> Void

    private static let rates: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]

    var body: some View {
        ForEach(Self.rates, id: \.self) { rate in
            NeiroMenuButton(verbatim: VideoTimeFormatting.rateLabel(rate),
                            isSelected: abs(selectedRate - rate) < 0.01) {
                onSelect(rate)
            }
        }
    }
}

enum VideoTimeFormatting {
    static func string(for rawSeconds: Double) -> String {
        guard rawSeconds.isFinite, rawSeconds >= 0 else { return "0:00" }
        let total = Int(rawSeconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

    static func rateLabel(_ rate: Float) -> String {
        if abs(rate - 0.75) < 0.01 { return "0.75x" }
        if abs(rate - 1.0) < 0.01 { return "1.0x" }
        if abs(rate - 1.25) < 0.01 { return "1.25x" }
        if abs(rate - 1.5) < 0.01 { return "1.5x" }
        if abs(rate - 2.0) < 0.01 { return "2.0x" }
        return String(format: "%.2gx", rate)
    }
}

// MARK: - 精细拖曳反馈与全屏手势识别桥

private struct VideoPrecisionBadge: View {
    let precision: TimelineScrubPrecision

    var body: some View {
        if let key = Self.labelKey(for: precision) {
            Text(key)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(NeiroTheme.mediaPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(NeiroTheme.mediaScrim, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }

    static func labelKey(for precision: TimelineScrubPrecision) -> LocalizedStringKey? {
        switch precision {
        case .normal: return nil
        case .half: return "0.5x 精细"
        case .fine: return "0.25x 微调"
        }
    }
}

/// 带起步阈值的平移手势识别器：
/// 1) 过滤屏幕上下 24pt 边沿手势（防截屏与拉控制中心触发亮度/音量/进度）；
/// 2) 位移未达阈值前维持 `.possible`，避免横屏下轻微触屏晃动抢占并取消单击。
private final class NeiroThresholdPanGestureRecognizer: UIPanGestureRecognizer {
    var minimumMovement: CGFloat = 10
    var bezelExclusionInset: CGFloat = 24
    var allowsPanBegin: ((_ location: CGPoint, _ bounds: CGRect) -> Bool)?

    private var initialPoint: CGPoint?
    private var didCrossThreshold = false

    override func reset() {
        super.reset()
        initialPoint = nil
        didCrossThreshold = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let view, let touch = touches.first {
            let loc = touch.location(in: view)
            let bounds = view.bounds
            if bounds.height > bezelExclusionInset * 3,
               loc.y < bezelExclusionInset || loc.y > bounds.height - bezelExclusionInset {
                state = .failed
                return
            }
            if let allowsPanBegin, !allowsPanBegin(loc, bounds) {
                state = .failed
                return
            }
            initialPoint = loc
            didCrossThreshold = false
        }
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .possible, !didCrossThreshold, let view, let start = initialPoint, let touch = touches.first {
            let current = touch.location(in: view)
            if hypot(current.x - start.x, current.y - start.y) < minimumMovement {
                return
            }
            didCrossThreshold = true
        }
        super.touchesMoved(touches, with: event)
    }
}

/// 全屏视频专用 UIKit 手势层：未锁屏时负责控栏显隐/全区双击播放暂停/长按2x/单指滑屏；锁屏时专享任意焦点双指放大与单指平移。
private struct NeiroFullscreenGestureView: UIViewRepresentable {
    let isLocked: Bool
    let isZoomed: Bool
    let onSingleTap: @MainActor () -> Void
    let onDoubleTap: @MainActor () -> Void
    let onLongPressChanged: @MainActor (_ active: Bool) -> Void
    let onLongPressDragChanged: @MainActor (_ deltaY: CGFloat) -> Void
    let onLockedPinchChanged: @MainActor (_ incrementalScale: CGFloat, _ anchorPoint: CGPoint, _ viewSize: CGSize) -> Void
    let onLockedPanChanged: @MainActor (_ delta: CGSize, _ viewSize: CGSize) -> Void
    let onPanChanged: @MainActor (_ translation: CGPoint, _ startLocation: CGPoint, _ viewSize: CGSize) -> Void
    let onPanEnded: @MainActor (_ translation: CGPoint, _ viewSize: CGSize) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(configuration: self)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        context.coordinator.install(on: view)
        context.coordinator.syncEnableStates()
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.configuration = self
        context.coordinator.syncEnableStates()
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var configuration: NeiroFullscreenGestureView
        private weak var hostView: UIView?
        private var panStartLocation: CGPoint = .zero
        private var lastLockedPanTranslation: CGPoint = .zero
        private var longPressStartY: CGFloat = 0
        private var isLongPressActive = false
        private var pinchEndedAt: CFTimeInterval = 0

        private lazy var doubleTap: UITapGestureRecognizer = {
            let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
            recognizer.numberOfTapsRequired = 2
            recognizer.cancelsTouchesInView = false
            recognizer.delegate = self
            return recognizer
        }()

        private lazy var singleTap: UITapGestureRecognizer = {
            let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
            recognizer.numberOfTapsRequired = 1
            recognizer.cancelsTouchesInView = false
            recognizer.require(toFail: doubleTap)
            recognizer.delegate = self
            return recognizer
        }()

        private lazy var longPress: UILongPressGestureRecognizer = {
            let recognizer = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            recognizer.minimumPressDuration = 0.35
            recognizer.allowableMovement = 18
            recognizer.cancelsTouchesInView = false
            recognizer.delegate = self
            return recognizer
        }()

        private lazy var pan: NeiroThresholdPanGestureRecognizer = {
            let recognizer = NeiroThresholdPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            recognizer.maximumNumberOfTouches = 1
            recognizer.cancelsTouchesInView = false
            recognizer.delegate = self
            recognizer.allowsPanBegin = { [weak self] _, _ in
                guard let self else { return false }
                if self.configuration.isLocked {
                    return self.configuration.isZoomed
                }
                return !self.isLongPressActive && (CACurrentMediaTime() - self.pinchEndedAt >= 0.25)
            }
            return recognizer
        }()

        private lazy var pinch: UIPinchGestureRecognizer = {
            let recognizer = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            recognizer.cancelsTouchesInView = false
            recognizer.delegate = self
            return recognizer
        }()

        init(configuration: NeiroFullscreenGestureView) {
            self.configuration = configuration
            super.init()
        }

        func install(on view: UIView) {
            hostView = view
            view.addGestureRecognizer(doubleTap)
            view.addGestureRecognizer(singleTap)
            view.addGestureRecognizer(longPress)
            view.addGestureRecognizer(pan)
            view.addGestureRecognizer(pinch)
        }

        func syncEnableStates() {
            let locked = configuration.isLocked
            // 锁屏时立即禁用双击识别器，使单击唤出锁按钮零延迟生效；未锁屏稍微放宽拖拽阈值避免双击微晃误抢。
            doubleTap.isEnabled = !locked
            longPress.isEnabled = !locked
            pinch.isEnabled = locked
            pan.minimumMovement = locked ? 6 : 14
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === doubleTap || gestureRecognizer === longPress {
                return !configuration.isLocked
            }
            if gestureRecognizer === pinch {
                return configuration.isLocked
            }
            if gestureRecognizer === pan {
                if configuration.isLocked {
                    return configuration.isZoomed
                }
                return !isLongPressActive && (CACurrentMediaTime() - pinchEndedAt >= 0.25)
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            false
        }

        @objc private func handleSingleTap(_ sender: UITapGestureRecognizer) {
            guard sender.state == .ended else { return }
            configuration.onSingleTap()
        }

        @objc private func handleDoubleTap(_ sender: UITapGestureRecognizer) {
            guard sender.state == .ended else { return }
            configuration.onDoubleTap()
        }

        @objc private func handleLongPress(_ sender: UILongPressGestureRecognizer) {
            switch sender.state {
            case .began:
                longPressStartY = hostView.map { sender.location(in: $0).y } ?? 0
                isLongPressActive = true
                configuration.onLongPressChanged(true)
            case .changed:
                guard isLongPressActive, let view = hostView else { return }
                let deltaY = sender.location(in: view).y - longPressStartY
                configuration.onLongPressDragChanged(deltaY)
            case .ended, .cancelled, .failed:
                if isLongPressActive {
                    isLongPressActive = false
                    configuration.onLongPressChanged(false)
                }
            default:
                break
            }
        }

        @objc private func handlePinch(_ sender: UIPinchGestureRecognizer) {
            guard configuration.isLocked, let view = hostView else { return }
            switch sender.state {
            case .began:
                sender.scale = 1.0
                pinchEndedAt = CACurrentMediaTime()
            case .changed:
                guard sender.numberOfTouches >= 2 else {
                    sender.scale = 1.0
                    return
                }
                let anchor = sender.location(in: view)
                let incremental = sender.scale
                sender.scale = 1.0
                pinchEndedAt = CACurrentMediaTime()
                configuration.onLockedPinchChanged(incremental, anchor, view.bounds.size)
            case .ended, .cancelled, .failed:
                pinchEndedAt = CACurrentMediaTime()
            default:
                break
            }
        }

        @objc private func handlePan(_ sender: NeiroThresholdPanGestureRecognizer) {
            guard let view = hostView else { return }
            let size = view.bounds.size
            if configuration.isLocked {
                guard configuration.isZoomed else { return }
                switch sender.state {
                case .began:
                    lastLockedPanTranslation = .zero
                case .changed:
                    let current = sender.translation(in: view)
                    let delta = CGSize(
                        width: current.x - lastLockedPanTranslation.x,
                        height: current.y - lastLockedPanTranslation.y
                    )
                    lastLockedPanTranslation = current
                    configuration.onLockedPanChanged(delta, size)
                case .ended, .cancelled, .failed:
                    lastLockedPanTranslation = .zero
                default:
                    break
                }
                return
            }

            switch sender.state {
            case .began:
                panStartLocation = sender.location(in: view)
                configuration.onPanChanged(sender.translation(in: view), panStartLocation, size)
            case .changed:
                configuration.onPanChanged(sender.translation(in: view), panStartLocation, size)
            case .ended, .cancelled, .failed:
                configuration.onPanEnded(sender.translation(in: view), size)
            default:
                break
            }
        }
    }
}
