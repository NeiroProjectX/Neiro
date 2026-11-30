import SwiftUI

/// 自适应返回按钮；保留原接口供现有页面调用。
/// 颜色仅作用于局部工具栏，避免覆盖表单强调色。
struct WhiteBackButtonModifier: ViewModifier {
    let action: () -> Void

    func body(content: Content) -> some View {
        content
            .navigationBarBackButtonHidden(true)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        action()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .frame(width: 44, height: 44)
                            .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                            .contentShape(Rectangle())
                            .padding(.leading, 12)
                    }
                    .accessibilityLabel("返回")
                }
                // 移除工具栏项默认背景材质
                .neiroToolbarActionBackground()
                // 右侧保留与返回按钮等宽的空间，使导航标题视觉居中。
                ToolbarItem(placement: .topBarTrailing) {
                    Color.clear
                        .frame(width: 56, height: 44)
                        .accessibilityHidden(true)
                }
                .neiroToolbarActionBackground()
            }
    }
}

extension View {
    /// 附加自适应返回按钮。
    /// 调用方需自行附加 `SwipeBackEnabler` 或在该 modifier 后链式附加。
    func whiteBackButton(_ action: @escaping () -> Void) -> some View {
        modifier(WhiteBackButtonModifier(action: action))
    }
}
