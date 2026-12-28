import SwiftUI

/// 按年龄分级浏览作品，提供分页、筛选与统一的作品操作菜单。
struct AgeWorksView: View {
    @State private var vm: AgeWorksViewModel
    @State private var selectedWork: Work?
    @State private var showLogin = false
    @Environment(\.dismiss) private var dismiss
    @Environment(AuthSession.self) private var auth
    @Environment(UserLibraryService.self) private var library
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(BlocklistStore.self) private var blocklist: BlocklistStore?
    @State private var scrollTracker = NeiroScrollOffsetTracker()

    private let isSheetPresentation: Bool
    private let originRoute: APIOriginRoute?

    init(group: AgeWorksViewModel.Group, api: AsmrAPI, isSheetPresentation: Bool = false, originRoute: APIOriginRoute? = nil) {
        _vm = State(initialValue: AgeWorksViewModel(group: group, api: api, originRoute: originRoute))
        self.isSheetPresentation = isSheetPresentation
        self.originRoute = originRoute
    }

    private var isDetachedOrigin: Bool {
        originRoute?.isDetachedFromActiveSite(auth: auth) ?? false
    }

    /// 复用统一作品操作路由，登录流程在当前页面内呈现。
    private var contextRouter: WorkContextActionRouter {
        WorkContextActionRouter(
            auth: auth,
            library: library,
            floatingPanel: floatingPanel,
            isDetachedOrigin: isDetachedOrigin,
            onLogin: { showLogin = true }
        )
    }

    /// 从收藏服务读取状态；未登录时仍可点击，以进入登录流程。
    private func favouriteLabel(_ work: Work) -> (title: String, image: String, disabled: Bool) {
        let disabled = isDetachedOrigin
            || contextRouter.favouriteInProgress(for: work.id)
            || auth.isVerifyingCloudSession
        return (contextRouter.favouriteTitle(for: work.id),
                contextRouter.favouriteImage(for: work.id),
                disabled)
    }

    private func handleContextAction(_ work: Work, _ action: WorkContextAction) {
        contextRouter.handle(work, action)
    }

    var body: some View {
        applyHeader(to: pagedScroll)
            .environment(\.isDetachedCrossSiteOrigin, isDetachedOrigin)
            .navigationDestination(item: $selectedWork) { work in
                WorkDetailView(work: work, api: vm.api, originRoute: originRoute)
            }
            .sheet(isPresented: $showLogin) {
                LoginView()
            }
            .task { if vm.works.isEmpty { await vm.loadFirst() } }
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
                .neiroSheetHeader(title: vm.group.displayLabel, onClose: nil) {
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
                .transparentHeader(.secondary, vm.group.displayLabel, onBack: { dismiss() }) {
                    EmptyView()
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
                               systemImage: "person.crop.circle.badge.questionmark",
                               message: "该年龄分级下没有作品")
            } else {
                VStack(spacing: 0) {
                    // 请求失败后保留旧作品，并提供错误提示和重试。
                    if let error = vm.error {
                        errorBannerView(error)
                    }
                    MasonryWorkGrid(
                        works: vm.works,
                        coverURLs: vm.coverURLs,
                        onTapWork: { work in selectedWork = work },
                        onContextAction: handleContextAction,
                        favouriteLabel: favouriteLabel,
                        showsBlockedNotice: false
                    )
                    .padding(.horizontal, 14)

                    NumericPaginationBar(
                        page: $vm.currentPage,
                        totalPages: vm.totalPages,
                        pageSize: $vm.pageSize,
                        totalCount: vm.totalCount,
                        onApply: {
                            vm.beginPageTransition()
                            Task { await vm.goToPage(vm.currentPage) }
                        }
                    )
                    .padding(.horizontal, 14)
                    .disabled(vm.isLoading)
                }
            }
        }
    }

    /// 在保留的作品列表上方显示错误和重试入口。
    private func errorBannerView(_ msg: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.exclamationmark")
                .font(.subheadline)
            Text(msg)
                .font(.caption)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button("重试") { Task { await vm.loadFirst() } }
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
}
