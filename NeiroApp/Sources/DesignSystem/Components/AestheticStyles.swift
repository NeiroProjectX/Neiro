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

private struct NeiroInlineSegmentChipModifier: ViewModifier {
    let isSelected: Bool
    let monospacedDigit: Bool

    func body(content: Content) -> some View {
        content
            .font(monospacedDigit ? .caption.monospacedDigit().weight(.semibold) : .caption.weight(.semibold))
            .foregroundStyle(NeiroTheme.selectionForeground(isSelected))
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background(
                isSelected ? NeiroTheme.accentCrimson : Color.clear,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .contentShape(Rectangle())
    }
}

/// 行内紧凑分段底槽，用于 2～3 项互斥短文本切换，视觉比例与排序方向开关保持统一。
struct NeiroInlineSegmentTrack<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 2) {
            content
        }
        .padding(2)
        .background(NeiroTheme.controlFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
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

/// 导航栏与弹窗顶栏专用的 16pt/44pt 无底板文字动作；分组头或紧凑提示条请改用 `NeiroSectionHeader` / `NeiroCompactTextActionStyle`。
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

/// 分组头与紧凑提示条专用的单行文字动作，默认跟随 `.subheadline.weight(.semibold)`，不强行撑高至 44pt。
struct NeiroCompactTextActionStyle: ButtonStyle {
    var font: Font = .subheadline.weight(.semibold)
    var tint: Color? = nil
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let activeColor = tint ?? NeiroTheme.accentText
        configuration.label
            .font(font)
            .foregroundStyle(isEnabled ? activeColor : NeiroTheme.textTertiary)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.72 : 1)
    }
}

/// 统一的设置/列表分组标题栏，保证左右文字与卡片间距对齐。
struct NeiroSectionHeader<Action: View>: View {
    private let title: Text
    @ViewBuilder private let action: () -> Action

    init(_ key: LocalizedStringKey, @ViewBuilder action: @escaping () -> Action) {
        self.title = Text(key)
        self.action = action
    }

    init(verbatim title: String, @ViewBuilder action: @escaping () -> Action) {
        self.title = Text(verbatim: title)
        self.action = action
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            title
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
                .lineLimit(1)

            Spacer(minLength: 8)

            action()
        }
        .frame(minHeight: 22)
        .padding(.horizontal, 4)
    }
}

extension NeiroSectionHeader where Action == EmptyView {
    init(_ key: LocalizedStringKey) {
        self.init(key) { EmptyView() }
    }

    init(verbatim title: String) {
        self.init(verbatim: title) { EmptyView() }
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

    func neiroInlineSegmentChip(isSelected: Bool, monospacedDigit: Bool = false) -> some View {
        modifier(NeiroInlineSegmentChipModifier(isSelected: isSelected, monospacedDigit: monospacedDigit))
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
