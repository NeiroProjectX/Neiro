import SwiftUI

/// 显示空状态说明与可选操作，保持应用内占位样式一致。
///
/// `title`/`message`/`actionTitle` 使用 `LocalizedStringKey`：写成 `String` 时
/// `Text` 会走原样显示的重载，界面不会查 `Localizable.strings`。
/// 传入运行时字符串时请显式包一层 `LocalizedStringKey(...)`。
struct EmptyStateView: View {
    let title: LocalizedStringKey
    var systemImage: String = "tray"
    var message: LocalizedStringKey? = nil
    var actionTitle: LocalizedStringKey? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(NeiroTheme.textTertiary)

            Text(title)
                .font(.headline)
                .foregroundStyle(NeiroTheme.textPrimary)

            if let message {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }

            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(NeiroTextActionStyle())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

/// 适用于列表内部的紧凑空状态占位。
struct InlineEmptyState: View {
    let title: LocalizedStringKey
    var systemImage: String = "tray"

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.title2)
                .foregroundStyle(NeiroTheme.textTertiary)
            Text(title)
                .font(.footnote)
                .foregroundStyle(NeiroTheme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }
}
