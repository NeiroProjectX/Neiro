import SwiftUI

/// 作品网格的通用展示入口，将选择、菜单和续页请求交给调用方。
struct WorkListView: View {
    let works: [Work]
    let coverURLs: [Int: URL]
    var isLoadingMore: Bool = false
    var hasMore: Bool = true
    var density: CardDensity = .detail
    var onTapWork: ((Work) -> Void)? = nil
    var onLoadMore: (() async -> Void)? = nil
    var onContextAction: ((Work, WorkContextAction) -> Void)? = nil

    var body: some View {
        WorkGrid(
            works: works,
            coverURLs: coverURLs,
            isLoadingMore: isLoadingMore,
            hasMore: hasMore,
            density: density,
            onTapWork: onTapWork,
            onLoadMore: onLoadMore,
            onContextAction: onContextAction
        )
    }
}
