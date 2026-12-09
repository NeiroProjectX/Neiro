import SwiftUI

struct SubtitleModePicker: View {
    @Binding var showRaw: Bool

    var body: some View {
        HStack(spacing: 8) {
            ForEach([false, true], id: \.self) { raw in
                let isSelected = showRaw == raw
                Button { showRaw = raw } label: {
                    Text(raw ? "原文" : "正文")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isSelected ? Color.white : NeiroTheme.textPrimary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 36)
                        .background(
                            RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                                .fill(isSelected ? NeiroTheme.accentCrimson : NeiroTheme.controlFill)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier(raw ? "subtitles.mode.raw" : "subtitles.mode.body")
            }
        }
    }
}

struct SubtitleEncodingPicker: View {
    let encoding: SubtitleTextEncoding
    let onSelect: (SubtitleTextEncoding) -> Void
    @State private var isExpanded = false

    var body: some View {
        VStack(spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Text("文本编码")
                        .foregroundStyle(NeiroTheme.textSecondary)
                    Spacer(minLength: 8)
                    Text(encoding.shortDisplayName.neiroLocalized)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(1)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isExpanded ? NeiroTheme.accentText : NeiroTheme.textTertiary)
                }
                .font(.subheadline)
                .frame(minHeight: 44)
                .padding(.horizontal, 14)
                .neiroCardSurface(cornerRadius: 12)
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(isExpanded ? NeiroTheme.accentCrimson : NeiroTheme.hairline,
                                      lineWidth: isExpanded ? 1.0 : 0.8)
                        .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("subtitles.encoding")

            if isExpanded {
                SubtitleEncodingMatrix(encoding: encoding) { value in
                    onSelect(value)
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isExpanded = false
                    }
                }
                .padding(10)
                .neiroCardSurface(cornerRadius: 12)
                .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            }
        }
    }
}

/// 同一张预览卡片顶部的单行紧凑控制条（正文 / 原文 + 编码切换）。
struct SubtitleInlineModeEncodingBar: View {
    @Binding var showRaw: Bool
    let encoding: SubtitleTextEncoding
    @Binding var isEncodingExpanded: Bool
    var isEncodingDisabled: Bool = false

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 3) {
                modeTab(title: "正文", isRaw: false)
                modeTab(title: "原文", isRaw: true)
            }
            .padding(3)
            .background(NeiroTheme.controlFill,
                        in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))

            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    isEncodingExpanded.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Text("编码")
                        .foregroundStyle(NeiroTheme.textTertiary)
                    Text(LocalizedStringKey(encoding.shortDisplayName))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(1)
                    Image(systemName: isEncodingExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isEncodingExpanded ? NeiroTheme.accentText : NeiroTheme.textTertiary)
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(NeiroTheme.controlFill,
                            in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                        .strokeBorder(isEncodingExpanded ? NeiroTheme.accentCrimson : NeiroTheme.hairline,
                                      lineWidth: isEncodingExpanded ? 1.0 : 0.6)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isEncodingDisabled)
            .accessibilityIdentifier("subtitles.encoding")
        }
    }

    private func modeTab(title: LocalizedStringKey, isRaw: Bool) -> some View {
        let isSelected = showRaw == isRaw
        return Button {
            showRaw = isRaw
        } label: {
            Text(title)
                .font(.caption.weight(isSelected ? .bold : .semibold))
                .foregroundStyle(NeiroTheme.selectionForeground(isSelected))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .background(
                    isSelected ? NeiroTheme.accentCrimson : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(isRaw ? "subtitles.mode.raw" : "subtitles.mode.body")
    }
}

/// 编码 5 项按上 3 下 2 等宽铺满排布，消除次行尾部空白并保持与外卡一体融合。
struct SubtitleEncodingMatrix: View {
    let encoding: SubtitleTextEncoding
    let onSelect: (SubtitleTextEncoding) -> Void

    private let topRow = Array(SubtitleTextEncoding.allCases.prefix(3))
    private let bottomRow = Array(SubtitleTextEncoding.allCases.dropFirst(3))

    var body: some View {
        VStack(spacing: 6) {
            rowView(topRow)
            if !bottomRow.isEmpty {
                rowView(bottomRow)
            }
        }
    }

    private func rowView(_ items: [SubtitleTextEncoding]) -> some View {
        HStack(spacing: 6) {
            ForEach(items, id: \.self) { value in
                let isSelected = encoding == value
                Button {
                    onSelect(value)
                } label: {
                    Text(LocalizedStringKey(value.shortDisplayName))
                        .font(.caption.weight(isSelected ? .bold : .medium))
                        .foregroundStyle(NeiroTheme.selectionForeground(isSelected))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                        .frame(height: 32)
                        .background(
                            isSelected ? NeiroTheme.accentCrimson : NeiroTheme.controlFill,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityLabel(LocalizedStringKey(value.shortDisplayName))
            }
        }
    }
}
