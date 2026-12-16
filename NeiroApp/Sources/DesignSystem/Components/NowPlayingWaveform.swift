import SwiftUI

/// 用动态波形指示当前播放状态；暂停或减少动态效果时静置为高低错落的三竖条。
struct NowPlayingWaveform: View {
    var color: Color? = nil
    var isPlaying: Bool = true
    var barWidth: CGFloat = 3
    var spacing: CGFloat = 2.5
    var minHeight: CGFloat = 4
    var maxHeight: CGFloat = 15

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let resolvedColor = color ?? NeiroTheme.accentText
        if isPlaying && !reduceMotion {
            TimelineView(.animation) { timeline in
                barsRow(color: resolvedColor, time: timeline.date.timeIntervalSinceReferenceDate)
            }
            .accessibilityHidden(true)
        } else {
            barsRow(color: resolvedColor, time: nil)
                .opacity(0.82)
                .accessibilityHidden(true)
        }
    }

    private func barsRow(color: Color, time: TimeInterval?) -> some View {
        HStack(alignment: .center, spacing: spacing) {
            ForEach(0..<3, id: \.self) { i in
                RoundedRectangle(cornerRadius: barWidth * 0.5, style: .continuous)
                    .fill(color)
                    .frame(width: barWidth, height: barHeight(for: i, at: time))
            }
        }
        // 固定容器高度，避免波形高度变化撑动行高
        .frame(height: maxHeight)
    }

    private func barHeight(for index: Int, at time: TimeInterval?) -> CGFloat {
        let range = max(0, maxHeight - minHeight)
        guard let time else {
            let staticRatios: [CGFloat] = [0.22, 0.72, 0.42]
            return minHeight + range * staticRatios[index % staticRatios.count]
        }
        let phase = time * 3.2 + Double(index) * 0.7
        let normalized = 0.5 + 0.5 * sin(phase)
        return minHeight + range * normalized
    }
}
