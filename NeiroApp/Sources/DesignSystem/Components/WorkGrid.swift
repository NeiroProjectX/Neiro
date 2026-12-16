import SwiftUI

/// 作品网格视图，支持分页加载。
/// 作品网格与列表视图（按布局偏好切换双列或单列），内置加载与空态，触底后由调用方加载下一页。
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
    @AppStorage(InteractionPreferencesKeys.workCardLayoutMode) private var storedLayoutModeRaw = WorkCardLayoutMode.grid.rawValue

    private var effectiveLayoutMode: WorkCardLayoutMode {
        WorkCardLayoutMode(rawValue: storedLayoutModeRaw) ?? .grid
    }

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
            if effectiveLayoutMode == .list {
                LazyVStack(spacing: 16) {
                    ForEach(visibleWorks) { work in
                        workGridCard(work, visibleWorks: visibleWorks, layoutMode: .list)
                    }
                }
            } else {
                LazyVGrid(columns: typeSize.isAccessibilitySize ? [GridItem(.flexible())] : columns, spacing: 24) {
                    ForEach(visibleWorks) { work in
                        workGridCard(work, visibleWorks: visibleWorks, layoutMode: .grid)
                    }
                }
            }

                if isLoadingMore {
                    HStack { Spacer(); ProgressView().tint(NeiroTheme.accent); Spacer() }
                        .padding(.vertical, 8)
                }

                if !isLoadingMore && works.isEmpty {
                    EmptyStateView(title: "暂无作品",
                                   systemImage: "waveform",
                                   message: "换个条件或下拉刷新试试")
                        .frame(minHeight: 260)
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

    private func workGridCard(_ work: Work, visibleWorks: [Work], layoutMode: WorkCardLayoutMode) -> some View {
        WorkCard(
            work: work,
            coverURL: coverURLs[work.id],
            density: density,
            layoutMode: layoutMode,
            onTap: { onTapWork?(work) },
            onContextAction: onContextAction,
            favouriteLabel: favouriteLabel,
            appliesBlocklistBadge: true
        )
        .onAppear { tryLoadMore(reaching: work, visibleWorks: visibleWorks) }
    }

    private func tryLoadMore(reaching work: Work, visibleWorks: [Work]) {
        guard let onLoadMore, hasMore, !isLoadingMore, !visibleWorks.isEmpty else { return }
        guard let idx = visibleWorks.firstIndex(where: { $0.id == work.id }) else { return }
        if idx >= visibleWorks.count - 3 {
            Task { await onLoadMore() }
        }
    }
}
