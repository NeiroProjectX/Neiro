import SwiftUI

private struct NeiroSheetHeaderModifier<Leading: View, Trailing: View, Subbar: View>: ViewModifier {
    let title: String
    let leading: Leading
    let trailing: Trailing
    let subbar: () -> Subbar
    @ScaledMetric(relativeTo: .headline) private var titleSize: CGFloat = 20
    @State private var backdropExtension = NeiroDockedBackdropExtension()

    func body(content: Content) -> some View {
        content
            // 与音效调节页（AudioEffectsView）统一：静态滚动边距保留顶部拖拽条间距并允许内容在顶栏下渐隐穿过。
            .contentMargins(.top, 54, for: .scrollContent)
            .overlay(alignment: .top) {
                VStack(spacing: 0) {
                    CenteredHeaderRow(sideWidth: 82, height: 44) {
                        leading
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } title: {
                        // 标题是 String（调用方常传动态文案），在边界统一解析；对已解析文本幂等。
                        Text(title.neiroLocalized)
                            .font(.system(size: min(titleSize, 30), weight: .semibold))
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .accessibilityAddTraits(.isHeader)
                            .padding(.horizontal, 4)
                            .minimumScaleFactor(0.75)
                    } trailing: {
                        trailing
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .contentShape(Rectangle())
                    .background(
                        NeiroTopFadeGradient(
                            tailPadding: 14 + backdropExtension.reach + 18 * backdropExtension.progress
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
            .toolbar(.hidden, for: .navigationBar)
    }
}

extension View {
    /// 弹窗底板使用页面底色，系统导航栏不额外叠加材质，并消除半屏顶部多余回弹对下拉收起的干扰。
    func neiroSheetSurface() -> some View {
        presentationBackground(NeiroTheme.background)
            .background(NeiroTheme.background)
            .neiroSheetScrollStabilizer()
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationBarTitleDisplayMode(.inline)
    }

    func neiroSheetHeader(title: String, onClose: (() -> Void)? = nil) -> some View {
        neiroSheetHeader(title: title, onClose: onClose, subbar: { EmptyView() })
    }

    func neiroSheetHeader<Subbar: View>(
        title: String,
        onClose: (() -> Void)? = nil,
        @ViewBuilder subbar: @escaping () -> Subbar
    ) -> some View {
        modifier(NeiroSheetHeaderModifier(title: title, leading: EmptyView(), trailing: Group {
            if let onClose {
                NeiroPanelCloseButton(action: onClose)
                    .padding(.trailing, 4)
            } else {
                Color.clear
            }
        }, subbar: subbar))
    }

    /// 弹窗顶部标题栏，支持自定义右侧操作按钮。
    func neiroSheetHeader<Trailing: View>(title: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        neiroSheetHeader(title: title, trailing: trailing, subbar: { EmptyView() })
    }

    /// 弹窗顶部标题栏，支持自定义左侧与右侧纯文字操作。
    func neiroSheetHeader<Leading: View, Trailing: View>(
        title: String,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        neiroSheetHeader(title: title, leading: leading, trailing: trailing, subbar: { EmptyView() })
    }

    /// 弹窗顶部标题栏，支持自定义右侧操作与吸顶副栏。
    func neiroSheetHeader<Trailing: View, Subbar: View>(
        title: String,
        @ViewBuilder trailing: () -> Trailing,
        @ViewBuilder subbar: @escaping () -> Subbar
    ) -> some View {
        neiroSheetHeader(title: title, leading: { EmptyView() }, trailing: trailing, subbar: subbar)
    }

    /// 弹窗顶部标题栏，统一左右操作区域、抓手呼吸间距与顶部渐隐过渡。
    func neiroSheetHeader<Leading: View, Trailing: View, Subbar: View>(
        title: String,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing,
        @ViewBuilder subbar: @escaping () -> Subbar
    ) -> some View {
        modifier(NeiroSheetHeaderModifier(
            title: title,
            leading: leading()
                .buttonStyle(.plain)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .padding(.leading, 4),
            trailing: trailing()
                .buttonStyle(.plain)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .padding(.trailing, 4),
            subbar: subbar
        ))
    }
}
