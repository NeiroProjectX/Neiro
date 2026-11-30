import SwiftUI

private struct NeiroSheetHeaderModifier<Trailing: View>: ViewModifier {
    let title: String
    let trailing: Trailing
    @ScaledMetric(relativeTo: .title3) private var titleSize: CGFloat = 21

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                CenteredHeaderRow(sideWidth: 52, height: 52) {
                    Color.clear
                } title: {
                    // 标题是 String（调用方常传动态文案），在边界统一解析；对已解析文本幂等。
                    Text(title.neiroLocalized)
                        .font(.system(size: min(titleSize, 32), weight: .bold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.horizontal, 4)
                        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                        .minimumScaleFactor(0.75)
                } trailing: {
                    trailing
                }
                .padding(.top, 14)
                .background(Color.clear)
            }
            .toolbar(.hidden, for: .navigationBar)
    }
}

extension View {
    /// 弹窗底板使用页面底色，系统导航栏不额外叠加材质。
    func neiroSheetSurface() -> some View {
        presentationBackground(NeiroTheme.background)
            .background(NeiroTheme.background)
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationBarTitleDisplayMode(.inline)
    }

    func neiroSheetHeader(title: String, onClose: (() -> Void)? = nil) -> some View {
        modifier(NeiroSheetHeaderModifier(title: title, trailing: Group {
            if let onClose {
                NeiroPanelCloseButton(action: onClose)
                    .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                    .padding(.trailing, 8)
            } else {
                Color.clear
            }
        }))
    }

    /// 弹窗顶部标题栏，支持自定义右侧操作按钮。
    func neiroSheetHeader<Trailing: View>(title: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        modifier(NeiroSheetHeaderModifier(
            title: title,
            trailing: trailing()
                .buttonStyle(.plain)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .padding(.trailing, 8)
        ))
    }
}
