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

    @ScaledMetric(relativeTo: .subheadline) private var pageDigitWidth: CGFloat = 9
    @ScaledMetric(relativeTo: .subheadline) private var pageLabelHeight: CGFloat = 36

    private let pageSizes: [Int] = [20, 30, 40, 60, 80, 100]

    var body: some View {
        if showsBar {
            VStack(spacing: 12) {
                ViewThatFits(in: .horizontal) {
                    pageButtons(spacing: 4, ellipsisWidth: 24).fixedSize(horizontal: true, vertical: false)
                    pageButtons(spacing: 4, ellipsisWidth: 12).fixedSize(horizontal: true, vertical: false)
                    HStack(spacing: 4) {
                        previousPageButton
                        ScrollViewReader { proxy in
                            ScrollView(.horizontal, showsIndicators: false) {
                                pageNumbers(spacing: 4, ellipsisWidth: 12)
                            }
                            .onAppear { proxy.scrollTo(page, anchor: .center) }
                            .onChange(of: page) { _, current in proxy.scrollTo(current, anchor: .center) }
                        }
                        nextPageButton
                    }
                    .frame(height: max(44, pageLabelHeight))
                }
                .frame(maxWidth: .infinity)
                bottomRow
                    .frame(maxWidth: .infinity)
            }
            .padding(.top, 16)
        }
    }

    /// 根据总页数及数据量上限判定分页栏是否显示。
    private var showsBar: Bool {
        if totalPages > 1 { return true }
        let upperBound = totalCount ?? (allowsPageSizeSelection ? totalPages * pageSize : 0)
        return upperBound > Self.minimumPaginatableCount
    }


    /// 首尾数字、邻页始终单行，按钮之间保留间隔，触摸区域至少 44pt。
    private func pageButtons(spacing: CGFloat, ellipsisWidth: CGFloat) -> some View {
        HStack(spacing: spacing) {
            previousPageButton
            pageNumbers(spacing: spacing, ellipsisWidth: ellipsisWidth)
            nextPageButton
        }
    }

    private func pageNumbers(spacing: CGFloat, ellipsisWidth: CGFloat) -> some View {
        HStack(spacing: spacing) {
            ForEach(Array(Self.pageSlots(current: page, total: totalPages).enumerated()), id: \.offset) { _, slot in
                switch slot {
                case .page(let p):
                    pageButton(p).id(p)
                case .ellipsis:
                    Text("…")
                        .font(.subheadline)
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .frame(width: ellipsisWidth, height: 36)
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
        Button {
            guard p != page else { return }
            page = p
            onApply?()
        } label: {
            Text(String(p))
                .font(.subheadline.weight(p == page ? .bold : .semibold).monospacedDigit())
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(NeiroTheme.selectionForeground(p == page))
                .frame(width: pageButtonWidth(p), height: max(36, pageLabelHeight))
                .background(NeiroTheme.selectionFill(p == page),
                            in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(p == page ? .isSelected : [])
    }

    private func pageButtonWidth(_ p: Int) -> CGFloat {
        max(44, CGFloat(String(p).count) * pageDigitWidth + 16)
    }

    private func pageArrow(direction: ArrowDirection, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: direction == .left ? "chevron.left" : "chevron.right")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(enabled ? NeiroTheme.textPrimary : NeiroTheme.textTertiary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private enum ArrowDirection { case left, right }


    private var bottomRow: some View {
        HStack(spacing: 16) {
            if allowsPageSizeSelection {
                NeiroCompactMenu {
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
                    HStack(spacing: 2) {
                        Text("\(pageSize) / 页")
                            .font(.caption.monospacedDigit())
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9))
                    }
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 28)
                    .background(NeiroTheme.controlFill,
                                in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
            } else {
                Text("\(pageSize) / 页")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 44)
            }

            if totalPages > 1 {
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
                    HStack(spacing: 2) {
                        Text("跳转")
                            .font(.caption)
                        Image(systemName: "arrow.right")
                            .font(.system(size: 9))
                    }
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 28)
                    .background(NeiroTheme.controlFill,
                                in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer()

                totalPageLabel
            } else {
                Spacer()
            }
        }
        .overlay {
            if totalPages <= 1 {
                totalPageLabel
            }
        }
    }

    private var totalPageLabel: some View {
        Text(String(format: NeiroLocalization.string("共 %lld 页"), Int64(max(1, totalPages))))
            .font(.caption)
            .foregroundStyle(NeiroTheme.textTertiary)
    }


    enum PageSlot: Equatable {
        case page(Int)
        case ellipsis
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
