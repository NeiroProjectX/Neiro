import SwiftUI

/// 按档位等距排列的播放速度步进模型。
struct AudioPlaybackSpeedScale {
    let speeds: [Float]

    init(speeds: [Float]) {
        precondition(speeds.count > 1 && speeds.allSatisfy { $0.isFinite })
        precondition(zip(speeds, speeds.dropFirst()).allSatisfy { pair in pair.0 < pair.1 })
        self.speeds = speeds
    }

    var range: ClosedRange<Double> { 0...Double(speeds.count - 1) }

    func index(for speed: Float) -> Int {
        precondition(speed.isFinite)
        return speeds.indices.min { abs(speeds[$0] - speed) < abs(speeds[$1] - speed) }!
    }

    func speed(at position: Double) -> Float {
        precondition(position.isFinite)
        let bounded = min(max(position, range.lowerBound), range.upperBound)
        return speeds[Int(bounded.rounded())]
    }
}

/// 播放速度档位选择滑条，仅在跨入新档位时提交更新。
struct AudioPlaybackSpeedSlider: View {
    @Binding var speed: Float
    let speeds: [Float]
    var showsValueHeader = true
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var scale: AudioPlaybackSpeedScale { AudioPlaybackSpeedScale(speeds: speeds) }
    private var position: Binding<Double> {
        Binding(
            get: { Double(scale.index(for: speed)) },
            set: { position in
                let nextSpeed = scale.speed(at: position)
                guard nextSpeed != speed else { return }
                speed = nextSpeed
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if showsValueHeader {
                Text(label(for: speed))
                    .font(.title2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .accessibilityHidden(true)
            }
            Slider(value: position, in: scale.range, step: 1)
                .tint(NeiroTheme.accentCrimson)
                .frame(minHeight: 44)
                .accessibilityLabel("播放速度")
                .accessibilityValue(String(format: NeiroLocalization.string("%@ 倍速"), AudioEffectsFormatting.speed(speed, suffix: "")))
                .accessibilityHint("向上或向下轻扫，切换到相邻速度档位")
            tickMarks
                .accessibilityHidden(true)
        }
    }

    private var tickMarks: some View {
        GeometryReader { geometry in
            ForEach(speeds.indices, id: \.self) { index in
                VStack(spacing: 4) {
                    Circle()
                        .fill(index == scale.index(for: speed) ? NeiroTheme.accentCrimson : NeiroTheme.textTertiary)
                        .frame(width: 4, height: 4)
                    if !dynamicTypeSize.isAccessibilitySize {
                        Text(label(for: speeds[index]))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(NeiroTheme.textSecondary)
                    }
                }
                .fixedSize()
                // 原生滑条的端点位于拇指中心，刻度与端点保持相同留白。
                .position(x: 14 + max(0, geometry.size.width - 28) * CGFloat(index) / CGFloat(speeds.count - 1),
                          y: dynamicTypeSize.isAccessibilitySize ? 2 : 12)
            }
        }
        .frame(height: dynamicTypeSize.isAccessibilitySize ? 4 : 30)
    }

    private func label(for value: Float) -> String {
        value.rounded() == value ? String(format: "%.1fx", value) : AudioEffectsFormatting.speed(value)
    }
}
