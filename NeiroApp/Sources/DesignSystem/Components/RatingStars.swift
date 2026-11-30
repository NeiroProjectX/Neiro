import SwiftUI

/// 星级评分显示，支持半星。
/// - `rating`：0–5 分（asmr.one 用 rate_average_2dp，范围 0–5）。
struct RatingStars: View {
    let rating: Double
    var maxRating: Int = 5
    var size: CGFloat = 14
    var interactive: Bool = false
    var onChange: ((Int) -> Void)? = nil

    var body: some View {
        // 交互模式扩大独立命中区，避免误点邻星；展示模式保持紧凑。
        let starSpacing: CGFloat = interactive ? 0 : size * 0.12
        return HStack(spacing: starSpacing) {
            ForEach(1...maxRating, id: \.self) { index in
                star(for: index)
                    .font(.system(size: size, weight: .semibold))
                    .foregroundStyle(starColor(index))
                    .if(interactive) { view in
                        view
                            .frame(width: max(30, size + 10), height: 44, alignment: .center)
                            .contentShape(Rectangle())
                            .onTapGesture { onChange?(index) }
                    }
            }
        }
        .accessibilityLabel(Text(String(format: NeiroLocalization.string("评分 %.1f 星"), rating)))
    }

    @ViewBuilder
    private func star(for index: Int) -> some View {
        let fill = fillLevel(for: index)
        if fill >= 1.0 {
            Image(systemName: "star.fill")
        } else if fill >= 0.5 {
            Image(systemName: "star.leadinghalf.filled")
        } else {
            Image(systemName: "star")
        }
    }

    private func fillLevel(for index: Int) -> Double {
        let value = max(0, min(Double(maxRating), rating))
        if value >= Double(index) { return 1.0 }
        if value >= Double(index) - 0.5 { return 0.5 }
        return 0
    }

    private func starColor(_ index: Int) -> Color {
        fillLevel(for: index) > 0 ? NeiroTheme.starColor : NeiroTheme.textTertiary
    }
}


private extension View {
    @ViewBuilder
    func `if`<Transform: View>(_ condition: Bool,
                                transform: (Self) -> Transform) -> some View {
        if condition {
            transform(self)
        } else {
            self
        }
    }
}
