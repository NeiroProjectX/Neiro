import SwiftUI

/// 只报告已加载数据中的隐藏数，不能冒充服务器全量结果数。
struct BlockedWorksNotice: View {
    let hiddenCount: Int
    let allHidden: Bool

    var body: some View {
        if hiddenCount > 0 {
            VStack(alignment: .leading, spacing: 3) {
                Label("已隐藏 \(hiddenCount) 部作品", systemImage: "eye.slash")
                if allHidden {
                    Text("当前作品均已被屏蔽")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(NeiroTheme.textTertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 2)
            .padding(.bottom, 4)
        }
    }
}
