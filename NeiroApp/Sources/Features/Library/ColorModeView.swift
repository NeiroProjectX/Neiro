import SwiftUI
import Observation

@MainActor
@Observable
private final class ColorModePickerPresentation {
    var activePicker: ColorModeView.PickerTarget?
}

/// 外观模式、应用主色与悬浮歌词配色的统一设定页，修改即时应用。
struct ColorModeView: View {
    fileprivate enum PickerTarget: String, Identifiable {
        case accent
        case pipBackground
        case pipText

        var id: String { rawValue }

        var title: LocalizedStringKey {
            switch self {
            case .accent: "自定义主色"
            case .pipBackground: "悬浮背景色"
            case .pipText: "悬浮歌词色"
            }
        }
    }

    private struct PiPPreset: Identifiable {
        let rgb: UInt32
        let label: LocalizedStringKey

        var id: UInt32 { rgb }
    }

    @Environment(AppearanceSettings.self) private var appearance
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.dismiss) private var dismiss
    @State private var pickerPresentation = ColorModePickerPresentation()

    private static let pipBackgroundPresets: [PiPPreset] = [
        PiPPreset(rgb: 0x000000, label: "纯黑"),
        PiPPreset(rgb: 0x161D29, label: "夜蓝"),
        PiPPreset(rgb: 0x26181E, label: "暮梅"),
        PiPPreset(rgb: 0xF6F4EF, label: "和纸"),
    ]

    private static let pipTextPresets: [PiPPreset] = [
        PiPPreset(rgb: 0xFFFFFF, label: "纯白"),
        PiPPreset(rgb: 0xF2DFB4, label: "暖金"),
        PiPPreset(rgb: 0xA8D8D2, label: "浅葱"),
        PiPPreset(rgb: 0x1D1B20, label: "墨黑"),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
                appearanceSelector
                accentSection
                floatingLyricsSection
            }
            .padding(.horizontal, 20)
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .transparentHeader(.secondary, NeiroLocalization.string("颜色模式")) { dismiss() }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .modifier(ColorModePickerSheetModifier(presentation: pickerPresentation))
    }

    // MARK: - 外观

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
                                        in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius,
                                                             style: .continuous))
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

    // MARK: - 主色（12 预设 + 底部融合自订行）

    private var accentSection: some View {
        let customSelected = appearance.accent == .custom
        return VStack(alignment: .leading, spacing: 12) {
            sectionTitle("主色")
            VStack(spacing: 0) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 120 : 58),
                                            spacing: 12, alignment: .center)], spacing: 16) {
                    ForEach(AppAccent.allCases) { accent in
                        if let rgb = accent.originRGB {
                            accentOption(accent, rgb: rgb)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 14)

                Divider().padding(.horizontal, 14)

                HStack(spacing: 10) {
                    Button {
                        appearance.setAccent(.custom)
                    } label: {
                        HStack(spacing: 10) {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(AppearanceSettings.swiftUIColor(from: appearance.customRGB))
                                .frame(width: 24, height: 24)
                                .overlay {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(
                                            customSelected ? NeiroTheme.accentText : NeiroTheme.hairline,
                                            lineWidth: customSelected ? 1.5 : 0.5
                                        )
                                }
                                .accessibilityHidden(true)

                            Text(verbatim: AppearanceSettings.hexString(from: appearance.customRGB))
                                .font(.subheadline.monospaced().weight(.medium))
                                .foregroundStyle(NeiroTheme.textPrimary)

                            Image(systemName: "checkmark")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(NeiroTheme.accentText)
                                .opacity(customSelected ? 1 : 0)
                                .accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(NeiroLocalization.string("使用自定义颜色"))
                    .accessibilityAddTraits(customSelected ? .isSelected : [])

                    Button {
                        appearance.setAccent(.custom)
                        pickerPresentation.activePicker = .accent
                    } label: {
                        HStack(spacing: 4) {
                            Text("自订")
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(NeiroTheme.textTertiary)
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(NeiroTheme.controlFill,
                                    in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius,
                                                         style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(NeiroLocalization.string("选取自定义颜色"))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(minHeight: 48)
            }
            .neiroCardSurface(cornerRadius: 12)
        }
    }

    private func accentOption(_ accent: AppAccent, rgb: UInt32) -> some View {
        let selected = appearance.accent == accent
        return Button {
            appearance.setAccent(accent)
        } label: {
            VStack(spacing: 6) {
                RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                    .fill(AppearanceSettings.swiftUIColor(from: rgb))
                    .frame(width: 46, height: 30)
                    .overlay {
                        RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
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
            .frame(maxWidth: .infinity, minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(accent.title))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - 悬浮歌词

    private var floatingLyricsSection: some View {
        let isDarkSystem = colorScheme == .dark
        let resolved = appearance.resolvedPiPColors(isDarkSystemStyle: isDarkSystem)
        let lowContrast = AccentColorContrast.contrast(foreground: resolved.text, background: resolved.background) < 3.0

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                sectionTitle("悬浮歌词")
                Spacer()
                if !appearance.pipFollowsAppearance {
                    Button("重置") {
                        appearance.resetPiPColors()
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.accentText)
                    .buttonStyle(.plain)
                }
            }
            .frame(minHeight: 22)

            VStack(spacing: 0) {
                pipBannerPreview(background: resolved.background, text: resolved.text)
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    .padding(.bottom, 10)

                Divider().padding(.leading, 14)

                pipColorRow(
                    title: "背景颜色",
                    currentRGB: resolved.background,
                    presets: Self.pipBackgroundPresets,
                    isCustomActive: !appearance.pipFollowsAppearance,
                    onSelectPreset: { rgb in
                        appearance.setPiPBackgroundRGB(rgb, isDarkSystemStyle: isDarkSystem)
                    },
                    onOpenPicker: {
                        pickerPresentation.activePicker = .pipBackground
                    }
                )

                Divider().padding(.leading, 14)

                pipColorRow(
                    title: "文字颜色",
                    currentRGB: resolved.text,
                    presets: Self.pipTextPresets,
                    isCustomActive: !appearance.pipFollowsAppearance,
                    onSelectPreset: { rgb in
                        appearance.setPiPTextRGB(rgb, isDarkSystemStyle: isDarkSystem)
                    },
                    onOpenPicker: {
                        pickerPresentation.activePicker = .pipText
                    }
                )
            }
            .neiroCardSurface(cornerRadius: 12)

            if lowContrast {
                Text("当前文字与背景对比度较低，可能影响辨识")
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.warningText)
                    .padding(.horizontal, 2)
            }
        }
    }

    private func pipBannerPreview(background: UInt32, text: UInt32) -> some View {
        let bgColor = AppearanceSettings.swiftUIColor(from: background)
        let fgColor = AppearanceSettings.swiftUIColor(from: text)

        return RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
            .fill(bgColor)
            .frame(maxWidth: .infinity)
            .aspectRatio(1300.0 / 200.0, contentMode: .fit)
            .overlay {
                RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                    .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
            }
            .overlay {
                Text("专为同人音声打造的 iOS 聚合播放器")
                    .font(.system(size: 14, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(fgColor)
                    .padding(.horizontal, 14)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(NeiroLocalization.string("悬浮歌词"))
    }

    private func pipColorRow(
        title: LocalizedStringKey,
        currentRGB: UInt32,
        presets: [PiPPreset],
        isCustomActive: Bool,
        onSelectPreset: @escaping (UInt32) -> Void,
        onOpenPicker: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 6)

            HStack(spacing: 6) {
                ForEach(presets) { preset in
                    let isSelected = isCustomActive && currentRGB == preset.rgb
                    Button {
                        onSelectPreset(preset.rgb)
                    } label: {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(AppearanceSettings.swiftUIColor(from: preset.rgb))
                            .frame(width: 24, height: 24)
                            .overlay {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? NeiroTheme.accentText : NeiroTheme.hairline,
                                        lineWidth: isSelected ? 1.5 : 0.5
                                    )
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(preset.label))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }

                let customMatches = isCustomActive && !presets.contains { $0.rgb == currentRGB }
                Button(action: onOpenPicker) {
                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        .fill(AppearanceSettings.swiftUIColor(from: currentRGB))
                        .frame(width: 18, height: 18)
                        .overlay {
                            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                        }
                        .frame(width: 28, height: 28)
                        .background(NeiroTheme.controlFill,
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(
                                    customMatches ? NeiroTheme.accentText : NeiroTheme.hairline,
                                    lineWidth: customMatches ? 1.5 : 0.5
                                )
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(title))
                .accessibilityValue(Text(verbatim: AppearanceSettings.hexString(from: currentRGB)))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 48)
    }

    /// `key` 使用 `LocalizedStringKey`，确保经由 `Localizable.strings` 查表而非按字面渲染。
    private func sectionTitle(_ key: LocalizedStringKey) -> some View {
        Text(key).font(.subheadline.weight(.semibold)).foregroundStyle(NeiroTheme.textSecondary)
    }
}

@MainActor
private struct ColorModePickerSheetModifier: ViewModifier {
    @Bindable var presentation: ColorModePickerPresentation
    @Environment(AppearanceSettings.self) private var appearance
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.sheet(item: $presentation.activePicker) { target in
            NeiroColorPickerSheet(
                title: target.title,
                colorRGB: binding(for: target)
            )
            .presentationDetents([.height(485)])
            .presentationDragIndicator(.visible)
        }
    }

    private func binding(for target: ColorModeView.PickerTarget) -> Binding<UInt32> {
        let isDarkSystem = colorScheme == .dark
        switch target {
        case .accent:
            return Binding(
                get: { appearance.customRGB },
                set: { appearance.setCustomRGB($0) }
            )
        case .pipBackground:
            return Binding(
                get: { appearance.resolvedPiPColors(isDarkSystemStyle: isDarkSystem).background },
                set: { appearance.setPiPBackgroundRGB($0, isDarkSystemStyle: isDarkSystem) }
            )
        case .pipText:
            return Binding(
                get: { appearance.resolvedPiPColors(isDarkSystemStyle: isDarkSystem).text },
                set: { appearance.setPiPTextRGB($0, isDarkSystemStyle: isDarkSystem) }
            )
        }
    }
}
