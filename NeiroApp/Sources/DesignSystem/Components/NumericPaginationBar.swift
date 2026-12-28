import SwiftUI

/// 紧凑数字分页栏，展示首尾页与邻近页码，支持页码跳转与每页条数切换。
/// 根据作品总数与每页容量综合判定可见性。
struct NumericPaginationBar: View {
    @Binding var page: Int
    var totalPages: Int
    @Binding var pageSize: Int
    /// 列表作品总数；为 nil 时回退按页数与页长估算。
    var totalCount: Int? = nil
    var onApply: (() -> Void)? = nil
    /// 尚未适配可选页长的来源只展示当前页长。
    var allowsPageSizeSelection = true

    /// 不超过该数量时完全不显示分页栏；它也是页长菜单里最小的一档，即"装得下最小的一页"。
    private static let minimumPaginatableCount = 20

    @Environment(FloatingPanelCoordinator.self) private var floatingPanel

    @ScaledMetric(relativeTo: .footnote) private var pageDigitWidth: CGFloat = 8
    @ScaledMetric(relativeTo: .footnote) private var pageLabelHeight: CGFloat = 28

    private let pageSizes: [Int] = [20, 30, 40, 60, 80, 100]

    var body: some View {
        if showsBar {
            VStack(spacing: 0) {
                ViewThatFits(in: .horizontal) {
                    pageButtons(spacing: 2, ellipsisWidth: 18).fixedSize(horizontal: true, vertical: false)
                    pageButtons(spacing: 1, ellipsisWidth: 12).fixedSize(horizontal: true, vertical: false)
                    HStack(spacing: 2) {
                        previousPageButton
                        ScrollViewReader { proxy in
                            ScrollView(.horizontal, showsIndicators: false) {
                                pageNumbers(spacing: 2, ellipsisWidth: 12)
                            }
                            .onAppear { proxy.scrollTo(page, anchor: .center) }
                            .onChange(of: page) { _, current in proxy.scrollTo(current, anchor: .center) }
                        }
                        nextPageButton
                    }
                    .frame(height: max(40, pageLabelHeight + 12))
                }
                .frame(maxWidth: .infinity)
                bottomRow
                    .frame(maxWidth: .infinity)
            }
            .padding(.top, 12)
        }
    }

    /// 根据总页数及数据量上限判定分页栏是否显示。
    private var showsBar: Bool {
        if totalPages > 1 { return true }
        let upperBound = totalCount ?? (allowsPageSizeSelection ? totalPages * pageSize : 0)
        return upperBound > Self.minimumPaginatableCount
    }


    /// 首尾数字、邻页始终单行，未选页保持无底色清爽排布，外层保留舒适触控区。
    private func pageButtons(spacing: CGFloat, ellipsisWidth: CGFloat) -> some View {
        HStack(spacing: spacing) {
            previousPageButton
            pageNumbers(spacing: spacing, ellipsisWidth: ellipsisWidth)
            nextPageButton
        }
    }

    private func pageNumbers(spacing: CGFloat, ellipsisWidth: CGFloat) -> some View {
        HStack(spacing: spacing) {
            ForEach(Self.indexedPageSlots(current: page, total: totalPages)) { item in
                switch item.slot {
                case .page(let p):
                    pageButton(p).id(p)
                case .ellipsis:
                    Text("…")
                        .font(.footnote)
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .frame(width: ellipsisWidth, height: pageLabelHeight)
                }
            }
        }
    }

    private var previousPageButton: some View {
        pageArrow(direction: .left, enabled: page > 1) {
            page -= 1
            onApply?()
        }
    }

    private var nextPageButton: some View {
        pageArrow(direction: .right, enabled: page < totalPages) {
            page += 1
            onApply?()
        }
    }

    private func pageButton(_ p: Int) -> some View {
        let isSelected = p == page
        return Button {
            guard !isSelected else { return }
            page = p
            onApply?()
        } label: {
            Text(String(p))
                .font(.footnote.weight(isSelected ? .bold : .medium).monospacedDigit())
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(NeiroTheme.selectionForeground(isSelected))
                .frame(width: pageButtonWidth(p), height: pageLabelHeight)
                .background(isSelected ? NeiroTheme.accentCrimson : Color.clear,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .frame(minWidth: 34, minHeight: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func pageButtonWidth(_ p: Int) -> CGFloat {
        max(pageLabelHeight, CGFloat(String(p).count) * pageDigitWidth + 12)
    }

    private func pageArrow(direction: ArrowDirection, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: direction == .left ? "chevron.left" : "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(enabled ? NeiroTheme.textPrimary : NeiroTheme.textTertiary.opacity(0.38))
                .frame(width: 36, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private enum ArrowDirection { case left, right }

    /// 采用等宽双翼锁定总页数居中，单页时仅隐去右侧跳页入口保持同构。
    private var bottomRow: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                pageSizeControl
                metaDot
            }
            .frame(maxWidth: .infinity, alignment: .trailing)

            totalPageLabel
                .layoutPriority(1)

            Group {
                if totalPages > 1 {
                    HStack(spacing: 10) {
                        metaDot
                        jumpButton
                    }
                } else {
                    Color.clear
                        .frame(height: 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var pageSizeControl: some View {
        if allowsPageSizeSelection {
            NeiroCompactMenu(minHitWidth: 0, minHitHeight: 32) {
                ForEach(pageSizes, id: \.self) { size in
                    NeiroMenuButton("\(size) / 页", isSelected: size == pageSize) {
                        if size != pageSize {
                            pageSize = size
                            page = 1
                            onApply?()
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text("\(pageSize) / 页")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .foregroundStyle(NeiroTheme.textSecondary)
                .padding(.horizontal, 6)
            }
        } else {
            Text("\(pageSize) / 页")
                .font(.caption.weight(.medium).monospacedDigit())
                .lineLimit(1)
                .foregroundStyle(NeiroTheme.textSecondary)
                .padding(.horizontal, 6)
                .frame(minHeight: 32)
        }
    }

    private var jumpButton: some View {
        Button {
            let tp = totalPages
            let onApply = self.onApply
            floatingPanel.present(JumpToPageFloatingCard(
                totalPages: tp,
                onJump: { n in
                    page = n
                    onApply?()
                    floatingPanel.dismiss()
                },
                onClose: { floatingPanel.dismiss() }
            ), dismissOnOutsideTap: true)
        } label: {
            Text("跳转")
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .foregroundStyle(NeiroTheme.accentText)
                .padding(.horizontal, 6)
                .frame(minHeight: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var metaDot: some View {
        Text("·")
            .font(.caption.weight(.bold))
            .foregroundStyle(NeiroTheme.textTertiary.opacity(0.65))
            .accessibilityHidden(true)
    }

    private var totalPageLabel: some View {
        Text(String(format: NeiroLocalization.string("共 %lld 页"), Int64(max(1, totalPages))))
            .font(.caption.monospacedDigit())
            .lineLimit(1)
            .foregroundStyle(NeiroTheme.textTertiary)
    }


    enum PageSlot: Equatable {
        case page(Int)
        case ellipsis
    }

    struct IndexedPageSlot: Identifiable, Equatable {
        let id: Int
        let slot: PageSlot
    }

    /// 让数字页码按钮以自身页码作为跨翻页稳定标识，省略号按位次区分，避免高亮与宽度跳闪。
    static func indexedPageSlots(current: Int, total: Int) -> [IndexedPageSlot] {
        pageSlots(current: current, total: total).enumerated().map { offset, slot in
            let id: Int = switch slot {
            case .page(let p): p
            case .ellipsis: -(offset + 1)
            }
            return IndexedPageSlot(id: id, slot: slot)
        }
    }

    static func pageSlots(current: Int, total: Int) -> [PageSlot] {
        let total = max(1, total)
        let cur = min(max(1, current), total)
        if total <= 5 {
            return (1...total).map { .page($0) }
        }
        var pages = Set<Int>([1, total])
        for p in max(1, cur - 1)...(cur == total ? total : cur + 1) {
            pages.insert(p)
        }
        // 靠近开头补到前 4 页；靠近结尾补后 4 页，避免省略号紧贴首末页
        if cur <= 3 {
            for p in 1...min(4, total) { pages.insert(p) }
        }
        if cur >= total - 2 {
            for p in max(1, total - 3)...total { pages.insert(p) }
        }
        let sorted = pages.sorted()
        var result: [PageSlot] = []
        for (i, p) in sorted.enumerated() {
            if i > 0 && p - sorted[i - 1] > 1 {
                result.append(.ellipsis)
            }
            result.append(.page(p))
        }
        return result
    }

}
