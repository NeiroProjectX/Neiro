import SwiftUI

/// 控件、作品信息与页面尾部的共享布局间距。
enum NeiroLayout {
    static let controlCornerRadius: CGFloat = 8
    static let filterControlWidth: CGFloat = 36
    static let informationSpacing: CGFloat = 10
    static let playerContentGap: CGFloat = 16
    static let pageBottomSpacing: CGFloat = 24

    /// 模态弹窗（sheet）的统一顶角圆角半径。
    static let sheetCornerRadius: CGFloat = 20
}

private struct MiniPlayerContentInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    /// 覆盖层实际占高，由当前导航宿主注入；宿主不再另扣 safeAreaInset。
    var miniPlayerContentInset: CGFloat {
        get { self[MiniPlayerContentInsetKey.self] }
        set { self[MiniPlayerContentInsetKey.self] = newValue }
    }

    /// ScrollView 和 List 共用一份尾部避让值，避免高度与呼吸间距重复相加。
    var miniPlayerBottomSpacing: CGFloat {
        miniPlayerContentInset > 0
            ? miniPlayerContentInset + NeiroLayout.playerContentGap
            : NeiroLayout.pageBottomSpacing
    }
}

private struct MiniPlayerContentPadding: ViewModifier {
    @Environment(\.miniPlayerBottomSpacing) private var bottomSpacing

    func body(content: Content) -> some View {
        content.padding(.bottom, bottomSpacing)
    }
}

private struct NeiroSelectionModifier: ViewModifier {
    let isSelected: Bool
    let compact: Bool

    func body(content: Content) -> some View {
        content
            .font((compact ? Font.caption : .subheadline).weight(isSelected ? .bold : .semibold))
            .foregroundStyle(NeiroTheme.selectionForeground(isSelected))
            .padding(.horizontal, compact ? 8 : 10)
            .padding(.vertical, compact ? 4 : 6)
            .background(NeiroTheme.selectionFill(isSelected),
                        in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))
    }
}

private struct NeiroMetadataModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.caption.weight(.medium))
            .foregroundStyle(NeiroTheme.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(NeiroTheme.controlFill,
                        in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))
    }
}

/// 显示作品或列表的简短元数据标识。
///
/// `text` 是 `String`（调用方常传数据或拼串），在边界统一解析；对数据幂等。
struct NeiroMetadataChip: View {
    let text: String
    var systemImage: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage).accessibilityHidden(true)
            }
            Text(text.neiroLocalized)
        }
        .neiroMetadataStyle()
    }
}

/// 列表与详情共用隐私标识；不公开列表以链接图标区别于作品屏蔽状态。
struct PlaylistPrivacyChip: View {
    let privacy: Int

    var body: some View {
        switch privacy {
        case 1:
            NeiroMetadataChip(text: "不公开", systemImage: "link")
        case 2:
            NeiroMetadataChip(text: "公开", systemImage: "globe")
        default:
            NeiroMetadataChip(text: "私享", systemImage: "lock")
        }
    }
}

/// 无底板的单行文字动作，保留最小触控区域。
struct NeiroTextActionStyle: ButtonStyle {
    var font: Font? = nil
    var tint: Color? = nil
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let activeColor = tint ?? NeiroTheme.accentText
        configuration.label
            .font(font ?? .system(size: 16, weight: .semibold))
            .foregroundStyle(isEnabled ? activeColor : NeiroTheme.textTertiary)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .fixedSize(horizontal: true, vertical: false)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.72 : 1)
    }
}

extension ToolbarContent {
    /// 隐藏工具栏按钮的默认背景材质。
    /// 通过编译期与运行时双重检查兼容新版 SDK API。
    @ToolbarContentBuilder
    func neiroToolbarActionBackground() -> some ToolbarContent {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

private struct NeiroCardSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.background {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(NeiroTheme.surface)
                .overlay {
                    if colorScheme == .dark {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                    }
                }
                .shadow(color: .black.opacity(colorScheme == .light ? 0.04 : 0), radius: 6, y: 2)
        }
    }
}

extension View {
    func neiroSelection(isSelected: Bool, compact: Bool = false) -> some View {
        modifier(NeiroSelectionModifier(isSelected: isSelected, compact: compact))
    }

    func neiroMetadataStyle() -> some View {
        modifier(NeiroMetadataModifier())
    }

    func neiroCardSurface(cornerRadius: CGFloat = 16) -> some View {
        modifier(NeiroCardSurfaceModifier(cornerRadius: cornerRadius))
    }

    /// 放在滚动内容容器外，避免尾部 spacer 再叠加 VStack 的行间距。
    func miniPlayerContentPadding() -> some View {
        modifier(MiniPlayerContentPadding())
    }
}
