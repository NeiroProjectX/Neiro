import SwiftUI

/// 用于受控暗色媒体底板的播放进度条，可由调用方指定强调色。
struct PlayerProgressBar: View {
    let progress: Double
    /// 已缓冲可播放到的比例（0…1）。小于已播放比例或为 0 时不画缓冲层。
    var bufferedProgress: Double = 0
    let tint: Color
    /// 当前封面取出的已播放段花色；空数组表示回退到 `tint` 单色。
    var playedPalette: ArtworkPlayedPalette = .empty
    var onPreviewProgress: ((Double?) -> Void)? = nil
    let onSeek: (Double) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var dragProgress: Double?
    @State private var isScrubbing = false
    @State private var scrubSession = TimelineScrubSession()
    @State private var smoothedProgress: Double = 0

    private let tapTolerance: CGFloat = 4
    private let verticalDismissTolerance: CGFloat = 12

    init(progress: Double, bufferedProgress: Double = 0,
         tint: Color = NeiroTheme.mediaPrimary,
         playedPalette: ArtworkPlayedPalette = .empty,
         onPreviewProgress: ((Double?) -> Void)? = nil,
         onSeek: @escaping (Double) -> Void) {
        self.progress = progress
        self.bufferedProgress = bufferedProgress
        self.tint = tint
        self.playedPalette = playedPalette
        self.onPreviewProgress = onPreviewProgress
        self.onSeek = onSeek
    }

    private var currentProgress: Double {
        min(max(0, dragProgress ?? smoothedProgress), 1)
    }

    /// 缓冲层颜色，固定采用独立中性灰。
    private var bufferColor: Color { NeiroTheme.bufferNeutral }
    /// 已播放段渐变：花色为空时返回 nil，回退 `tint` 单色。
    private var playedGradient: LinearGradient? {
        let stops = ArtworkColorExtractor.shared.playedGradientStops(playedPalette)
        guard !stops.isEmpty else { return nil }
        return LinearGradient(stops: stops, startPoint: .leading, endPoint: .trailing)
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let barHeight: CGFloat = 4
            let fillWidth = max(0, w * currentProgress)
            let pillFillWidth = PillProgressTrackGeometry.clampedWidth(
                rawWidth: fillWidth, trackWidth: w, trackHeight: barHeight
            )
            // 缓冲不会落后于已播放位置。
            let buffered = min(max(bufferedProgress, currentProgress), 1)
            let pillBufferedWidth = PillProgressTrackGeometry.clampedWidth(
                rawWidth: max(0, w * buffered), trackWidth: w, trackHeight: barHeight
            )
            ZStack(alignment: .leading) {
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: barHeight / 2, style: .continuous)
                        .fill(NeiroTheme.mediaPrimary.opacity(colorScheme == .dark ? 0.24 : 0.45))
                        .frame(height: barHeight)
                    // 缓冲层：介于底轨与已播放之间。
                    if pillBufferedWidth > pillFillWidth {
                        RoundedRectangle(cornerRadius: barHeight / 2, style: .continuous)
                            .fill(bufferColor)
                            .frame(width: pillBufferedWidth, height: barHeight)
                    }
                    // 已播放层：整条宽度铺设渐变并按已播放进度裁切圆角端帽。
                    if pillFillWidth > 0 {
                        playedFill
                            .frame(width: w, height: barHeight)
                            .mask(alignment: .leading) {
                                RoundedRectangle(cornerRadius: barHeight / 2, style: .continuous)
                                    .frame(width: pillFillWidth, height: barHeight)
                            }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: barHeight / 2, style: .continuous))
                Circle()
                    .fill(tint)
                    .overlay(Circle().strokeBorder(NeiroTheme.background, lineWidth: 1))
                    .frame(width: 12, height: 12)
                    .offset(x: min(max(0, w - 12), max(0, fillWidth - 6)))
            }
            .contentShape(Rectangle())
            // 捕获进度条水平拖拽与定位，支持垂直偏离轨道切入 0.5x / 0.25x 精细微调。
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in handleDragChanged(value, width: w) }
                    .onEnded { value in handleDragEnded(value, width: w) }
            )
            .onAppear {
                snapSmoothedProgress(to: progress)
            }
            .onChange(of: progress) { _, newValue in
                let clamped = min(max(0, newValue), 1)
                if isScrubbing || dragProgress != nil {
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
                onPreviewProgress?(nil)
            }
        }
        // 限制 GeometryReader 的高度，避免其占用父 VStack 的全部剩余空间。
        .frame(height: 22)
    }

    private func snapSmoothedProgress(to target: Double) {
        let clamped = min(max(0, target), 1)
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            smoothedProgress = clamped
        }
    }

    private func handleDragChanged(_ value: DragGesture.Value, width: CGFloat) {
        guard width > 0 else { return }
        if isScrubbing {
            let result = scrubSession.update(location: value.location, width: width)
            if result.precisionChanged {
                TimelineScrubHaptics.notifyPrecisionChanged()
            }
            dragProgress = result.ratio
            onPreviewProgress?(result.ratio)
            return
        }
        let horizontal = abs(value.translation.width)
        let vertical = abs(value.translation.height)
        if vertical > verticalDismissTolerance, vertical > horizontal {
            return
        }
        if horizontal >= tapTolerance {
            isScrubbing = true
            TimelineScrubHaptics.prepare()
            let initial = min(max(0, Double(value.location.x / width)), 1)
            scrubSession.begin(at: CGPoint(x: value.location.x, y: value.startLocation.y), initialRatio: initial)
            dragProgress = scrubSession.ratio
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
            onPreviewProgress?(nil)
            onSeek(result.ratio)
            return
        }
        let horizontal = abs(value.translation.width)
        let vertical = abs(value.translation.height)
        if vertical > verticalDismissTolerance, vertical > horizontal {
            return
        }
        let p = min(max(0, Double(value.location.x / width)), 1)
        dragProgress = nil
        onPreviewProgress?(nil)
        onSeek(p)
    }

    /// 已播放填充：有花色时用横向多色渐变，否则退回强调色单色。
    @ViewBuilder
    private var playedFill: some View {
        if let playedGradient {
            Rectangle().fill(playedGradient)
        } else {
            Rectangle().fill(tint)
        }
    }
}
