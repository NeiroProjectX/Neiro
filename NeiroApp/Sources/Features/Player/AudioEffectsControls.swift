import SwiftUI

enum AudioEffectsFormatting {
    static func speed(_ value: Float, suffix: String = "x") -> String {
        String(format: "%.3g", value) + suffix
    }

    static func decibels(_ value: Float) -> String {
        value == 0 ? "0 dB" : String(format: "%+.1f dB", value)
    }

    static func frequency(_ hertz: Double) -> String {
        hertz >= 1_000 ? String(format: "%g kHz", hertz / 1_000) : String(format: "%g Hz", hertz)
    }

    /// 方位文案按应用内语言拼接；数字与百分号与语言无关。
    static func balance(_ value: Float) -> String {
        guard abs(value) >= 0.005 else { return NeiroLocalization.string("居中") }
        let side = NeiroLocalization.string(value < 0 ? "偏左" : "偏右")
        return "\(side) \(Int((abs(value) * 100).rounded()))%"
    }

    /// 界面文案；唯一消费点是 `AudioEffectChoice.title`，用 `LocalizedStringKey` 才会查表翻译。
    static func channelTitle(_ mode: ChannelMode) -> LocalizedStringKey {
        switch mode {
        case .normal: return "立体声"
        case .swap: return "左右互换"
        case .leftOnly: return "左源双耳"
        case .rightOnly: return "右源双耳"
        case .mono: return "单声道"
        }
    }

    /// 声道说明：调用方是 `.accessibilityHint(String)`，先在这里解析。
    static func channelDetail(_ mode: ChannelMode) -> String {
        switch mode {
        case .normal: return NeiroLocalization.string("保留原始左右声道")
        case .swap: return NeiroLocalization.string("交换左右声道")
        case .leftOnly: return NeiroLocalization.string("双耳播放左声道 可调左右平衡")
        case .rightOnly: return NeiroLocalization.string("双耳播放右声道 可调左右平衡")
        case .mono: return NeiroLocalization.string("左右声道平均混合后双耳播放")
        }
    }
}

/// 音效参数卡片，提供标题、控件分组与底部说明。
struct AudioEffectCard<Content: View>: View {
    var title: LocalizedStringKey? = nil
    var symbol: String? = nil
    var footer: LocalizedStringKey? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            if let title {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
            }
            content()
            if let footer { AudioEffectFooter(text: footer) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .neiroCardSurface(cornerRadius: 12)
    }
}

/// 标题栏右侧克制小号主题按钮，垂直高度紧贴标题文本，不向上下突出。
struct AudioEffectInlineActionButton: View {
    let title: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(NeiroTheme.accentCrimson)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 音效卡片的补充说明，随动态字号换行而不压缩文字。
struct AudioEffectFooter: View {
    let text: LocalizedStringKey

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(NeiroTheme.textSecondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
    }
}

/// 音效模式选项，保留选择状态和无障碍选中语义。
struct AudioEffectChoice: View {
    let title: LocalizedStringKey
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(selected ? Color.white : NeiroTheme.textPrimary)
                .padding(.horizontal, 4)
                .padding(.vertical, 3)
                .frame(maxWidth: .infinity, minHeight: 28)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(selected ? NeiroTheme.accentCrimson : NeiroTheme.controlFill)
                )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// 连续音效参数编辑器，吸附反馈仅由原生拖动捕获事件驱动。
///
/// 四个文案参数都是 `String`（调用方常传格式化值），在边界统一解析；
/// 对数值/已解析文本幂等。
struct AudioEffectAdjustment: View {
    let title: String
    var showsTitle = true
    var showsHeader = true
    @Binding var value: Float
    let range: ClosedRange<Float>
    let step: Float
    let valueLabel: String
    let lowerLabel: String
    let upperLabel: String
    let detents: [Float]
    var onValueChanged: ((Float, Bool) -> Void)? = nil
    @State private var detentFeedbackID = 0
    @State private var isEditing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var sliderValue: Binding<Float> {
        Binding(
            get: { value },
            set: { next in
                if let onValueChanged {
                    onValueChanged(next, !isEditing)
                } else {
                    value = next
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if showsHeader {
                HStack {
                    if showsTitle {
                        Text(title.neiroLocalized)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(NeiroTheme.textSecondary)
                    }
                    Spacer()
                    Text(valueLabel.neiroLocalized)
                        .font(.system(size: 16, weight: .semibold, design: .monospaced))
                        .foregroundStyle(NeiroTheme.textPrimary)
                }
            }
            NeiroAudioEffectSlider(value: sliderValue, range: range, step: step, detents: detents,
                                   title: title.neiroLocalized, valueLabel: valueLabel.neiroLocalized,
                                   onDetentCapture: { _ in detentFeedbackID += 1 },
                                   onEditingChanged: { editing in
                                       isEditing = editing
                                       if !editing { onValueChanged?(value, true) }
                                   })
                .frame(minHeight: 38)
            HStack {
                Text(lowerLabel.neiroLocalized)
                Spacer()
                Text(upperLabel.neiroLocalized)
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(NeiroTheme.textSecondary)
            .accessibilityHidden(true)
        }
        .sensoryFeedback(.selection, trigger: detentFeedbackID) { _, _ in
            InteractionPreferences.isHapticFeedbackEnabled()
        }
    }
}

/// 音效确认按钮样式，可见底色与最小触摸区域独立布局。
struct AudioEffectConfirmButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(NeiroTheme.accentCrimson,
                        in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))
            .opacity(configuration.isPressed ? 0.85 : 1)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }
}

/// 展示频段目标增益及当前音源的频段可用性。
struct AudioEQBandChoice: View {
    let frequency: String
    let gainDB: Float
    let selected: Bool
    let available: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Text(frequency)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Text(AudioEffectsFormatting.decibels(gainDB))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if !available {
                    Text("不支持").font(.system(size: 8.5))
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 2)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 38)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(selected ? NeiroTheme.accentCrimson : NeiroTheme.controlFill)
            )
            .foregroundStyle(selected ? Color.white : NeiroTheme.textPrimary)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(format: NeiroLocalization.string("%@ 频段"), frequency))
        .accessibilityValue(AudioEffectsFormatting.decibels(gainDB)
                            + (available ? "" : NeiroLocalization.string("，当前音源不支持")))
        .accessibilityHint(NeiroLocalization.string("选择后可在下方调节"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
