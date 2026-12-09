import SwiftUI

/// 真实双列瀑布流 Layout。iOS17 `Layout` 协议实测每个 subview 高度，
/// 按当前真实累计高度放入较短列，避免估算偏差与同行等高强制。
struct MasonryLayout: Layout {
    var columns: Int = 2
    var spacing: CGFloat = 12

    struct Cache {
        var assignments: [(column: Int, size: CGSize)] = []
        var totalHeight: CGFloat = 0
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        // 每次测量必须从空开始，避免多次 sizeThatFits 调用累积污染 assignments
        cache.assignments.removeAll(keepingCapacity: true)
        cache.totalHeight = 0

        let width = proposal.width ?? 0
        guard width > 0, !subviews.isEmpty else {
            return .zero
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
        return CGSize(width: width, height: max(0, cache.totalHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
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
}

/// 使用实测高度排列作品的瀑布流网格。
struct MasonryWorkGrid: View {
    let works: [Work]
    let coverURLs: [Int: URL]
    var density: CardDensity = .detail
    var onTapWork: ((Work) -> Void)? = nil
    var onContextAction: ((Work, WorkContextAction) -> Void)? = nil
    var favouriteLabel: ((Work) -> (title: String, image: String, disabled: Bool))? = nil
    var onRefreshWorkMetadata: ((Work) -> Void)? = nil

    var appliesBlocklist: Bool = true
    var showsBlockedNotice: Bool = true
    var blockedNoticeTotalCount: Int? = nil
    var hidesUnenrichedExternalTags: Bool = false
    var hidesLegacyUpdatedDate: Bool = false
    var isExternalWorkPendingEnrichment: ((Work) -> Bool)? = nil
    var viewportHeight: CGFloat = 0
    var viewportCoordinateSpaceName: String = "externalMasonryViewport"
    var onWorkVisibilityChanged: ((Work, Bool) -> Void)? = nil
    @Environment(BlocklistStore.self) private var blocklist
    @Environment(\.dynamicTypeSize) private var typeSize

    private let spacing: CGFloat = 12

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
            MasonryLayout(columns: typeSize.isAccessibilitySize ? 1 : 2, spacing: spacing) {
                ForEach(visibleWorks) { work in
                    let shouldSuppressRawTags = work.sourceMount != nil
                        && (isExternalWorkPendingEnrichment?(work)
                            ?? (hidesUnenrichedExternalTags && work.externalMetadata?.hasCatalogEnrichment != true))
                    WorkCard(work: work, coverURL: coverURLs[work.id],
                             density: density, onTap: { onTapWork?(work) },
                             onContextAction: onContextAction,
                             favouriteLabel: favouriteLabel,
                             onRefreshMetadata: onRefreshWorkMetadata,
                             suppressesRawExternalTags: shouldSuppressRawTags,
                             hidesLegacyUpdatedDate: hidesLegacyUpdatedDate,
                             appliesBlocklistBadge: appliesBlocklist)
                        .frame(maxWidth: .infinity, alignment: .top)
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
