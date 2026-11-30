import SwiftUI

/// 用动态波形指示当前播放状态。
struct NowPlayingWaveform: View {
    var color: Color? = nil
    var barWidth: CGFloat = 3
    var spacing: CGFloat = 2.5
    var minHeight: CGFloat = 4
    var maxHeight: CGFloat = 15

    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: spacing) {
                ForEach(0..<3, id: \.self) { i in
                    let phase = t * 3.2 + Double(i) * 0.7
                    let normalized = 0.5 + 0.5 * sin(phase)
                    let h = minHeight + (maxHeight - minHeight) * normalized
                    Capsule()
                        .fill(color ?? NeiroTheme.accentText)
                        .frame(width: barWidth, height: h)
                }
            }
            // 固定容器高度，避免波形高度变化撑动行高
            .frame(height: maxHeight)
        }
        .accessibilityHidden(true)
    }
}
