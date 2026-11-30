import SwiftUI

/// 面板关闭统一使用无底板文字，保留 44pt 点击区域。
struct NeiroPanelCloseButton: View {
    var font: Font? = nil
    let action: () -> Void

    init(font: Font? = nil, action: @escaping () -> Void) {
        self.font = font
        self.action = action
    }

    var body: some View {
        Button("关闭", action: action)
            .buttonStyle(NeiroTextActionStyle(font: font))
    }
}
