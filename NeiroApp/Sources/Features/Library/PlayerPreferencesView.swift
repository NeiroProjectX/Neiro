import SwiftUI

/// 播放器独立子设置界面。
struct PlayerPreferencesView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(PlayerPreferencesKeys.pagingEnabled) private var playerPagingEnabled = true

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
                Color.clear.frame(height: 16)
                featureSection
            }
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .transparentHeader(.secondary, NeiroLocalization.string("播放器")) { dismiss() }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
    }

    // MARK: - 功能设置

    private var featureSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("功能设置")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                relatedToggleRow(
                    icon: SettingsSymbol.playerPaging.systemName,
                    label: SettingsSymbol.playerPaging.title,
                    isOn: playerPagingEnabled,
                    set: { playerPagingEnabled = $0 },
                    hint: "向左滑动查看音频拾忆"
                )
            }
            .neiroCardSurface(cornerRadius: 12)
        }
        .padding(.horizontal, 20)
    }

    private func relatedToggleRow(icon: String, label: LocalizedStringKey, isOn: Bool, set: @escaping (Bool) -> Void, hint: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .symbolVariant(.none)
                .font(.system(size: 20))
                .foregroundStyle(NeiroTheme.accentText)
                .frame(width: 28)
            Text(label)
                .font(.body.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
            Spacer()
            Toggle("", isOn: Binding(get: { isOn }, set: { set($0) }))
                .labelsHidden()
                .tint(NeiroTheme.accentCrimson)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 44)
        .accessibilityLabel(Text(label))
        .accessibilityValue(NeiroLocalization.string(isOn ? "开启" : "关闭"))
        .accessibilityHint(hint.neiroLocalized)
    }
}
