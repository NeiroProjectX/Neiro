import SwiftUI
import UIKit

/// Sheet 没有全屏状态栏留白；由导航容器明确注入，push 页面自然继承。
enum TransparentHeaderContext {
    case screen, sheet

    var topPadding: CGFloat { self == .sheet ? 20 : 0 }
}

private struct TransparentHeaderContextKey: EnvironmentKey {
    static let defaultValue = TransparentHeaderContext.screen
}

extension EnvironmentValues {
    var transparentHeaderContext: TransparentHeaderContext {
        get { self[TransparentHeaderContextKey.self] }
        set { self[TransparentHeaderContextKey.self] = newValue }
    }
}

/// 透明导航栏的布局样式，以静态占位保持滚动页面几何稳定。
/// 导航栏固定在安全区顶部，内容可从其后滚过，无需异步测量回传。
enum TransparentHeaderStyle {
    case primary, secondary, detail, playlistDetail, compact, backOnly

    var fontSize: CGFloat {
        switch self {
        case .primary: return 31
        case .secondary: return 27
        case .detail, .playlistDetail: return 28
        case .compact: return 20
        case .backOnly: return 0
        }
    }

    var bottomPadding: CGFloat {
        switch self {
        case .playlistDetail, .compact: return 0
        case .backOnly: return 12
        default: return 20
        }
    }

    /// 详情标题始终预留两行高度，避免行数变化导致页面位移。
    var titleLineLimit: Int? {
        switch self {
        case .detail, .playlistDetail: return 2
        default: return 1
        }
    }

    var contentHeight: CGFloat {
        switch self {
        case .detail, .playlistDetail: return 68
        default: return 44
        }
    }

    var visualHeight: CGFloat {
        contentHeight + bottomPadding
    }

    var slotHeight: CGFloat {
        switch self {
        case .compact: return contentHeight
        case .playlistDetail: return visualHeight + 7
        default: return visualHeight + 14
        }
    }
}

/// 返回按钮、居中标题与右侧操作共用的透明导航栏。
/// 标题按屏幕居中，以轻微阴影保持滚动背景上的文字边缘清晰。
struct TransparentHeader<Trailing: View>: View {
    let style: TransparentHeaderStyle
    let title: String
    let sideWidth: CGFloat
    let onBack: (() -> Void)?
    let trailing: () -> Trailing

    init(
        style: TransparentHeaderStyle,
        title: String,
        sideWidth: CGFloat = 56,
        onBack: (() -> Void)?,
        trailing: @escaping () -> Trailing
    ) {
        self.style = style
        self.title = title
        self.sideWidth = sideWidth
        self.onBack = onBack
        self.trailing = trailing
    }

    var body: some View {
        CenteredHeaderRow(sideWidth: sideWidth, height: style.contentHeight) {
            if let onBack {
                TransparentBackButton(onBack: onBack)
                    .padding(.leading, 12)
            }
        } title: {
            if style != .backOnly {
                TransparentHeaderTitle(style: style, title: title)
            }
        } trailing: {
            Group {
                if sideWidth > 56 {
                    trailing()
                        .buttonStyle(.plain)
                        .frame(height: 44)
                        .contentShape(Rectangle())
                        .padding(.trailing, 12)
                } else {
                    trailing()
                        .buttonStyle(.plain)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                        .padding(.trailing, 12)
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.bottom, style.bottomPadding)
    }
}

/// 等宽操作区使标题保持水平居中，各内容共用垂直中心线。
struct CenteredHeaderRow<Leading: View, Title: View, Trailing: View>: View {
    let sideWidth: CGFloat
    let height: CGFloat
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let title: () -> Title
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            Color.clear
                .frame(width: sideWidth, height: height)
                .overlay(alignment: .leading) { leading() }
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .overlay { title() }
            Color.clear
                .frame(width: sideWidth, height: height)
                .overlay(alignment: .trailing) { trailing() }
        }
        .frame(height: height)
    }
}

/// 根据导航槽行高约束标题字号，保持文字与操作区居中。
struct TransparentHeaderTitle: View {
    @Environment(\.colorScheme) private var colorScheme
    let style: TransparentHeaderStyle
    let title: String

    @ScaledMetric(relativeTo: .largeTitle) private var primarySize: CGFloat = 31
    @ScaledMetric(relativeTo: .title) private var secondarySize: CGFloat = 27
    @ScaledMetric(relativeTo: .title) private var detailSize: CGFloat = 28
    @ScaledMetric(relativeTo: .headline) private var compactSize: CGFloat = 20

    private var scaledFontSize: CGFloat {
        switch style {
        case .primary: return primarySize
        case .secondary: return secondarySize
        case .detail, .playlistDetail: return detailSize
        case .compact: return compactSize
        case .backOnly: return 0
        }
    }

    private var fontSize: CGFloat {
        let lineCount = CGFloat(style.titleLineLimit ?? 1)
        let weight: UIFont.Weight = style == .compact ? .semibold : .bold
        let lineHeight = UIFont.systemFont(ofSize: scaledFontSize, weight: weight).lineHeight
        // 固定导航槽内保留完整行高，避免辅助字号使标题侵入下方内容。
        return min(scaledFontSize, scaledFontSize * style.contentHeight / (lineHeight * lineCount))
    }

    var body: some View {
        // 标题是 String（调用方常传作品名或拼串），在边界统一解析；对数据幂等。
        Text(title.neiroLocalized)
            .font(style == .compact
                  ? .system(size: fontSize, weight: .semibold).monospacedDigit()
                  : .system(size: fontSize, weight: .bold))
            .foregroundStyle(NeiroTheme.textPrimary)
            .multilineTextAlignment(.center)
            .lineLimit(style.titleLineLimit)
            .minimumScaleFactor(0.75)
            .padding(.horizontal, 4)
            .shadow(color: colorScheme == .dark ? .black.opacity(0.35) : .clear, radius: 3, y: 1)
            .accessibilityAddTraits(.isHeader)
    }
}

/// 支持 VoiceOver 与深浅外观的无底板返回按钮，保留标准触摸区域。
struct TransparentBackButton: View {
    @Environment(\.colorScheme) private var colorScheme
    let onBack: () -> Void

    var body: some View {
        Button(action: onBack) {
            Image(systemName: "chevron.left")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .shadow(color: colorScheme == .dark ? .black.opacity(0.35) : .clear, radius: 3, y: 1)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("返回")
    }
}

/// 与左侧返回按钮等规的无底板切换图标按钮：常规显示 `systemImage`（默认 `ellipsis`），激活态切为 `checkmark`。
struct TransparentHeaderManageButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    let isManaging: Bool
    var systemImage: String = "ellipsis"
    var inactiveLabel: LocalizedStringKey = "管理"
    var activeLabel: LocalizedStringKey = "完成"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isManaging ? "checkmark" : systemImage)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(isEnabled ? NeiroTheme.textPrimary : NeiroTheme.textTertiary)
                .shadow(color: colorScheme == .dark ? .black.opacity(0.35) : .clear, radius: 3, y: 1)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isManaging ? activeLabel : inactiveLabel)
    }
}

/// 将透明导航栏与可选吸顶副栏固定在页面安全区顶部，共享同一层顶部渐隐底幕并保留边缘返回手势。
struct TransparentHeaderModifier<Trailing: View, Subbar: View>: ViewModifier {
    @Environment(\.transparentHeaderContext) private var context
    @Environment(LanguagePreference.self) private var languagePreference: LanguagePreference?
    @State private var backdropExtension = NeiroDockedBackdropExtension()
    let style: TransparentHeaderStyle
    let title: String
    var sideWidth: CGFloat = 56
    let onBack: (() -> Void)?
    let trailing: () -> Trailing
    let subbar: () -> Subbar

    func body(content: Content) -> some View {
        let currentLang = languagePreference?.resolvedIdentifier ?? LanguagePreference.shared.resolvedIdentifier
        let baseTail: CGFloat = style.bottomPadding == 0 ? 14 : 6
        content
            // 弹窗模式下通过滚动内容边距预留拖拽横条空间，保证滚动卡片能淡出穿透至顶部边缘而不被外裁剪。
            .contentMargins(.top, context.topPadding, for: .scrollContent)
            .overlay(alignment: .top) {
                VStack(spacing: 0) {
                    TransparentHeader(style: style, title: title, sideWidth: sideWidth, onBack: onBack, trailing: trailing)
                        .id(currentLang)
                        .padding(.top, context.topPadding)
                        .background(
                            NeiroTopFadeGradient(
                                tailPadding: baseTail + backdropExtension.reach + 18 * backdropExtension.progress
                            )
                        )
                        .zIndex(0)
                    subbar()
                        .zIndex(1)
                }
                .onPreferenceChange(NeiroDockedBackdropExtensionKey.self) { next in
                    if abs(backdropExtension.reach - next.reach) >= 0.25
                        || abs(backdropExtension.progress - next.progress) >= 0.01 {
                        backdropExtension = next
                    }
                }
            }
            // 与音效调节等原生 sheet 子页统一：弹窗上下文禁用多余顶部越界回弹，让下拉直接触发 sheet 关闭。
            .modifier(TransparentSheetScrollModifier(isSheet: context == .sheet))
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
            .background(SwipeBackEnabler())
            // 底色在导航偏移之后覆盖整页，避免弹窗顶部露出导航容器背景。
            .background(NeiroTheme.background)
    }
}

extension View {
    /// 附加无右侧操作的透明导航栏；页面须按样式预留顶部空间。
    func transparentHeader(
        _ style: TransparentHeaderStyle,
        _ title: String,
        onBack: (() -> Void)? = nil
    ) -> some View {
        modifier(TransparentHeaderModifier(style: style, title: title, onBack: onBack, trailing: { EmptyView() }, subbar: { EmptyView() }))
    }

    /// 附加带右侧操作的透明导航栏；页面须按样式预留顶部空间。
    func transparentHeader<Trailing: View>(
        _ style: TransparentHeaderStyle,
        _ title: String,
        sideWidth: CGFloat = 56,
        onBack: (() -> Void)?,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) -> some View {
        modifier(TransparentHeaderModifier(style: style, title: title, sideWidth: sideWidth, onBack: onBack, trailing: trailing, subbar: { EmptyView() }))
    }

    /// 附加带右侧操作与吸顶副栏的透明导航栏，确保副栏控件浮在渐隐底幕之上。
    func transparentHeader<Trailing: View, Subbar: View>(
        _ style: TransparentHeaderStyle,
        _ title: String,
        sideWidth: CGFloat = 56,
        onBack: (() -> Void)?,
        @ViewBuilder trailing: @escaping () -> Trailing,
        @ViewBuilder subbar: @escaping () -> Subbar
    ) -> some View {
        modifier(TransparentHeaderModifier(style: style, title: title, sideWidth: sideWidth, onBack: onBack, trailing: trailing, subbar: subbar))
    }
}

/// 顶栏与吸顶过滤栏共用的顶部渐隐底幕，保持通透柔顺的过渡层次。
struct NeiroTopFadeGradient: View {
    var tailPadding: CGFloat = 20

    var body: some View {
        LinearGradient(
            stops: [
                .init(color: NeiroTheme.background.opacity(0.96), location: 0.0),
                .init(color: NeiroTheme.background.opacity(0.90), location: 0.45),
                .init(color: NeiroTheme.background.opacity(0.66), location: 0.72),
                .init(color: NeiroTheme.background.opacity(0.24), location: 0.88),
                .init(color: NeiroTheme.background.opacity(0.0), location: 1.0)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .padding(.bottom, -tailPadding)
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
    }
}

private struct TransparentSheetScrollModifier: ViewModifier {
    let isSheet: Bool

    func body(content: Content) -> some View {
        if isSheet {
            content.neiroSheetScrollStabilizer()
        } else {
            content
        }
    }
}
