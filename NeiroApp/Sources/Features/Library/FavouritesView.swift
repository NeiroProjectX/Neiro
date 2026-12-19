import SwiftUI

/// 分页展示当前账户的收藏，由 `UserLibraryService` 统一维护收藏状态。
/// 取消收藏后同步移除列表项；未登录或系统列表尚未发现时显示明确状态。
struct FavouritesView: View {
    @Environment(UserLibraryService.self) private var library
    @Environment(AuthSession.self) private var auth
    @Environment(\.asmrAPI) private var api
    @Environment(\.dismiss) private var dismiss
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @State private var showLogin = false

    @State private var page: Int = 1
    @State private var pageSize: Int = 20
    @State private var paginationContext = PaginationContext()
    @State private var selectedWork: Work?

    var body: some View {
        PagedScrollView(
            page: [page, pageSize],
            showsQuickScrollButtons: true,
            topOverscrollPolicy: .bounded(maxDistance: 52)
        ) {
            VStack(spacing: 0) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
                contentBody
            }
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .transparentHeader(.secondary, NeiroLocalization.string("我的收藏")) { dismiss() }
        .background(NeiroTheme.background)
        .navigationDestination(item: $selectedWork) { work in
            if let api { WorkDetailView(work: work, api: api) }
        }
        .task(id: taskKey) {
            guard !Task.isCancelled else { return }
            let key = taskKey
            page = paginationContext.page(for: key, retaining: page)
            await library.ensureSynced()
            guard !Task.isCancelled, taskKey == key, auth.isCloudAuthenticated,
                  library.likedPlaylistId != nil else { return }
            guard library.favouritesState != .loaded || library.favouritesPage != page
                    || library.favouritesPageSize != pageSize else { return }
            await library.loadFavourites(page: page, pageSize: pageSize)
        }
        .onChange(of: library.favouritesTotalPages) { _, newTotal in
            let clamped = max(1, newTotal)
            if page > newTotal, page != clamped {
                page = clamped
                Task { await library.loadFavourites(page: clamped, pageSize: pageSize) }
            }
        }
        .sheet(isPresented: $showLogin) { LoginView() }
    }

    // MARK: - 长按菜单

    /// 写入操作要求登录，登录提示由当前页面呈现。
    private var contextRouter: WorkContextActionRouter {
        WorkContextActionRouter(
            auth: auth,
            library: library,
            floatingPanel: floatingPanel,
            onLogin: { showLogin = true }
        )
    }

    private func favouriteLabel(_ work: Work) -> (title: String, image: String, disabled: Bool) {
        let disabled = contextRouter.favouriteInProgress(for: work.id) || auth.isVerifyingCloudSession
        return (contextRouter.favouriteTitle(for: work.id),
                contextRouter.favouriteImage(for: work.id),
                disabled)
    }

    @ViewBuilder
    private var contentBody: some View {
        let coverURLs = buildCoverURLs()
        let s = library.favouritesState
        let isEmpty = library.favouritesWorks.isEmpty
        let isLoadingSkeleton = auth.isCloudAuthenticated
            && library.discoverState != .notFound
            && { if case .error = library.discoverState { return false }; return true }()
            && isEmpty
            && (library.likedPlaylistId == nil || s == .loading || s == .idle)
        NeiroSkeletonCrossfade(isLoading: isLoadingSkeleton) {
            WorkGridSkeleton()
                .padding(.horizontal, 16)
                .frame(minHeight: 300, alignment: .top)
        } content: {
            if !auth.isCloudAuthenticated {
                notAuthenticatedView
            } else if library.discoverState == .notFound {
                discoverUnavailableView(message: "未找到系统收藏列表")
            } else if case .error(let msg) = library.discoverState {
                discoverUnavailableView(message: msg, retryable: true)
            } else if isEmpty, case .error(let msg) = s {
                errorRetryView(message: msg)
            } else if isEmpty, case .loaded = s {
                emptyStateView
            } else {
                PaginatedWorkListContent(
                    works: library.favouritesWorks,
                    coverURLs: coverURLs,
                    page: $page,
                    totalPages: library.favouritesTotalPages,
                    pageSize: $pageSize,
                    totalCount: library.favouritesTotalCount,
                    onTapWork: { work in selectedWork = work },
                    onContextAction: contextRouter.handle,
                    favouriteLabel: favouriteLabel,
                    onApply: { Task { await library.loadFavourites(page: page, pageSize: pageSize) } },
                    showsEmptyState: false,
                    appliesBlocklist: false
                )
                .opacity(s == .loading ? 0.55 : 1.0)
            }
        }
    }

    private var taskKey: String {
        "\(library.likedPlaylistId ?? "")|\(auth.isCloudAuthenticated)|\(auth.effectiveCloudSessionRevision)"
    }

    private func buildCoverURLs() -> [Int: URL] {
        guard let api else { return [:] }
        var urls: [Int: URL] = [:]
        for work in library.favouritesWorks where urls[work.id] == nil {
            urls[work.id] = api.coverURL(workId: work.id, type: "main")
        }
        return urls
    }

    // MARK: - 状态视图

    private var notAuthenticatedView: some View {
        VStack(spacing: 14) {
            Image(systemName: "person.crop.circle.badge.questionmark")
                .font(.system(size: 48))
                .foregroundStyle(NeiroTheme.textSecondary)
            Text(LocalizedStringKey(auth.isSelfHostedCloudSession ? "请登录当前自建服务器" : "请先登录 asmr.one 账户"))
                .font(.headline)
                .foregroundStyle(NeiroTheme.textPrimary)
            if !auth.isSelfHostedCloudSession {
                Text("登录后可同步收藏的系统播放列表")
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textSecondary)
            } else {
                Button("登录") { SelfHostedLoginPresenter.presentActiveServerEditor() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(NeiroTheme.accentCrimson))
            }
        }
        .frame(maxWidth: .infinity, minHeight: 260)
    }

    private func discoverUnavailableView(message: String, retryable: Bool = false) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "bookmark.slash")
                .font(.system(size: 48))
                .foregroundStyle(NeiroTheme.textSecondary)
            Text("收藏列表不可用")
                .font(.headline)
                .foregroundStyle(NeiroTheme.textPrimary)
            Text(LocalizedStringKey(message))
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textSecondary)
                .multilineTextAlignment(.center)
            if retryable {
                Button("重试") {
                    Task { await library.ensureSynced() }
                }
                .buttonStyle(NeiroTextActionStyle())
            }
        }
        .frame(maxWidth: .infinity, minHeight: 260)
    }

    private func errorRetryView(message: String) -> some View {
        EmptyStateView(
            title: "加载失败",
            systemImage: "wifi.exclamationmark",
            message: LocalizedStringKey(message),
            actionTitle: "重试",
            action: { Task { await library.loadFavourites(page: page, pageSize: pageSize) } }
        )
        .frame(minHeight: 280)
    }

    private var emptyStateView: some View {
        EmptyStateView(
            title: "暂无收藏作品",
            systemImage: "bookmark",
            message: "收藏的作品将汇总在这里"
        )
        .frame(minHeight: 320)
    }
}
