import SwiftUI

/// 圆角标签按钮，用于作品标签与分类筛选条。
struct TagChip: View {
    let text: String
    var systemImage: String? = nil
    var selected: Bool = false
    var action: (() -> Void)? = nil

    var body: some View {
        Button {
            action?()
        } label: {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.caption2)
                }
                Text(text)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .neiroSelection(isSelected: selected, compact: true)
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
        .accessibilityLabel(Text(text))
    }
}
