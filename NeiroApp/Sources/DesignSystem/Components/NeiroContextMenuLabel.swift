import SwiftUI

/// 普通上下文菜单图标与文字同色，不继承页面强调色；危险操作继续由 Button role 表达。
struct NeiroContextMenuLabel: View {
    let title: String
    let systemImage: String

    init(_ title: String, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        // 标题是 String，在边界统一解析；对数据幂等。
        Label(title.neiroLocalized, systemImage: systemImage)
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(.primary)
            .tint(.primary)
    }
}
