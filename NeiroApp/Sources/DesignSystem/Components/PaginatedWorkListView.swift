import SwiftUI

/// 可刷新分页作品列表，分页栏随内容滚动，供作品分类页面复用。
struct PaginatedWorkListView: View {
    let works: [Work]
    let coverURLs: [Int: URL]
    var density: CardDensity = .detail
    @Binding var page: Int
    var totalPages: Int
    @Binding var pageSize: Int
    /// 作品总数，决定分页栏是否以及显示哪些控件；真实条数可得的调用点必须传入。
    var totalCount: Int? = nil
    var onTapWork: ((Work) -> Void)? = nil
    var onApply: (() -> Void)? = nil
    var onRefresh: (() async -> Void)? = nil
    var onContextAction: ((Work, WorkContextAction) -> Void)? = nil
    var favouriteLabel: ((Work) -> (title: String, image: String, disabled: Bool))? = nil
    /// 透明导航栏的顶部占位，首项额外留出间距，滚动时可进入导航栏后方。
    var topContentInset: CGFloat = 0
    /// 是否显示内置空态。调用方自行控制 loading/error/empty 状态互斥时传 false，
    /// 避免 PaginatedWorkList empty 与外部 Loading overlay 同时显示。
    var showsEmptyState: Bool = true

    var body: some View {
        PagedScrollView(page: [page, pageSize]) {
            VStack(spacing: 0) {
                MasonryWorkGrid(
                    works: works,
                    coverURLs: coverURLs,
                    density: density,
                    onTapWork: onTapWork,
                    onContextAction: onContextAction,
                    favouriteLabel: favouriteLabel
                )
                .padding(.horizontal, 14)
                .padding(.top, 12 + topContentInset)

                if showsEmptyState, works.isEmpty {
                    EmptyStateView(title: "暂无作品",
                                   systemImage: "waveform",
                                   message: "换个条件或下拉刷新试试")
                        .frame(minHeight: 260)
                        .padding(.top, 40)
                }

                NumericPaginationBar(
                    page: $page,
                    totalPages: totalPages,
                    pageSize: $pageSize,
                    totalCount: totalCount,
                    onApply: onApply
                )
                .padding(.horizontal, 14)
            }
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .frame(maxWidth: .infinity)
        .clipped()
        .background(NeiroTheme.background)
        .neiroRefreshable {
            if let onRefresh { await onRefresh() }
        }
    }
}
