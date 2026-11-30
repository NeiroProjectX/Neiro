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
        PagedScrollView(page: [page, pageSize]) {
            VStack(spacing: 0) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
                contentBody
            }
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .neiroRefreshable {
            if auth.state == .authenticated, library.likedPlaylistId != nil {
                page = 1
                await library.refreshFavourites()
            }
        }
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
            guard !Task.isCancelled, taskKey == key, auth.state == .authenticated,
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
        let disabled = contextRouter.favouriteInProgress(for: work.id) || auth.isVerifyingAccount
        return (contextRouter.favouriteTitle(for: work.id),
                contextRouter.favouriteImage(for: work.id),
                disabled)
    }

    @ViewBuilder
    private var contentBody: some View {
        let coverURLs = buildCoverURLs()
        let s = library.favouritesState
        let isEmpty = library.favouritesWorks.isEmpty
        if auth.state != .authenticated {
            notAuthenticatedView
        } else if library.discoverState == .notFound {
            discoverUnavailableView(message: "未找到系统收藏列表")
        } else if case .error(let msg) = library.discoverState {
            discoverUnavailableView(message: msg, retryable: true)
        } else if library.likedPlaylistId == nil {
            ProgressView("正在准备收藏列表…")
                .frame(maxWidth: .infinity, minHeight: 200)
        } else if isEmpty, case .loading = s {
            LoadingView(text: "加载收藏列表…", fillsSpace: true)
                .frame(minHeight: 300)
        } else if isEmpty, case .idle = s {
            LoadingView(text: "加载收藏列表…", fillsSpace: true)
                .frame(minHeight: 300)
        } else if isEmpty, case .error(let msg) = s {
            errorRetryView(message: msg)
        } else if isEmpty, case .loaded = s {
            emptyStateView
        } else {
            // old data + loading：保留列表 + 顶部小 spinner 行。
            if case .loading = s, !isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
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
        }
    }

    private var taskKey: String {
        "\(library.likedPlaylistId ?? "")|\(auth.state)|\(auth.sessionRevision)"
    }

    /// 由当前列表作品构造封面 URL 映射（同 HomeViewModel 模式）。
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
            Text("请先登录 asmr.one 账户")
                .font(.headline)
                .foregroundStyle(NeiroTheme.textPrimary)
            Text("登录后可同步收藏的系统播放列表")
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textSecondary)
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
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 44))
                .foregroundStyle(NeiroTheme.textSecondary)
            Text(LocalizedStringKey(message))
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textSecondary)
                .multilineTextAlignment(.center)
            Button("重试") {
                Task { await library.loadFavourites(page: page, pageSize: pageSize) }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 22)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(NeiroTheme.accentCrimson))
        }
        .frame(maxWidth: .infinity, minHeight: 240)
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Image(systemName: "bookmark")
                .font(.system(size: 44))
                .foregroundStyle(NeiroTheme.textSecondary)
            Text("收藏列表为空")
                .font(.headline)
                .foregroundStyle(NeiroTheme.textPrimary)
            Text("在作品详情页点击收藏即可加入")
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textSecondary)
        }
        .frame(maxWidth: .infinity, minHeight: 260)
    }
}
