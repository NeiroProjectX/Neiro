import SwiftUI

/// 管理态沿用当前列表或双列网格布局并复用对应作品卡片内容，外层只负责选择，不安装浏览态长按菜单。
struct ProgressManagementGrid: View {
    let works: [Work]
    let coverURLs: [Int: URL]
    let selectedIDs: Set<Int>
    let onToggle: (Work) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage(InteractionPreferencesKeys.workCardLayoutMode) private var storedLayoutModeRaw = WorkCardLayoutMode.grid.rawValue
    @AppStorage(InteractionPreferencesKeys.cardTagDensity) private var storedDensityRaw = CardDensity.detail.rawValue

    private var effectiveLayoutMode: WorkCardLayoutMode {
        WorkCardLayoutMode(rawValue: storedLayoutModeRaw) ?? .grid
    }

    private var effectiveDensity: CardDensity {
        CardDensity(rawValue: storedDensityRaw) ?? .detail
    }

    var body: some View {
        Group {
            if effectiveLayoutMode == .list {
                LazyVStack(spacing: 16) {
                    ForEach(works) { work in
                        let selected = selectedIDs.contains(work.id)
                        Button { onToggle(work) } label: {
                            ExperimentalListWorkCardContent(
                                work: work,
                                coverURL: coverURLs[work.id],
                                density: effectiveDensity,
                                artworkBottomLeading: AnyView(
                                    ProgressSelectionIndicator(isSelected: selected)
                                        .padding(6)
                                )
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(work.title)
                        .accessibilityValue(selected ? "已选中" : "未选中")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            } else {
                DualColumnLazyMasonry(
                    items: works,
                    id: \.id,
                    columns: typeSize.isAccessibilitySize ? 1 : 2,
                    spacing: 12,
                    estimatedHeightWeight: { work in
                        DualColumnLazyMasonry<Work, Int, EmptyView>.estimatedWorkCardWeight(
                            for: work,
                            density: effectiveDensity
                        )
                    }
                ) { work in
                    let selected = selectedIDs.contains(work.id)
                    Button { onToggle(work) } label: {
                        WorkCardContent(
                            work: work,
                            coverURL: coverURLs[work.id],
                            density: effectiveDensity,
                            artworkBottomLeading: AnyView(
                                ProgressSelectionIndicator(isSelected: selected)
                                    .padding(6)
                            )
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(work.title)
                    .accessibilityValue(selected ? "已选中" : "未选中")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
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
            Circle().strokeBorder(.white, lineWidth: 1.4)
            if isSelected {
                Image(systemName: "checkmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 20, height: 20)
        .accessibilityHidden(true)
    }
}

/// 三个管理动作共享字体、尺寸及按下/禁用状态，与播放列表操作按钮保持等高紧凑尺度。
struct ProgressManagementActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .subheadline) private var visualHeight: CGFloat = 28

    func makeBody(configuration: Configuration) -> some View {
        let active = isEnabled && !configuration.isPressed
        configuration.label
            .font(.subheadline.weight(.bold))
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .multilineTextAlignment(.center)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .foregroundStyle(isEnabled ? Color.white : NeiroTheme.textTertiary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: min(visualHeight, 44))
            .background(
                active ? NeiroTheme.accentCrimson : NeiroTheme.controlFill,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.75)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(.easeOut(duration: 0.16), value: configuration.isPressed)
            .frame(minHeight: 38)
            .contentShape(Rectangle())
    }
}
