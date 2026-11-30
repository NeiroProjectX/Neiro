import SwiftUI

/// 作品列表的排序与字幕筛选条，变更通过宿主回调提交。
struct WorksFilterBar: View {
    /// 个人评价目前仅由首页的账户读取链路支持。
    static let supportedOrders = WorkOrder.displayCases.filter { !$0.requiresAccount }

    @Binding var order: WorkOrder
    @Binding var sort: WorkSort
    @Binding var subtitle: Bool
    var totalCount: Int? = nil
    var orderEnabled: Bool = true
    var orderLockedLabel: String? = nil
    var onApply: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 10) {
            if let totalCount {
                Text("\(totalCount) 部")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
            }

            if orderEnabled {
                sortMenu
            } else if let orderLockedLabel {
                Text(orderLockedLabel.neiroLocalized)
                    .neiroMetadataStyle()
            }

            Spacer(minLength: 0)

            HStack(spacing: 0) {
                if orderEnabled && order.supportsDirection {
                    sortDirectionButton
                }
                subtitleChip
            }
        }
        .frame(minHeight: 44)
        .padding(.horizontal, 16)
    }


    private var sortMenu: some View {
        NeiroCompactMenu {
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
                    .font(.subheadline.weight(.semibold))
                Image(systemName: "chevron.down")
                    .font(.caption2)
            }
            .foregroundStyle(NeiroTheme.textSecondary)
            .frame(minHeight: 44)
        }
        .accessibilityLabel(String(format: NeiroLocalization.string("排序字段：%@"),
                                   NeiroLocalization.string(order.displayLabel(sort: sort))))
    }


    private var sortDirectionButton: some View {
        Button {
            sort = (sort == .desc ? .asc : .desc)
            onApply?()
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 14))
                .foregroundStyle(sort == .asc ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                .frame(width: NeiroLayout.filterControlWidth, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(sort == .desc ? "降序" : "升序")
        .accessibilityHint("点击切换排序方向")
    }


    private var subtitleChip: some View {
        Button {
            subtitle.toggle()
            onApply?()
        } label: {
            Image(systemName: subtitle ? "captions.bubble.fill" : "captions.bubble")
                .font(.subheadline)
                .foregroundStyle(subtitle ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                .frame(width: NeiroLayout.filterControlWidth, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(subtitle ? "仅看带字幕（已开启）" : "仅看带字幕（已关闭）")
    }
}
