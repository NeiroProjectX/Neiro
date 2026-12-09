import SwiftUI

/// 作品网格视图，支持分页加载。
/// 双列网格内置加载与空态，触底后由调用方加载下一页。
struct WorkGrid: View {
    let works: [Work]
    var coverURLs: [Int: URL] = [:]
    var isLoadingMore: Bool = false
    var hasMore: Bool = true
    var density: CardDensity = .detail
    var onTapWork: ((Work) -> Void)? = nil
    var onLoadMore: (() async -> Void)? = nil
    var onContextAction: ((Work, WorkContextAction) -> Void)? = nil
    var favouriteLabel: ((Work) -> (title: String, image: String, disabled: Bool))? = nil
    @Environment(BlocklistStore.self) private var blocklist
    @Environment(\.dynamicTypeSize) private var typeSize

    private let columns: [GridItem] = [
        GridItem(.flexible(), spacing: 18),
        GridItem(.flexible(), spacing: 18)
    ]

    var body: some View {
        let unblockedCount = blocklist.filter(works).count
        let hiddenCount = works.count - unblockedCount
        let visibleWorks = blocklist.visibleWorks(in: works)
        ScrollView {
            VStack(spacing: 0) {
            BlockedWorksNotice(hiddenCount: hiddenCount, allHidden: unblockedCount == 0)
            LazyVGrid(columns: typeSize.isAccessibilitySize ? [GridItem(.flexible())] : columns, spacing: 24) {
                ForEach(visibleWorks) { work in
                    WorkCard(work: work, coverURL: coverURLs[work.id], density: density, onTap: {
                        onTapWork?(work)
                    }, onContextAction: onContextAction, favouriteLabel: favouriteLabel, appliesBlocklistBadge: true)
                        .onAppear { tryLoadMore(reaching: work, visibleWorks: visibleWorks) }
                }

                if isLoadingMore {
                    HStack { Spacer(); ProgressView().tint(NeiroTheme.accent); Spacer() }
                        .gridCellColumns(2)
                        .padding(.vertical, 8)
                }

                if !isLoadingMore && works.isEmpty {
                    EmptyStateView(title: "暂无作品",
                                   systemImage: "waveform",
                                   message: "换个条件或下拉刷新试试")
                        .gridCellColumns(2)
                        .frame(minHeight: 260)
                }
            }
            if visibleWorks.isEmpty, !works.isEmpty, hasMore, !isLoadingMore, let onLoadMore {
                Button("加载更多") { Task { await onLoadMore() } }
                    .buttonStyle(NeiroTextActionStyle())
                    .padding(.vertical, 12)
            }
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .background(NeiroTheme.background)
    }

    private func tryLoadMore(reaching work: Work, visibleWorks: [Work]) {
        guard let onLoadMore, hasMore, !isLoadingMore, !visibleWorks.isEmpty else { return }
        guard let idx = visibleWorks.firstIndex(where: { $0.id == work.id }) else { return }
        if idx >= visibleWorks.count - 3 {
            Task { await onLoadMore() }
        }
    }
}
