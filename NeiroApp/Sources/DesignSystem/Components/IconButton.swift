import SwiftUI

/// 圆形图标按钮。GlassSurface 风格，主要用作播放器浮层与详情页操作区。
struct IconButton: View {
    enum Surface { case glass, plain, accent }

    let systemName: String
    var size: CGFloat = 44
    var symbolSize: CGFloat = 17
    var weight: Font.Weight = .medium
    var surface: Surface = .glass
    var tint: Color? = nil
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: symbolSize, weight: weight))
                .foregroundStyle(foreground)
                .frame(width: size, height: size)
                .background(background)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(systemName))
    }

    private var foreground: Color {
        if let tint { return tint }
        switch surface {
        case .accent: return .white
        case .glass, .plain: return NeiroTheme.textPrimary
        }
    }

    @ViewBuilder
    private var background: some View {
        switch surface {
        case .glass:
            Circle()
                .fill(NeiroTheme.controlFill)
                .overlay(Circle().stroke(NeiroTheme.hairline, lineWidth: 0.5))
        case .plain:
            Circle().fill(NeiroTheme.controlFill)
        case .accent:
            Circle().fill(NeiroTheme.accentCrimson)
        }
    }
}
