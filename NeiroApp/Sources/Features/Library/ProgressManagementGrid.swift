import SwiftUI

/// 管理态直接复用作品卡片内容，外层只负责选择，不安装浏览态的长按菜单。
struct ProgressManagementGrid: View {
    let works: [Work]
    let coverURLs: [Int: URL]
    let selectedIDs: Set<Int>
    let onToggle: (Work) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        DualColumnLazyMasonry(
            items: works,
            id: \.id,
            columns: typeSize.isAccessibilitySize ? 1 : 2,
            spacing: 12,
            estimatedHeightWeight: { work in
                DualColumnLazyMasonry<Work, Int, EmptyView>.estimatedWorkCardWeight(
                    for: work,
                    density: .detail
                )
            }
        ) { work in
            let selected = selectedIDs.contains(work.id)
            Button { onToggle(work) } label: {
                WorkCardContent(work: work, coverURL: coverURLs[work.id], artworkBottomLeading: AnyView(
                    ProgressSelectionIndicator(isSelected: selected)
                        .padding(6)
                ))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(work.title)
            .accessibilityValue(selected ? "已选中" : "未选中")
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
        .padding(.horizontal, 14)
    }
}

/// 圆底、描边和对号分别绘制，避免 SF Symbol 的镂空区域透出封面。
struct ProgressSelectionIndicator: View {
    let isSelected: Bool
    var body: some View {
        ZStack {
            Circle().fill(isSelected ? NeiroTheme.accentCrimson : Color.black.opacity(0.55))
            Circle().strokeBorder(.white, lineWidth: 1.5)
            if isSelected {
                Image(systemName: "checkmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 26, height: 26)
        .accessibilityHidden(true)
    }
}

/// 三个管理动作共享字体、尺寸及按下/禁用状态；大字体允许两行，保持同高。
struct ProgressManagementActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @ScaledMetric(relativeTo: .subheadline) private var scaledHeight: CGFloat = 44

    func makeBody(configuration: Configuration) -> some View {
        let active = isEnabled && !configuration.isPressed
        configuration.label
            .font(.subheadline.weight(.semibold))
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .foregroundStyle(active ? Color.white : NeiroTheme.textTertiary)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity)
            .frame(height: min(scaledHeight, 64))
            .background(active ? NeiroTheme.accentCrimson : NeiroTheme.controlFill,
                        in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))
            .contentShape(Rectangle())
    }
}
