import SwiftUI
import UIKit

/// 外观模式与主题颜色选择，修改即时应用。
struct ColorModeView: View {
    @Environment(AppearanceSettings.self) private var appearance
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.dismiss) private var dismiss
    @State private var colorError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
                appearanceSelector
                presetSelector
                customColorSelector
                if let colorError {
                    Text(colorError.neiroLocalized).font(.caption).foregroundStyle(NeiroTheme.dangerText)
                }
            }
            .padding(.horizontal, 20)
            .miniPlayerContentPadding()
        }
        .scrollBounceBehavior(.basedOnSize)
        .transparentHeader(.secondary, NeiroLocalization.string("颜色模式")) { dismiss() }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
    }

    private var appearanceSelector: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("外观")
            HStack(spacing: 10) {
                ForEach(AppColorMode.allCases) { mode in
                    let selected = appearance.mode == mode
                    Button { appearance.setMode(mode) } label: {
                        Label(mode.title, systemImage: appearanceSymbol(mode))
                            .symbolVariant(.none)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(NeiroTheme.selectionForeground(selected))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(NeiroTheme.selectionFill(selected),
                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private func appearanceSymbol(_ mode: AppColorMode) -> String {
        switch mode {
        case .system: "circle.lefthalf.filled"
        case .dark: SettingsSymbol.darkMode.systemName
        case .light: SettingsSymbol.lightMode.systemName
        }
    }

    private var presetSelector: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("主色")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 120 : 58),
                                        spacing: 12, alignment: .center)], spacing: 18) {
                ForEach(AppAccent.allCases) { accent in
                    if let rgb = accent.originRGB {
                        accentOption(accent, rgb: rgb)
                    }
                }
            }
            .padding(18)
            .neiroCardSurface(cornerRadius: 18)
        }
    }

    private func accentOption(_ accent: AppAccent, rgb: UInt32) -> some View {
        let selected = appearance.accent == accent
        return Button {
            appearance.setAccent(accent)
            colorError = nil
        } label: {
            VStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(color(rgb))
                    .frame(width: 46, height: 32)
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(selected ? .white : NeiroTheme.hairline, lineWidth: selected ? 2 : 0.5)
                    }
                    .overlay {
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.3), radius: 1, y: 1)
                        }
                    }
                    .shadow(color: .black.opacity(selected ? 0.18 : 0.04), radius: selected ? 5 : 2, y: 2)
                    .accessibilityHidden(true)
                Text(accent.title)
                    .font(.caption.weight(selected ? .bold : .regular))
                    .foregroundStyle(selected ? NeiroTheme.textPrimary : NeiroTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(accent.title))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var customColorSelector: some View {
        let selected = appearance.accent == .custom
        return VStack(alignment: .leading, spacing: 12) {
            sectionTitle("自定义")
            HStack(spacing: 12) {
                Button {
                    appearance.setAccent(.custom)
                    colorError = nil
                } label: {
                    HStack(spacing: 10) {
                        colorSample(appearance.customRGB)
                        Text(hex(appearance.customRGB))
                            .font(.body.monospaced().weight(.medium))
                            .foregroundStyle(NeiroTheme.textPrimary)
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .opacity(selected ? 1 : 0)
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NeiroLocalization.string("使用自定义颜色"))
                .accessibilityAddTraits(selected ? .isSelected : [])
                ColorPicker("选取颜色", selection: Binding(
                    get: { color(appearance.customRGB) }, set: setCustomColor
                ), supportsOpacity: false)
                .labelsHidden()
                .frame(width: 44, height: 44)
                .accessibilityLabel(NeiroLocalization.string("选取自定义颜色"))
            }
            .padding(14)
            .neiroCardSurface(cornerRadius: 14)
        }
    }

    private func colorSample(_ rgb: UInt32) -> some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(color(rgb))
            .frame(width: 28, height: 28)
            .overlay {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
            }
            .accessibilityHidden(true)
    }

    /// `key` 用 `LocalizedStringKey`：`Text(String)` 是原样显示的重载，不会查语言表。
    private func sectionTitle(_ key: LocalizedStringKey) -> some View {
        Text(key).font(.subheadline.weight(.semibold)).foregroundStyle(NeiroTheme.textSecondary)
    }

    private func hex(_ rgb: UInt32) -> String { String(format: "#%06X", rgb) }

    private func color(_ rgb: UInt32) -> Color {
        Color(.sRGB, red: Double((rgb >> 16) & 0xFF) / 255,
              green: Double((rgb >> 8) & 0xFF) / 255, blue: Double(rgb & 0xFF) / 255, opacity: 1)
    }

    private func setCustomColor(_ color: Color) {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha),
              red.isFinite, green.isFinite, blue.isFinite else {
            colorError = "无法读取该颜色，请重新选择。"
            return
        }
        let channels = [red, green, blue].map { UInt32((min(1, max(0, $0)) * 255).rounded()) }
        appearance.setCustomRGB((channels[0] << 16) | (channels[1] << 8) | channels[2])
        colorError = nil
    }
}
