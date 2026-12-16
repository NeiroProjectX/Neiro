import SwiftUI

/// 分页展示相似作品，复用详情页的服务状态以避免重复加载。
/// 分页绑定与服务同步，过期响应不得覆盖当前页；详情导航与悬浮操作保持在弹窗内。
struct SimilarWorksListView: View {
    let workID: Int
    let excludeWorkID: Int
    let api: AsmrAPI

    @Environment(BlocklistStore.self) private var blocklist
    @Environment(SimilarWorksService.self) private var similarWorks
    @Environment(AuthSession.self) private var auth
    @Environment(UserLibraryService.self) private var library
    @Environment(\.dismiss) private var dismiss
    @AppStorage(InteractionPreferencesKeys.workCardLayoutMode) private var storedLayoutModeRaw = WorkCardLayoutMode.grid.rawValue
    @AppStorage(InteractionPreferencesKeys.cardTagDensity) private var storedDensityRaw = CardDensity.detail.rawValue

    private var effectiveLayoutMode: WorkCardLayoutMode {
        WorkCardLayoutMode(rawValue: storedLayoutModeRaw) ?? .grid
    }

    private var effectiveDensity: CardDensity {
        CardDensity(rawValue: storedDensityRaw) ?? .detail
    }

    @State private var page: Int = 1
    @State private var pageSize: Int = 20
    @State private var selectedWork: Work?
    @State private var showLogin = false
    /// 弹窗窗口遮挡根悬浮层，因此在本地提供协调器与宿主。
    @State private var localFloatingPanel = FloatingPanelCoordinator()

    private var st: SimilarWorksService.WorkState {
        similarWorks.state(for: workID)
    }

    /// 将作品操作路由至弹窗本地悬浮层，登录也在当前弹窗内呈现。
    private var contextRouter: WorkContextActionRouter {
        WorkContextActionRouter(
            auth: auth,
            library: library,
            floatingPanel: localFloatingPanel,
            onLogin: { showLogin = true }
        )
    }

    /// 未登录时仍允许点击收藏以显示登录提示，只有账户验证在途或写入期间禁用。
    private func favouriteLabel(_ work: Work) -> (title: String, image: String, disabled: Bool) {
        let disabled = contextRouter.favouriteInProgress(for: work.id) || auth.isVerifyingAccount
        return (contextRouter.favouriteTitle(for: work.id),
                contextRouter.favouriteImage(for: work.id),
                disabled)
    }

    var body: some View {
        NavigationStack {
            PagedScrollView(page: [page, pageSize], showsQuickScrollButtons: true, topOverscrollPolicy: .bounded(maxDistance: 28)) {
                VStack(spacing: 0) {
                    contentView
                    paginationFooter
                }
                .miniPlayerContentPadding()
            }
            .scrollIndicators(.hidden)
            .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
            .neiroSheetHeader(title: NeiroLocalization.string("相似作品"), onClose: { dismiss() })
            .navigationDestination(item: $selectedWork) { work in
                WorkDetailView(work: work, api: api)
            }
            .overlay {
                FloatingPanelHost()
            }
        }
        // 在 overlay 之后注入本地协调器，使悬浮宿主与弹窗子视图共享同一环境。
        .environment(localFloatingPanel)
        .neiroSheetSurface()
        .presentationDragIndicator(.visible)
        .environment(\.miniPlayerContentInset, 0)
        .sheet(isPresented: $showLogin) {
            LoginView()
        }
        .task {
            if st.state == .idle {
                await similarWorks.loadFirst(workID: workID, excludeWorkID: excludeWorkID)
            }
            syncFromService()
        }
        .onChange(of: st.state) { _, state in
            if state != .loading { syncFromService() }
        }
        .onChange(of: similarWorks.state(for: workID).currentPage) { _, newPage in
            if page != newPage { page = newPage }
        }
        .onChange(of: similarWorks.state(for: workID).pageSize) { _, newPageSize in
            if pageSize != newPageSize { pageSize = newPageSize }
        }
    }


    @ViewBuilder
    private var contentView: some View {
        let s = st
        let isSkeleton = s.state == .idle || s.state == .loading
        NeiroSkeletonCrossfade(isLoading: isSkeleton) {
            WorkGridSkeleton()
                .padding(.horizontal, 16)
                .frame(minHeight: 260, alignment: .top)
        } content: {
            switch s.state {
            case .idle, .loading:
                EmptyView()
            case .error(let msg):
                if s.works.isEmpty {
                    EmptyStateView(
                        title: "相似作品加载失败",
                        systemImage: "wifi.exclamationmark",
                        message: LocalizedStringKey(msg),
                        actionTitle: "重试",
                        action: { Task { await similarWorks.loadFirst(workID: workID, excludeWorkID: excludeWorkID) } }
                    )
                    .frame(minHeight: 260)
                } else {
                    worksContent(works: s.works, coverURLs: s.coverURLs, errorBanner: msg)
                }
            case .loaded:
                if s.works.isEmpty {
                    EmptyStateView(title: "暂无相似作品", systemImage: "sparkles")
                        .frame(minHeight: 260)
                } else {
                    worksContent(works: s.works, coverURLs: s.coverURLs, errorBanner: nil)
                }
            }
        }
    }

    /// 展示分页作品；请求失败时在已有列表上方显示提示条。
    @ViewBuilder
    private func worksContent(works: [Work], coverURLs: [Int: URL], errorBanner: String?) -> some View {
        let unblockedCount = blocklist.filter(works).count
        let hiddenCount = works.count - unblockedCount
        let visibleWorks = blocklist.visibleWorks(in: works)
        VStack(spacing: 0) {
            BlockedWorksNotice(hiddenCount: hiddenCount, allHidden: unblockedCount == 0)
                .padding(.horizontal, 14)
            if let banner = errorBanner {
                errorBannerView(banner)
            }
            if effectiveLayoutMode == .list {
                LazyVStack(spacing: 16) {
                    ForEach(visibleWorks) { work in
                        similarWorkCard(work, coverURL: coverURLs[work.id], layoutMode: .list)
                    }
                }
                .padding(.horizontal, 14)
            } else {
                // 网格项必须显式顶部对齐，单元格自身的 frame 对齐不能保证同一行封面对齐。
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 12, alignment: .top),
                        GridItem(.flexible(), spacing: 12, alignment: .top)
                    ],
                    spacing: 12
                ) {
                    ForEach(visibleWorks) { work in
                        similarWorkCard(work, coverURL: coverURLs[work.id], layoutMode: .grid)
                            .gridCellAnchor(.top)
                    }
                }
                .padding(.horizontal, 14)
            }

        }
    }

    private func similarWorkCard(_ work: Work, coverURL: URL?, layoutMode: WorkCardLayoutMode) -> some View {
        WorkCard(
            work: work,
            coverURL: coverURL,
            density: effectiveDensity,
            layoutMode: layoutMode,
            onTap: { selectedWork = work },
            onContextAction: contextRouter.handle,
            favouriteLabel: favouriteLabel,
            appliesBlocklistBadge: true
        )
        .frame(maxWidth: .infinity)
    }

    private var paginationFooter: some View {
        NumericPaginationBar(
            page: $page,
            totalPages: st.totalPages,
            pageSize: $pageSize,
            onApply: {
                if pageSize != st.pageSize {
                    Task { await similarWorks.changePageSize(workID: workID, size: pageSize, excludeWorkID: excludeWorkID) }
                } else {
                    Task { await similarWorks.goToPage(workID: workID, page: page, excludeWorkID: excludeWorkID) }
                }
            }
        )
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .disabled(st.state == .loading)
    }

    private func errorBannerView(_ msg: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.exclamationmark")
                .font(.subheadline)
            Text(msg)
                .font(.caption)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button("重试") {
                Task { await similarWorks.loadFirst(workID: workID, excludeWorkID: excludeWorkID) }
            }
            .buttonStyle(NeiroTextActionStyle())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(NeiroTheme.controlFill)
        )
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }


    private func syncFromService() {
        let s = st
        if page != s.currentPage { page = s.currentPage }
        if pageSize != s.pageSize { pageSize = s.pageSize }
    }
}
