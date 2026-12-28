import SwiftUI

/// 按社团浏览作品，沿用父导航栈进入详情。
struct CircleWorksView: View {
    @State private var vm: CircleWorksViewModel
    @State private var selectedWork: Work?
    @Environment(\.dismiss) private var dismiss
    @Environment(AuthSession.self) private var auth
    @Environment(UserLibraryService.self) private var library
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(BlocklistStore.self) private var blocklist: BlocklistStore?
    @State private var showLogin = false
    @State private var scrollTracker = NeiroScrollOffsetTracker()

    private let isSheetPresentation: Bool
    private let originRoute: APIOriginRoute?

    init(circle: Work.Circle, api: AsmrAPI, isSheetPresentation: Bool = false, originRoute: APIOriginRoute? = nil) {
        _vm = State(initialValue: CircleWorksViewModel(circle: circle, api: api, originRoute: originRoute))
        self.isSheetPresentation = isSheetPresentation
        self.originRoute = originRoute
    }

    var body: some View {
        applyHeader(to: pagedScroll)
            .environment(\.isDetachedCrossSiteOrigin, isDetachedOrigin)
            .navigationDestination(item: $selectedWork) { work in
                WorkDetailView(work: work, api: vm.api, originRoute: originRoute)
            }
            .task { if vm.works.isEmpty { await vm.loadFirst() } }
            .sheet(isPresented: $showLogin) { LoginView() }
    }

    private var visibleWorks: [Work] {
        blocklist?.filter(vm.works) ?? vm.works
    }

    private var hiddenCount: Int {
        vm.works.count - visibleWorks.count
    }

    private var pagedScroll: some View {
        PagedScrollView(
            page: [vm.currentPage, vm.pageSize],
            showsQuickScrollButtons: true,
            topOverscrollPolicy: isSheetPresentation ? .bounded(maxDistance: 28) : .bounded(maxDistance: 52),
            scrollTracker: scrollTracker
        ) {
            VStack(spacing: 0) {
                if !isSheetPresentation {
                    Color.clear.frame(height: TransparentHeaderStyle.secondary.visualHeight)
                }
                WorksFilterBar(
                    order: $vm.order,
                    sort: $vm.sort,
                    subtitle: $vm.subtitle,
                    totalCount: vm.totalCount,
                    hiddenCount: hiddenCount,
                    allHidden: visibleWorks.isEmpty,
                    fadeTracker: scrollTracker,
                    fadeStart: isSheetPresentation ? 2 : 6,
                    fadeEnd: isSheetPresentation ? 14 : 22,
                    onApply: { Task { await vm.applyFilters() } }
                )
                content
            }
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
    }

    @ViewBuilder
    private func applyHeader(to content: some View) -> some View {
        if isSheetPresentation {
            content
                .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
                .neiroSheetHeader(title: vm.circle.title) {
                    addToSearchButton
                } subbar: {
                    if !vm.works.isEmpty {
                        NeiroDockedTransitionHost(tracker: scrollTracker, dockStart: 4, dockEnd: 16) {
                            WorksStickyFilterSubbar(
                                isVisible: true,
                                isSheetPresentation: true,
                                order: $vm.order,
                                sort: $vm.sort,
                                subtitle: $vm.subtitle,
                                totalCount: vm.totalCount,
                                hiddenCount: hiddenCount,
                                onApply: { Task { await vm.applyFilters() } }
                            )
                            .padding(.horizontal, 16)
                        }
                    }
                }
        } else {
            content
                .transparentHeader(.secondary, vm.circle.title, onBack: { dismiss() }) {
                    addToSearchButton
                } subbar: {
                    if !vm.works.isEmpty {
                        NeiroDockedTransitionHost(tracker: scrollTracker, dockStart: 8, dockEnd: 24) {
                            WorksStickyFilterSubbar(
                                isVisible: true,
                                isSheetPresentation: false,
                                order: $vm.order,
                                sort: $vm.sort,
                                subtitle: $vm.subtitle,
                                totalCount: vm.totalCount,
                                hiddenCount: hiddenCount,
                                onApply: { Task { await vm.applyFilters() } }
                            )
                            .padding(.horizontal, 16)
                        }
                    }
                }
                .background(NeiroTheme.background)
        }
    }

    private var addToSearchButton: some View {
        Button {
            NotificationCenter.default.post(
                name: .searchAddTokens,
                object: [SearchToken.structured(namespace: .circle,
                                               value: vm.circle.title,
                                               negated: false)])
            dismiss()
        } label: {
            Image(systemName: "magnifyingglass.badge.plus")
                .font(.body.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .shadow(color: Color.black.opacity(0.15), radius: 2)
        }
        .accessibilityLabel("加入搜索")
    }

    // MARK: - 长按上下文菜单（复用首页 WorkContextActionRouter）

    private var isDetachedOrigin: Bool {
        originRoute?.isDetachedFromActiveSite(auth: auth) ?? false
    }

    /// 与首页同一状态机：copy 始终可用；favourite/mark/addToPlaylist 要求登录，
    /// 未登录经当前 FloatingPanelCoordinator 弹 LoginPromptFloatingCard，确认后本页 present LoginView。
    private var contextRouter: WorkContextActionRouter {
        WorkContextActionRouter(
            auth: auth,
            library: library,
            floatingPanel: floatingPanel,
            isDetachedOrigin: isDetachedOrigin,
            onLogin: { showLogin = true }
        )
    }

    /// favourite 动态文案/图标/禁用态（读 UserLibraryService 权威状态）。
    private func favouriteLabel(_ work: Work) -> (title: String, image: String, disabled: Bool) {
        let disabled = isDetachedOrigin || contextRouter.favouriteInProgress(for: work.id) || auth.isVerifyingCloudSession
        return (contextRouter.favouriteTitle(for: work.id),
                contextRouter.favouriteImage(for: work.id),
                disabled)
    }

    @ViewBuilder
    private var content: some View {
        NeiroSkeletonCrossfade(isLoading: vm.isLoading) {
            WorkGridSkeleton()
                .padding(.horizontal, 16)
                .frame(minHeight: 300, alignment: .top)
        } content: {
            if vm.works.isEmpty, let error = vm.error {
                EmptyStateView(
                    title: "加载失败",
                    systemImage: "wifi.exclamationmark",
                    message: LocalizedStringKey(error),
                    actionTitle: "重试",
                    action: { Task { await vm.loadFirst() } }
                )
            } else if vm.works.isEmpty {
                EmptyStateView(title: "暂无作品",
                               systemImage: "person.2",
                               message: "该社团下没有作品")
            } else {
                PaginatedWorkListContent(
                    works: vm.works,
                    coverURLs: vm.coverURLs,
                    page: $vm.currentPage,
                    totalPages: vm.totalPages,
                    pageSize: $vm.pageSize,
                    totalCount: vm.totalCount,
                    onTapWork: { work in selectedWork = work },
                    onContextAction: contextRouter.handle,
                    favouriteLabel: favouriteLabel,
                    onApply: {
                        vm.beginPageTransition()
                        Task { await vm.goToPage(vm.currentPage) }
                    },
                    showsEmptyState: false,
                    showsBlockedNotice: false
                )
            }
        }
    }
}
