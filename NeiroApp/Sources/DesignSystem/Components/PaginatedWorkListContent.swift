import SwiftUI

/// 分页作品列表内容（不拥有 ScrollView）。
/// 仅提供网格与分页栏，由调用方统一管理滚动和底部避让，避免嵌套滚动。
struct PaginatedWorkListContent: View {
    let works: [Work]
    let coverURLs: [Int: URL]
    var density: CardDensity? = nil
    @Binding var page: Int
    var totalPages: Int
    @Binding var pageSize: Int
    /// 作品总数，决定分页栏是否以及显示哪些控件；真实条数可得的调用点必须传入。
    var totalCount: Int? = nil
    var onTapWork: ((Work) -> Void)? = nil
    var onContextAction: ((Work, WorkContextAction) -> Void)? = nil
    var favouriteLabel: ((Work) -> (title: String, image: String, disabled: Bool))? = nil
    var onRemoveFromPlaylist: ((Work) -> Void)? = nil
    var onApply: (() -> Void)? = nil
    /// 是否显示内置空态。调用方自行控制状态互斥时传 false。
    var showsEmptyState: Bool = true
    var appliesBlocklist: Bool = true
    var showsBlockedNotice: Bool = true
    var blockedNoticeTotalCount: Int? = nil

    var body: some View {
        MasonryWorkGrid(
            works: works,
            coverURLs: coverURLs,
            density: density,
            onTapWork: onTapWork,
            onContextAction: onContextAction,
            favouriteLabel: favouriteLabel,
            onRemoveFromPlaylist: onRemoveFromPlaylist,
            appliesBlocklist: appliesBlocklist,
            showsBlockedNotice: showsBlockedNotice,
            blockedNoticeTotalCount: blockedNoticeTotalCount
        )
        .padding(.horizontal, 14)

        if showsEmptyState, works.isEmpty {
            EmptyStateView(title: "暂无作品",
                           systemImage: "waveform",
                           message: "换个条件试试")
                .frame(minHeight: 260)
                .padding(.top, 40)
        }

        if !works.isEmpty {
            NumericPaginationBar(
                page: $page,
                totalPages: totalPages,
                pageSize: $pageSize,
                totalCount: totalCount,
                onApply: onApply
            )
            .padding(.horizontal, 14)
        }
    }
}
