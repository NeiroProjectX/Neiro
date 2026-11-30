import SwiftUI

/// 加载中状态。
struct LoadingView: View {
    /// 文案是 `String`（调用方常需拼串），在边界统一解析；对已解析文本幂等。
    var text: String = "加载中…"
    var fillsSpace: Bool = true

    var body: some View {
        VStack(spacing: 10) {
            ProgressView()
                .tint(NeiroTheme.accent)
                .scaleEffect(1.1)
            if !text.isEmpty {
                Text(text.neiroLocalized)
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: fillsSpace ? .infinity : nil)
        .padding(.vertical, fillsSpace ? 0 : 24)
        .allowsHitTesting(false)
    }
}
