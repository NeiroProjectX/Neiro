import SwiftUI

// MARK: - A-B 循环时间轴 UI

/// A-B 循环选区状态：依次选取两个端点后启用循环，并允许拖动微调。
enum ABLoopUIState: Equatable {
    case idle
    case selectingFirst
    case selectingSecond
    case looping
}

/// 支持端点选择、区间微调与播放定位的 A-B 循环时间轴。
/// 通过编辑回调暂停引擎的边界跳转，避免与用户拖动冲突；VoiceOver 使用起止时间语义。
struct ABLoopTimelineView: View {
    /// 当前进度 0...1。
    let progress: Double
    /// 已缓冲可播放到的比例（0…1）；用于在轨道上画缓冲层。
    let bufferedProgress: Double
    /// 总时长（秒）。<=0 视为未知。
    let duration: Double
    let uiState: ABLoopUIState
    /// 已激活区间（归一化 0...1 比例）。nil 表示无激活区间（选择模式或 idle）。
    let sliceRatio: (start: Double, end: Double)?
    /// 服务侧 authoritative 整数区间；VoiceOver 端点调整直接以此为唯一真相。
    let authoritativeSlice: Slice?
    /// 外部清空/切轨 reset token。只在 token 变化时清理 gesture state，
    /// 覆盖 UI 已 idle 但内部仍残留 scrubbingTrack/dragRatio 的场景。
    let gestureResetID: Int
    let pendingEndpointRatio: Double?
    let accentColor: Color
    let trackColor: Color
    /// 当前封面取出的已播放段花色；空表示没有可用封面色，回退到 `trackColor` 单色。
    let playedPalette: ArtworkPlayedPalette
    /// 进度 seek 回调（拖动松手或 Tap 选择端点时触发）。
    let onSeek: (Double) -> Void
    let onTapSelect: (Double) -> Void
    let onDragEndpoint: (SliceLoopEndpoint, Double) -> Void
    /// 拖动状态变化（true=开始拖动，false=结束），用于引擎 userScrubbing。
    let onEditingChange: (Bool) -> Void
    /// 端点拖动松手回调，供服务在 B 已被拖到当前位置后方时做越界校准。
    let onEndpointDragEnded: () -> Void
    /// 拖动期间实时预览进度（0...1）；结束或取消时回传 nil，供时间标签同步刷新。
    let onPreviewProgress: ((Double?) -> Void)?


    init(
        progress: Double,
        duration: Double,
        uiState: ABLoopUIState,
        sliceRatio: (start: Double, end: Double)?,
        onSeek: @escaping (Double) -> Void,
        onTapSelect: @escaping (Double) -> Void,
        onDragEndpoint: @escaping (SliceLoopEndpoint, Double) -> Void,
        onEditingChange: @escaping (Bool) -> Void,
        authoritativeSlice: Slice? = nil,
        accentColor: Color? = nil,
        trackColor: Color = NeiroTheme.mediaPrimary,
        bufferedProgress: Double = 0,
        playedPalette: ArtworkPlayedPalette = .empty,
        gestureResetID: Int = 0,
        pendingEndpointRatio: Double? = nil,
        onEndpointDragEnded: @escaping () -> Void = {},
        onPreviewProgress: ((Double?) -> Void)? = nil
    ) {
        self.progress = progress
        self.bufferedProgress = bufferedProgress
        self.duration = duration
        self.uiState = uiState
        self.sliceRatio = sliceRatio
        self.authoritativeSlice = authoritativeSlice
        self.gestureResetID = gestureResetID
        self.accentColor = accentColor ?? NeiroTheme.accentCrimson
        self.trackColor = trackColor
        self.playedPalette = playedPalette
        self.pendingEndpointRatio = pendingEndpointRatio
        self.onSeek = onSeek
        self.onTapSelect = onTapSelect
        self.onDragEndpoint = onDragEndpoint
        self.onEditingChange = onEditingChange
        self.onEndpointDragEnded = onEndpointDragEnded
        self.onPreviewProgress = onPreviewProgress
    }

    @Environment(\.colorScheme) private var colorScheme
    @State private var dragRatio: Double?
    @State private var draggingEndpoint: SliceLoopEndpoint?
    @State private var scrubbingTrack: Bool = false
    @State private var scrubSession = TimelineScrubSession()
    @State private var smoothedProgress: Double = 0

    // MARK: - 布局常量
    private let idleTrackHeight: CGFloat = 5
    private let emphasizedTrackHeight: CGFloat = 8.5
    /// A-B 循环区间高亮层高度。
    private let loopHighlightHeight: CGFloat = 11
    /// 端点标记指示条宽度。
    private let endpointHandleWidth: CGFloat = 3

    private var isTrackEmphasized: Bool {
        scrubbingTrack || draggingEndpoint != nil || sliceRatio != nil
    }

    private var targetTrackHeight: CGFloat {
        isTrackEmphasized ? emphasizedTrackHeight : idleTrackHeight
    }

    /// 缓冲层颜色，采用独立中性灰以清晰区分已播放段。
    private var bufferColor: Color { NeiroTheme.bufferNeutral }
    /// 已播放段渐变：封面花色为空时返回 nil，调用方回退 `trackColor` 单色。
    /// 停靠点与轨道宽度无关（位置是 0…1 的比例），因此这里不需要宽度参数。
    private var playedGradient: Gradient? {
        let stops = ArtworkColorExtractor.shared.playedGradientStops(playedPalette)
        return stops.isEmpty ? nil : Gradient(stops: stops)
    }
    private let endpointHitTotalWidth: CGFloat = 40
    private let interactionHeight: CGFloat = 36
    private let trackVisualHeight: CGFloat = 22
    private let endpointAccessibilityHeight: CGFloat = 36

    private var currentProgress: Double {
        let base = dragRatio ?? smoothedProgress
        let raw = min(max(0, base), 1)
        guard let sliceRatio else { return raw }
        return min(max(raw, sliceRatio.start), sliceRatio.end)
    }

    private func ratio(at x: CGFloat, width: CGFloat) -> Double {
        guard width > 0 else { return 0 }
        return min(max(0, Double(x / width)), 1)
    }

    var body: some View {
        // 将无障碍语义直接附于交互区域，避免额外布局行超过固定高度。
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                timelineCanvas(width: w)
                pendingEndpointTick(width: w)
                endpointHandles(width: w)
            }
            .frame(width: w, height: interactionHeight)
            .contentShape(Rectangle())
            // 时间轴交互区域：捕获水平拖拽与端点调节。
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in handleDragChanged(value, width: w) }
                    .onEnded { value in handleDragEnded(value, width: w) }
            )
            // idle/selecting 整体时间轴状态挂在 ZStack；looping 时端点各自独立 adjustable。
            .accessibilityElement(children: .contain)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(accessibilityValue)
        }
        .frame(height: interactionHeight)
        // 外部状态切换（切轨/服务清空/looping→idle）取消当前手势时，统一释放本地 gesture state。
        // 同一 gesture 的 body 重算不会触发此 onChange，因此不会反复清理。
        .onAppear {
            snapSmoothedProgress(to: progress)
        }
        .onChange(of: progress) { _, newValue in
            advanceSmoothedProgress(to: newValue)
        }
        .onChange(of: dragRatio) { _, newDrag in
            guard let newDrag else { return }
            snapSmoothedProgress(to: newDrag)
        }
        .onChange(of: uiState) { _, _ in
            resetGestureState()
        }
        .onChange(of: gestureResetID) { _, _ in
            // 外部 service reset 即使不改变 uiState（例如 idle→idle）也必须清理内部手势状态。
            resetGestureState()
            snapSmoothedProgress(to: progress)
        }
        .onDisappear {
            resetGestureState()
        }
    }

    private func snapSmoothedProgress(to target: Double) {
        let clamped = min(max(0, target), 1)
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            smoothedProgress = clamped
        }
    }

    private func advanceSmoothedProgress(to target: Double) {
        let clamped = min(max(0, target), 1)
        if scrubbingTrack || draggingEndpoint != nil || dragRatio != nil {
            snapSmoothedProgress(to: clamped)
            return
        }
        if PillProgressTrackGeometry.isSmallContinuousAdvance(
            from: smoothedProgress,
            to: clamped,
            duration: duration > 0 ? duration : nil
        ) {
            withAnimation(.linear(duration: 0.48)) {
                smoothedProgress = clamped
            }
        } else {
            snapSmoothedProgress(to: clamped)
        }
    }

    /// 统一清理端点拖动、普通 scrubbing 与预览 ratio。
    /// 若服务仍处于 userScrubbing，先发送 false，并在端点拖动被取消时触发收尾校准。
    private func resetGestureState() {
        let wasDraggingEndpoint = draggingEndpoint != nil
        if wasDraggingEndpoint || scrubbingTrack {
            onEditingChange(false)
        }
        draggingEndpoint = nil
        scrubbingTrack = false
        dragRatio = nil
        scrubSession.reset()
        onPreviewProgress?(nil)
        if wasDraggingEndpoint {
            onEndpointDragEnded()
        }
    }

    // MARK: - Canvas 直线进度绘制

    @ViewBuilder
    private func timelineCanvas(width: CGFloat) -> some View {
        TimelineAnimatableCanvas(
            trackWidth: max(0, width),
            trackHeight: targetTrackHeight,
            loopHighlightHeight: loopHighlightHeight,
            currentProgress: currentProgress,
            bufferedProgress: bufferedProgress,
            sliceRatio: sliceRatio,
            accentColor: accentColor,
            trackColor: trackColor,
            bufferColor: bufferColor,
            playedGradient: playedGradient,
            isDark: colorScheme == .dark
        )
        .frame(height: trackVisualHeight)
        .animation(.easeOut(duration: 0.16), value: isTrackEmphasized)
        .accessibilityHidden(true)
    }

    // MARK: - 端点标记

    /// 待定端点：区间还没有第二个端点，需要一个可见标记指出"第一点在哪"。
    @ViewBuilder
    private func pendingEndpointTick(width: CGFloat) -> some View {
        if uiState == .selectingSecond, let ratio = pendingEndpointRatio {
            RoundedRectangle(cornerRadius: endpointHandleWidth / 2)
                .fill(accentColor)
                .frame(width: endpointHandleWidth, height: loopHighlightHeight)
                .frame(width: endpointHitTotalWidth, height: endpointAccessibilityHeight)
                .offset(x: CGFloat(ratio) * width - endpointHitTotalWidth / 2)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// 循环激活区间的交互端点，提供触控热区与无障碍语义。
    @ViewBuilder
    private func endpointHandles(width: CGFloat) -> some View {
        if let slice = sliceRatio {
            endpointHandle(endpoint: .start, ratio: slice.start, width: width)
            endpointHandle(endpoint: .end, ratio: slice.end, width: width)
        }
    }

    @ViewBuilder
    private func endpointHandle(endpoint: SliceLoopEndpoint, ratio: Double, width: CGFloat) -> some View {
        let x = CGFloat(ratio) * width
        Color.clear
            .frame(width: endpointHitTotalWidth, height: endpointAccessibilityHeight)
            .contentShape(Rectangle())
            .offset(x: x - endpointHitTotalWidth / 2)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(endpoint == .start ? "起点" : "终点")
            .accessibilityValue(endpointAccessibilityValue(ratio: ratio))
            .accessibilityAdjustableAction { direction in
                // VoiceOver 必须使用服务侧 authoritative integer Slice，不能从 ratio 重建端点，
                // 避免长音轨/重复调整的毫秒舍入漂移。
                guard let slice = authoritativeSlice,
                      let durationMs = SliceLoopTime.milliseconds(from: duration) else { return }
                let currentMs = endpoint == .start ? slice.startMs : slice.endMs
                let stepMs = SliceLoopEndpointPolicy.accessibilityStepMs(durationMs: durationMs)
                let deltaMs: Int64
                switch direction {
                case .increment:
                    deltaMs = stepMs
                case .decrement:
                    deltaMs = -stepMs
                @unknown default:
                    return
                }
                let requestedMs = currentMs + deltaMs
                let policyEndpoint: SliceLoopEndpoint = endpoint == .start ? .start : .end
                let adjustedMs = SliceLoopEndpointPolicy.clampedPositionMs(
                    endpoint: policyEndpoint,
                    requestedMs: requestedMs,
                    activeSlice: slice,
                    durationMs: durationMs)
                onEditingChange(true)
                onDragEndpoint(endpoint, Double(adjustedMs) / Double(durationMs))
                onEditingChange(false)
                onEndpointDragEnded()
            }
    }

    private func endpointAccessibilityValue(ratio: Double) -> String {
        guard duration > 0, duration.isFinite else { return "时长未知" }
        return String(format: "%.1f 秒，可使用增减动作调整", min(max(0, ratio), 1) * duration)
    }

    // MARK: - 手势处理

    private let tapTolerance: CGFloat = 4
    /// 纵向位移占优即视为页面级收起手势，时间轴不消费该手势。
    private let verticalDismissTolerance: CGFloat = 12

    private var activeScrubRange: ClosedRange<Double> {
        guard let sliceRatio else { return 0...1 }
        return sliceRatio.start...max(sliceRatio.start, sliceRatio.end)
    }

    /// 循环激活时优先命中起止端点，其余状态下进入轨道位置拖动或点选。
    /// 已进入拖动后再垂直拉离轨道时切换精细速率档位（0.5x / 0.25x），不再触发页面收起取消。
    private func handleDragChanged(_ value: DragGesture.Value, width: CGFloat) {
        if let endpoint = draggingEndpoint {
            let result = scrubSession.update(location: value.location, width: width)
            if result.precisionChanged {
                TimelineScrubHaptics.notifyPrecisionChanged()
            }
            onDragEndpoint(endpoint, result.ratio)
            return
        }
        guard uiState == .idle || uiState == .looping else { return }
        // 已进入普通 scrubbing 后保持该手势身份，不能被后续端点命中重新抢占。
        if scrubbingTrack {
            let result = scrubSession.update(location: value.location, width: width, range: activeScrubRange)
            if result.precisionChanged {
                TimelineScrubHaptics.notifyPrecisionChanged()
            }
            dragRatio = result.ratio
            onPreviewProgress?(result.ratio)
            return
        }
        // 循环激活状态下优先判定端点命中。
        if let slice = sliceRatio {
            let startPx = CGFloat(slice.start) * width
            let endPx = CGFloat(slice.end) * width
            let half = endpointHitTotalWidth / 2
            if let hit = SliceLoopEndpointHitPolicy.hitEndpoint(
                touchX: value.startLocation.x,
                startPx: startPx,
                endPx: endPx,
                hitHalfWidth: half) {
                draggingEndpoint = hit
                TimelineScrubHaptics.prepare()
                let initial = hit == .start ? slice.start : slice.end
                scrubSession.begin(at: CGPoint(x: value.location.x, y: value.startLocation.y), initialRatio: initial)
                onEditingChange(true)
                onDragEndpoint(hit, initial)
                return
            }
        }
        let translation = abs(value.translation.width)
        let verticalTranslation = abs(value.translation.height)
        // 尚未进入 scrubbing 前纵向占优即判定为页面级手势：不消费，避免锁住全屏下滑收起。
        if verticalTranslation > verticalDismissTolerance, verticalTranslation > translation {
            return
        }
        if translation >= tapTolerance, !scrubbingTrack {
            scrubbingTrack = true
            TimelineScrubHaptics.prepare()
            let initial = ratio(at: value.location.x, width: width)
            scrubSession.begin(
                at: CGPoint(x: value.location.x, y: value.startLocation.y),
                initialRatio: initial,
                range: activeScrubRange
            )
            dragRatio = scrubSession.ratio
            onPreviewProgress?(scrubSession.ratio)
            onEditingChange(true)
        }
    }

    private func handleDragEnded(_ value: DragGesture.Value, width: CGFloat) {
        let translation = abs(value.translation.width)
        let verticalTranslation = abs(value.translation.height)
        let totalWidth = width
        // 端点拖动结束：先结束 scrubbing，再触发越界校准（B 可能已在当前 position 后方）。
        if draggingEndpoint != nil {
            draggingEndpoint = nil
            scrubSession.reset()
            onEditingChange(false)
            onEndpointDragEnded()
            return
        }
        // 进度条本体拖动松手 seek：已激活拖拽时纵滑微调同样在松手时提交，避免垂直进精细档后松手误取消。
        if scrubbingTrack {
            let result = scrubSession.update(location: value.location, width: totalWidth, range: activeScrubRange)
            dragRatio = nil
            scrubbingTrack = false
            scrubSession.reset()
            onPreviewProgress?(nil)
            onEditingChange(false)
            onSeek(result.ratio)
            return
        }
        // 纵向位移占优：这是全屏收起等页面手势，时间轴不参与，避免被判为轻点而误跳播。
        if verticalTranslation > verticalDismissTolerance, verticalTranslation > translation {
            return
        }
        // 小位移 → Tap 优先。
        if translation < tapTolerance {
            if uiState == .selectingFirst || uiState == .selectingSecond {
                let r = ratio(at: value.location.x, width: totalWidth)
                onTapSelect(r)
            } else if uiState == .idle || uiState == .looping {
                let p = ratio(at: value.location.x, width: totalWidth)
                onSeek(p)
            }
            return
        }
    }

    // MARK: - 无障碍

    private var accessibilityLabel: String {
        switch uiState {
        case .idle:
            return "选择循环区间"
        case .selectingFirst:
            return "正在选择循环区间，尚未选择端点"
        case .selectingSecond:
            return "正在选择循环区间，已选择一个端点"
        case .looping:
            return "区间循环中，轻点取消"
        }
    }

    private var accessibilityValue: String {
        guard duration > 0 else { return "时长未知" }
        let pos = currentProgress * duration
        return String(format: "当前位置 %.1f 秒，总时长 %.1f 秒", pos, duration)
    }
}

/// 胶囊型细条进度几何与连续推进判定工具，消除极小进度在左圆弧端产生的锐利竖切边。
enum PillProgressTrackGeometry {
    static func clampedWidth(rawWidth: CGFloat, trackWidth: CGFloat, trackHeight: CGFloat) -> CGFloat {
        guard trackWidth > 0, trackHeight > 0, rawWidth > 0 else { return 0 }
        return min(trackWidth, max(trackHeight, rawWidth))
    }

    static func pillRect(rawWidth: CGFloat, trackWidth: CGFloat, trackHeight: CGFloat, midY: CGFloat) -> CGRect {
        let width = clampedWidth(rawWidth: rawWidth, trackWidth: trackWidth, trackHeight: trackHeight)
        guard width > 0 else { return .zero }
        return CGRect(x: 0, y: midY - trackHeight / 2, width: width, height: trackHeight)
    }

    static func isSmallContinuousAdvance(from previous: Double, to current: Double, duration: Double?) -> Bool {
        let delta = current - previous
        guard delta > 0 else { return false }
        let threshold = duration.map { max(0.02, 2.5 / max($0, 1)) } ?? 0.02
        return delta <= threshold
    }
}

/// 使流线进度条在按下拖动、A-B 循环切换与连续播放推进时按帧平滑插值。
private struct TimelineAnimatableCanvas: View, Animatable {
    let trackWidth: CGFloat
    var trackHeight: CGFloat
    let loopHighlightHeight: CGFloat
    var currentProgress: Double
    let bufferedProgress: Double
    let sliceRatio: (start: Double, end: Double)?
    let accentColor: Color
    let trackColor: Color
    let bufferColor: Color
    let playedGradient: Gradient?
    let isDark: Bool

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
            let outerRect = CGRect(x: 0, y: midY - trackHeight / 2, width: max(0, trackWidth), height: trackHeight)
            let outerPath = Path(roundedRect: outerRect, cornerRadius: trackHeight / 2)

            if trackWidth > 0 {
                ctx.fill(outerPath, with: .color(trackColor.opacity(isDark ? 0.24 : 0.45)))
            }
            ctx.drawLayer { layer in
                layer.clip(to: outerPath)
                if bufferedPx > 0 {
                    let bufferedRect = PillProgressTrackGeometry.pillRect(
                        rawWidth: bufferedPx, trackWidth: trackWidth, trackHeight: trackHeight, midY: midY
                    )
                    if !bufferedRect.isEmpty {
                        layer.fill(Path(roundedRect: bufferedRect, cornerRadius: trackHeight / 2),
                                   with: .color(bufferColor))
                    }
                }
                if progressPx > 0 {
                    let playedRect = PillProgressTrackGeometry.pillRect(
                        rawWidth: progressPx, trackWidth: trackWidth, trackHeight: trackHeight, midY: midY
                    )
                    if !playedRect.isEmpty {
                        let path = Path(roundedRect: playedRect, cornerRadius: trackHeight / 2)
                        if let playedGradient {
                            layer.fill(path, with: .linearGradient(playedGradient, startPoint: .zero,
                                                                   endPoint: CGPoint(x: playedRect.maxX, y: 0)))
                        } else {
                            layer.fill(path, with: .color(trackColor))
                        }
                    }
                }
            }

            guard let slice = sliceRatio else { return }
            let start = min(max(slice.start, 0), 1)
            let end = min(max(slice.end, start), 1)
            let startPx = CGFloat(start) * trackWidth
            let endPx = CGFloat(end) * trackWidth
            let highlightRect = CGRect(x: startPx, y: midY - loopHighlightHeight / 2,
                                       width: max(0, endPx - startPx),
                                       height: loopHighlightHeight)
            if highlightRect.width > 0 {
                let capsule = Path(roundedRect: highlightRect, cornerRadius: loopHighlightHeight / 2)
                ctx.fill(capsule, with: .color(accentColor.opacity(isDark ? 0.28 : 0.22)))
                ctx.stroke(capsule, with: .color(accentColor.opacity(isDark ? 0.72 : 0.5)), lineWidth: 1)
            }
        }
    }
}
