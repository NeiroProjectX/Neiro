import SwiftUI

/// 按社团浏览作品，沿用父导航栈进入详情。
struct CircleWorksView: View {
    @State private var vm: CircleWorksViewModel
    @State private var selectedWork: Work?
    @Environment(\.dismiss) private var dismiss
    @Environment(AuthSession.self) private var auth
    @Environment(UserLibraryService.self) private var library
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @State private var showLogin = false

    private let isSheetPresentation: Bool

    init(circle: Work.Circle, api: AsmrAPI, isSheetPresentation: Bool = false) {
        _vm = State(initialValue: CircleWorksViewModel(circle: circle, api: api))
        self.isSheetPresentation = isSheetPresentation
    }

    var body: some View {
        applyHeader(to: scrollBody)
            .navigationDestination(item: $selectedWork) { work in
                WorkDetailView(work: work, api: vm.api)
            }
            .task { if vm.works.isEmpty { await vm.loadFirst() } }
            .sheet(isPresented: $showLogin) { LoginView() }
    }

    @ViewBuilder
    private var scrollBody: some View {
        if isSheetPresentation {
            pagedScroll
        } else {
            pagedScroll
                .neiroRefreshable { await vm.loadFirst() }
        }
    }

    private var pagedScroll: some View {
        PagedScrollView(page: [vm.currentPage, vm.pageSize]) {
            VStack(spacing: 0) {
                if !isSheetPresentation {
                    Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
                }
                WorksFilterBar(
                    order: $vm.order,
                    sort: $vm.sort,
                    subtitle: $vm.subtitle,
                    totalCount: vm.totalCount,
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
                }
        } else {
            content
                .transparentHeader(.secondary, vm.circle.title, onBack: { dismiss() }) {
                    addToSearchButton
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

    /// 与首页同一状态机：copy 始终可用；favourite/mark/addToPlaylist 要求登录，
    /// 未登录经全局 FloatingPanelCoordinator 弹 LoginPromptFloatingCard，确认后本页 present LoginView。
    private var contextRouter: WorkContextActionRouter {
        WorkContextActionRouter(
            auth: auth,
            library: library,
            floatingPanel: floatingPanel,
            onLogin: { showLogin = true }
        )
    }

    /// favourite 动态文案/图标/禁用态（读 UserLibraryService 权威状态）。
    private func favouriteLabel(_ work: Work) -> (title: String, image: String, disabled: Bool) {
        let disabled = contextRouter.favouriteInProgress(for: work.id) || auth.isVerifyingAccount
        return (contextRouter.favouriteTitle(for: work.id),
                contextRouter.favouriteImage(for: work.id),
                disabled)
    }

    @ViewBuilder
    private var content: some View {
        if vm.isLoading && vm.works.isEmpty {
            LoadingView(text: "加载中…").frame(minHeight: 300)
        } else if vm.works.isEmpty, let error = vm.error {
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
            // 刷新时保留旧网格，避免内容闪空。
            if vm.isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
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
                onApply: { Task { await vm.goToPage(vm.currentPage) } },
                showsEmptyState: false
            )
        }
    }
}
