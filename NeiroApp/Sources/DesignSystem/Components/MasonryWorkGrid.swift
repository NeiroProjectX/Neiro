import SwiftUI

/// 真实双列瀑布流 Layout。iOS17 `Layout` 协议实测每个 subview 高度，
/// 按当前真实累计高度放入较短列，并按宽度与子项数缓存测量结果避免弹窗转场期间重复全量计算。
struct MasonryLayout: Layout {
    var columns: Int = 2
    var spacing: CGFloat = 12

    struct Cache {
        var assignments: [(column: Int, size: CGSize)] = []
        var totalHeight: CGFloat = 0
        var cachedWidth: CGFloat? = nil
        var cachedColumns: Int = 0
        var cachedSpacing: CGFloat = 0
        var isValid: Bool = false
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.isValid = false
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let width = proposal.width ?? 0
        guard !subviews.isEmpty else {
            cache.assignments.removeAll(keepingCapacity: true)
            cache.totalHeight = 0
            cache.cachedWidth = width
            cache.cachedColumns = columns
            cache.cachedSpacing = spacing
            cache.isValid = true
            return .zero
        }
        guard width > 0 else {
            return .zero
        }
        if cache.isValid,
           let cachedWidth = cache.cachedWidth,
           abs(cachedWidth - width) <= 0.5,
           cache.cachedColumns == columns,
           cache.cachedSpacing == spacing,
           cache.assignments.count == subviews.count {
            return CGSize(width: width, height: max(0, cache.totalHeight))
        }
        recomputeLayout(width: width, subviews: subviews, cache: &cache)
        return CGSize(width: width, height: max(0, cache.totalHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        if !cache.isValid
            || cache.cachedWidth.map({ abs($0 - bounds.width) > 0.5 }) ?? true
            || cache.cachedColumns != columns
            || cache.cachedSpacing != spacing
            || cache.assignments.count != subviews.count {
            recomputeLayout(width: bounds.width, subviews: subviews, cache: &cache)
        }
        let colWidth = max(0, (bounds.width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
        var colHeights = Array(repeating: CGFloat(0), count: columns)
        for (idx, subview) in subviews.enumerated() {
            guard idx < cache.assignments.count else { break }
            let (column, size) = cache.assignments[idx]
            let x = bounds.minX + CGFloat(column) * (colWidth + spacing)
            let y = bounds.minY + colHeights[column]
            subview.place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                          proposal: ProposedViewSize(width: colWidth, height: size.height))
            colHeights[column] += size.height + spacing
        }
    }

    private func recomputeLayout(width: CGFloat, subviews: Subviews, cache: inout Cache) {
        cache.assignments.removeAll(keepingCapacity: true)
        cache.totalHeight = 0
        guard width > 0, !subviews.isEmpty else {
            cache.cachedWidth = width
            cache.cachedColumns = columns
            cache.cachedSpacing = spacing
            cache.isValid = true
            return
        }
        let colWidth = max(0, (width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
        var colHeights = Array(repeating: CGFloat(0), count: columns)
        cache.assignments.reserveCapacity(subviews.count)
        for subview in subviews {
            let dims = subview.dimensions(in: ProposedViewSize(width: colWidth, height: nil))
            let size = CGSize(width: dims.width, height: dims.height)
            let shortest = colHeights.firstIndex(of: colHeights.min() ?? 0) ?? 0
            cache.assignments.append((shortest, size))
            colHeights[shortest] += size.height + spacing
        }
        cache.totalHeight = (colHeights.max() ?? 0) - spacing
        cache.cachedWidth = width
        cache.cachedColumns = columns
        cache.cachedSpacing = spacing
        cache.isValid = true
    }
}

/// 双列原生惰性瀑布流：按标题与标签预估权重将作品均衡分配至左右两根 `LazyVStack`，
/// 与列表模式共用同源懒加载管线，避免全量挂载导致弹窗缩放卡顿。
struct DualColumnLazyMasonry<Item, ID: Hashable, Content: View>: View {
    let items: [Item]
    let id: KeyPath<Item, ID>
    var columns: Int = 2
    var spacing: CGFloat = 12
    var estimatedHeightWeight: (Item) -> CGFloat
    @ViewBuilder let content: (Item) -> Content

    private var splitColumns: (left: [Item], right: [Item]) {
        var left: [Item] = []
        var right: [Item] = []
        left.reserveCapacity((items.count + 1) / 2)
        right.reserveCapacity(items.count / 2)
        var leftHeight: CGFloat = 0
        var rightHeight: CGFloat = 0
        for item in items {
            let weight = max(1, estimatedHeightWeight(item))
            if leftHeight <= rightHeight {
                left.append(item)
                leftHeight += weight
            } else {
                right.append(item)
                rightHeight += weight
            }
        }
        return (left, right)
    }

    var body: some View {
        if columns <= 1 {
            LazyVStack(spacing: spacing) {
                ForEach(items, id: id) { item in
                    content(item)
                }
            }
        } else {
            let cols = splitColumns
            HStack(alignment: .top, spacing: spacing) {
                LazyVStack(spacing: spacing) {
                    ForEach(cols.left, id: id) { item in
                        content(item)
                    }
                }
                .frame(maxWidth: .infinity)

                LazyVStack(spacing: spacing) {
                    ForEach(cols.right, id: id) { item in
                        content(item)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    static func estimatedWorkCardWeight(
        for work: Work,
        density: CardDensity,
        suppressesTags: Bool = false
    ) -> CGFloat {
        // 外源作品在异步补齐 DLsite 元数据前后标签数会变化，固定权重避免补齐瞬间左右换列与封面重载。
        if work.sourceMount != nil {
            return 220
        }
        var weight: CGFloat = 190
        weight += work.title.count > 16 ? 34 : 18
        if !work.circleTitle.isEmpty || !(work.vas ?? []).isEmpty {
            weight += 16
        }
        if !suppressesTags {
            let rawTagCount = work.visibleTags.count
            let shownCount = min(rawTagCount, density.maxTags) + (rawTagCount > density.maxTags ? 1 : 0)
            if shownCount > 0 {
                let rows = (shownCount + 2) / 3
                weight += CGFloat(rows) * 20
            }
        }
        return weight
    }
}

/// 按布局偏好呈现双列惰性瀑布流或单列横排列表的作品容器。
struct MasonryWorkGrid: View {
    let works: [Work]
    let coverURLs: [Int: URL]
    var density: CardDensity? = nil
    var onTapWork: ((Work) -> Void)? = nil
    var onContextAction: ((Work, WorkContextAction) -> Void)? = nil
    var favouriteLabel: ((Work) -> (title: String, image: String, disabled: Bool))? = nil
    var onRefreshWorkMetadata: ((Work) -> Void)? = nil
    var onRematchLocalWork: ((Work) -> Void)? = nil
    var onRemoveLocalWork: ((Work) -> Void)? = nil
    var onRemoveFromPlaylist: ((Work) -> Void)? = nil

    var appliesBlocklist: Bool = true
    var showsBlockedNotice: Bool = true
    var blockedNoticeTotalCount: Int? = nil
    var hidesUnenrichedExternalTags: Bool = false
    var hidesLegacyUpdatedDate: Bool = false
    var hidesSourceBadgeInCard: Bool = false
    var cornerSourceCodeForWork: ((Work) -> String?)? = nil
    var coverReloadToken: Int = 0
    var coverReloadTokenForWork: ((Work) -> Int)? = nil
    var isExternalWorkPendingEnrichment: ((Work) -> Bool)? = nil
    var viewportHeight: CGFloat = 0
    var viewportCoordinateSpaceName: String = "externalMasonryViewport"
    var onWorkVisibilityChanged: ((Work, Bool) -> Void)? = nil
    @Environment(BlocklistStore.self) private var blocklist
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage(InteractionPreferencesKeys.workCardLayoutMode) private var storedLayoutModeRaw = WorkCardLayoutMode.grid.rawValue
    @AppStorage(InteractionPreferencesKeys.cardTagDensity) private var storedDensityRaw = CardDensity.detail.rawValue

    private let spacing: CGFloat = 12

    private var effectiveLayoutMode: WorkCardLayoutMode {
        WorkCardLayoutMode(rawValue: storedLayoutModeRaw) ?? .grid
    }

    private var effectiveDensity: CardDensity {
        density ?? (CardDensity(rawValue: storedDensityRaw) ?? .detail)
    }

    var body: some View {
        let unblockedCount = appliesBlocklist ? blocklist.filter(works).count : works.count
        let hiddenCount = works.count - unblockedCount
        let visibleWorks = appliesBlocklist ? blocklist.visibleWorks(in: works) : works
        VStack(spacing: 0) {
            if showsBlockedNotice {
                BlockedWorksNotice(
                    totalCount: blockedNoticeTotalCount,
                    hiddenCount: hiddenCount,
                    allHidden: unblockedCount == 0
                )
            }
            if effectiveLayoutMode == .list {
                LazyVStack(spacing: 16) {
                    ForEach(visibleWorks) { work in
                        workCardItem(for: work, layoutMode: .list)
                    }
                }
            } else {
                DualColumnLazyMasonry(
                    items: visibleWorks,
                    id: \.id,
                    columns: typeSize.isAccessibilitySize ? 1 : 2,
                    spacing: spacing,
                    estimatedHeightWeight: { work in
                        let suppress = work.sourceMount != nil
                            && (isExternalWorkPendingEnrichment?(work)
                                ?? (hidesUnenrichedExternalTags && work.externalMetadata?.hasCatalogEnrichment != true))
                        return DualColumnLazyMasonry<Work, Int, EmptyView>.estimatedWorkCardWeight(
                            for: work,
                            density: effectiveDensity,
                            suppressesTags: suppress
                        )
                    }
                ) { work in
                    let shouldSuppressRawTags = work.sourceMount != nil
                        && (isExternalWorkPendingEnrichment?(work)
                            ?? (hidesUnenrichedExternalTags && work.externalMetadata?.hasCatalogEnrichment != true))
                    workCardItem(for: work, layoutMode: .grid, shouldSuppressRawTags: shouldSuppressRawTags)
                        .background {
                            if let onWorkVisibilityChanged, viewportHeight > 0 {
                                WorkViewportObserver(
                                    work: work,
                                    viewportHeight: viewportHeight,
                                    coordinateSpaceName: viewportCoordinateSpaceName,
                                    onVisibilityChanged: onWorkVisibilityChanged
                                )
                            }
                        }
                }
            }
        }
        .padding(.top, visibleWorks.count == works.count ? 5 : 0)
        // 页面横向留白由调用方提供，避免重复叠加。
    }

    @ViewBuilder
    private func workCardItem(
        for work: Work,
        layoutMode: WorkCardLayoutMode,
        shouldSuppressRawTags overrideSuppress: Bool? = nil
    ) -> some View {
        let shouldSuppressRawTags = overrideSuppress ?? (
            work.sourceMount != nil
                && (isExternalWorkPendingEnrichment?(work)
                    ?? (hidesUnenrichedExternalTags && work.externalMetadata?.hasCatalogEnrichment != true))
        )
        WorkCard(
            work: work,
            coverURL: coverURLs[work.id],
            density: effectiveDensity,
            layoutMode: layoutMode,
            onTap: { onTapWork?(work) },
            onContextAction: onContextAction,
            favouriteLabel: favouriteLabel,
            onRefreshMetadata: onRefreshWorkMetadata,
            onRematchLocalWork: onRematchLocalWork,
            onRemoveLocalWork: onRemoveLocalWork,
            onRemoveFromPlaylist: onRemoveFromPlaylist,
            cornerSourceCode: cornerSourceCodeForWork?(work),
            coverReloadToken: coverReloadToken &+ (coverReloadTokenForWork?(work) ?? 0),
            suppressesRawExternalTags: shouldSuppressRawTags,
            hidesLegacyUpdatedDate: hidesLegacyUpdatedDate,
            hidesSourceBadgeInCard: hidesSourceBadgeInCard,
            appliesBlocklistBadge: appliesBlocklist
        )
        .frame(maxWidth: .infinity, alignment: .top)
        .background {
            if layoutMode == .list, let onWorkVisibilityChanged, viewportHeight > 0 {
                WorkViewportObserver(
                    work: work,
                    viewportHeight: viewportHeight,
                    coordinateSpaceName: viewportCoordinateSpaceName,
                    onVisibilityChanged: onWorkVisibilityChanged
                )
            }
        }
    }
}

/// 真实探测非线性瀑布流卡片是否滑入/滑出外层 ScrollView 可视区域。
private struct WorkViewportObserver: View {
    let work: Work
    let viewportHeight: CGFloat
    let coordinateSpaceName: String
    let onVisibilityChanged: (Work, Bool) -> Void

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: .named(coordinateSpaceName))
            let isVisible = frame.width > 0 && frame.maxY >= -80 && frame.minY <= viewportHeight + 160
            Color.clear
                .onChange(of: isVisible, initial: true) { _, visible in
                    onVisibilityChanged(work, visible)
                }
        }
    }
}
