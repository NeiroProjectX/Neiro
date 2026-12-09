import SwiftUI

/// 作品列表的排序与字幕筛选条，变更通过宿主回调提交。
struct WorksFilterBar: View {
    /// 个人评价目前仅由首页的账户读取链路支持。
    static let supportedOrders = WorkOrder.displayCases.filter { !$0.requiresAccount }

    @Binding var order: WorkOrder
    @Binding var sort: WorkSort
    @Binding var subtitle: Bool
    var totalCount: Int? = nil
    var hiddenCount: Int = 0
    var allHidden: Bool = false
    var showsCounts: Bool = true
    var orderEnabled: Bool = true
    var orderLockedLabel: String? = nil
    var fadeTracker: NeiroScrollOffsetTracker? = nil
    var fadeStart: CGFloat = 0
    var fadeEnd: CGFloat = 1
    var onApply: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            filterControlsRow
                .modifier(OptionalScrollFadeOutModifier(
                    tracker: fadeTracker,
                    fadeStart: fadeStart,
                    fadeEnd: fadeEnd
                ))

            if showsCounts, hiddenCount > 0 {
                BlockedWorksNotice(
                    totalCount: totalCount,
                    hiddenCount: hiddenCount,
                    allHidden: allHidden
                )
            }
        }
        .padding(.horizontal, showsCounts ? 16 : 0)
    }

    private var filterControlsRow: some View {
        let rowHeight: CGFloat = showsCounts ? 44 : 28
        return HStack(spacing: 10) {
            if showsCounts, hiddenCount == 0, let totalCount {
                Text("\(totalCount) 部")
                    .font(.system(size: 12.5).monospacedDigit())
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
            }

            if orderEnabled {
                sortMenu(height: rowHeight)
                    .fixedSize()
                    .layoutPriority(2)
            } else if let orderLockedLabel {
                Text(orderLockedLabel.neiroLocalized)
                    .font(.system(size: 12.5))
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
                .layoutPriority(-1)

            HStack(spacing: 0) {
                if orderEnabled && order.supportsDirection {
                    sortDirectionButton(height: rowHeight)
                }
                subtitleChip(height: rowHeight)
            }
            .fixedSize()
            .layoutPriority(2)
        }
        .frame(minHeight: rowHeight)
    }


    private func sortMenu(height: CGFloat) -> some View {
        NeiroCompactMenu(
            minHitWidth: showsCounts ? 44 : 0,
            minHitHeight: height
        ) {
            ForEach(Self.supportedOrders) { o in
                NeiroMenuButton(LocalizedStringKey(o.menuLabel), isSelected: order == o) {
                    if order != o {
                        order = o
                        sort = o.sortOnSelection(from: sort)
                        onApply?()
                    }
                }
                if o != Self.supportedOrders.last {
                    Divider().padding(.horizontal, 14)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(LocalizedStringKey(order.displayLabel(sort: sort)))
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(NeiroTheme.textSecondary)
            .frame(minHeight: height)
        }
        .accessibilityLabel(String(format: NeiroLocalization.string("排序字段：%@"),
                                   NeiroLocalization.string(order.displayLabel(sort: sort))))
    }


    private func sortDirectionButton(height: CGFloat) -> some View {
        Button {
            sort = (sort == .desc ? .asc : .desc)
            onApply?()
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(sort == .asc ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                .frame(width: NeiroLayout.filterControlWidth, height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(sort == .desc ? "降序" : "升序")
        .accessibilityHint("点击切换排序方向")
    }


    private func subtitleChip(height: CGFloat) -> some View {
        Button {
            subtitle.toggle()
            onApply?()
        } label: {
            Image(systemName: subtitle ? "captions.bubble.fill" : "captions.bubble")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(subtitle ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                .frame(width: NeiroLayout.filterControlWidth, height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(subtitle ? "仅看带字幕（已开启）" : "仅看带字幕（已关闭）")
    }
}

/// 停靠在顶栏下方的吸顶筛选副栏；与顶栏共用同一层渐隐底幕，保证文字与控件浮在渐变上方。
struct WorksStickyFilterSubbar: View {
    let isVisible: Bool
    let isSheetPresentation: Bool
    @Binding var order: WorkOrder
    @Binding var sort: WorkSort
    @Binding var subtitle: Bool
    let totalCount: Int?
    var hiddenCount: Int = 0
    let onApply: () -> Void

    var body: some View {
        if isVisible {
            WorksFilterBar(
                order: $order,
                sort: $sort,
                subtitle: $subtitle,
                totalCount: totalCount,
                hiddenCount: hiddenCount,
                showsCounts: false,
                onApply: onApply
            )
            .padding(.top, isSheetPresentation ? -4 : -14)
            .padding(.bottom, 4)
        }
    }
}

private struct OptionalScrollFadeOutModifier: ViewModifier {
    let tracker: NeiroScrollOffsetTracker?
    let fadeStart: CGFloat
    let fadeEnd: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if let tracker {
            content.modifier(NeiroScrollFadeOutModifier(
                tracker: tracker,
                fadeStart: fadeStart,
                fadeEnd: fadeEnd
            ))
        } else {
            content
        }
    }
}
