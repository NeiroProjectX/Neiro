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
    @State private var trackPage: Int = 1
    @State private var trackPageSize: Int = 20
    @State private var contentMode: LibraryContentMode = .works
    @State private var didSelectInitialMode = false
    @State private var paginationContext = PaginationContext()
    @State private var selectedWork: Work?

    private var selfHostedHasFavouriteTracks: Bool {
        guard auth.isSelfHostedCloudSession,
              let server = SelfHostedServerStore.shared.activeServer else { return false }
        return !ExternalPersonalLibraryStore.shared.favouriteFileTreeTracks(scope: .selfHosted(server.id)).isEmpty
    }

    var body: some View {
        let hasTracks = selfHostedHasFavouriteTracks
        let activeMode: LibraryContentMode = hasTracks ? contentMode : .works
        PagedScrollView(
            page: "\(activeMode.rawValue)|\(page)|\(pageSize)|\(trackPage)|\(trackPageSize)",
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
        .transparentHeader(.secondary, NeiroLocalization.string("我的收藏"), onBack: { dismiss() }) {
            if hasTracks {
                CatalogContentModeToggleButton(mode: $contentMode)
            }
        }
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
        .onChange(of: library.favouritesState, initial: true) { _, newState in
            guard !didSelectInitialMode, auth.isSelfHostedCloudSession,
                  let server = SelfHostedServerStore.shared.activeServer else { return }
            switch newState {
            case .loaded:
                didSelectInitialMode = true
                if library.favouritesWorks.isEmpty,
                   !ExternalPersonalLibraryStore.shared.favouriteFileTreeTracks(scope: .selfHosted(server.id)).isEmpty {
                    contentMode = .tracks
                }
            case .error:
                didSelectInitialMode = true
                if !ExternalPersonalLibraryStore.shared.favouriteFileTreeTracks(scope: .selfHosted(server.id)).isEmpty {
                    contentMode = .tracks
                }
            case .idle, .loading:
                break
            }
        }
        .onChange(of: auth.effectiveCloudSessionRevision) { _, _ in
            contentMode = .works
            didSelectInitialMode = false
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
        let s = library.favouritesState
        let isEmpty = library.favouritesWorks.isEmpty
        let selfHostedScope: ExternalLibraryScope? = auth.isSelfHostedCloudSession
            ? SelfHostedServerStore.shared.activeServer.map { .selfHosted($0.id) }
            : nil
        let shFileTreeTracks: [LocalFileTreeTrackRecord] = selfHostedScope.map {
            ExternalPersonalLibraryStore.shared.favouriteFileTreeTracks(scope: $0)
        } ?? []
        let activeMode: LibraryContentMode = (selfHostedScope != nil && !shFileTreeTracks.isEmpty) ? contentMode : .works
        let isLoadingCatalogWorks = auth.isCloudAuthenticated
            && library.discoverState != .notFound
            && { if case .error = library.discoverState { return false }; return true }()
            && (s == .loading || (isEmpty && (library.likedPlaylistId == nil || s == .idle)))

        if !auth.isCloudAuthenticated {
            notAuthenticatedView
        } else if activeMode == .tracks, let selfHostedScope {
            if shFileTreeTracks.isEmpty {
                emptyTracksView
            } else {
                let slice = LibrarySingleKindSlice.slice(shFileTreeTracks, page: trackPage, pageSize: trackPageSize)
                VStack(alignment: .leading, spacing: 16) {
                    FileTreeTracksLibrarySection(
                        scope: selfHostedScope,
                        tracks: slice.items,
                        showsSiteCode: false,
                        onOpenDirectory: { track in
                            SelfHostedDirectoryJumpTarget.navigate(for: track, scope: selfHostedScope)
                        },
                        onOpenTrack: { track in
                            openSelfHostedTrack(track, scope: selfHostedScope)
                        }
                    )
                    NumericPaginationBar(
                        page: $trackPage,
                        totalPages: slice.totalPages,
                        pageSize: $trackPageSize,
                        totalCount: slice.totalCount
                    )
                    .padding(.horizontal, 14)
                    .onChange(of: slice.totalPages) { _, newTotal in
                        let clamped = max(1, newTotal)
                        if trackPage > clamped { trackPage = clamped }
                    }
                }
                .id("sh-fav-tracks-\(trackPage)-\(trackPageSize)")
            }
        } else {
            NeiroSkeletonCrossfade(isLoading: isLoadingCatalogWorks) {
                WorkGridSkeleton()
                    .padding(.horizontal, 16)
                    .frame(minHeight: 300, alignment: .top)
            } content: {
                if library.discoverState == .notFound {
                    discoverUnavailableView(message: "未找到系统收藏列表")
                } else if case .error(let msg) = library.discoverState {
                    discoverUnavailableView(message: msg, retryable: true)
                } else if isEmpty, case .error(let msg) = s {
                    errorRetryView(message: msg)
                } else if isEmpty {
                    emptyStateView
                } else {
                    let coverURLs = buildCoverURLs(for: library.favouritesWorks)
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
                        onApply: {
                            library.beginFavouritesPageTransition()
                            Task { await library.loadFavourites(page: page, pageSize: pageSize) }
                        },
                        showsEmptyState: false,
                        appliesBlocklist: false
                    )
                }
            }
        }
    }

    private func openSelfHostedTrack(_ track: LocalFileTreeTrackRecord, scope: ExternalLibraryScope) {
        if track.isSourceRemoved {
            ExternalRemovedRecordConfirmation.present(
                title: track.trackTitle,
                isWebWork: false,
                floatingPanel: floatingPanel
            ) {
                ExternalPersonalLibraryStore.shared.removeFileTreeTrack(scope: scope, trackIdentityKey: track.trackIdentityKey)
            }
        } else {
            _ = ExternalLibraryPlaybackHelper.playSelfHostedTrack(track, api: api)
        }
    }

    private var emptyTracksView: some View {
        EmptyStateView(
            title: "暂无目录单曲",
            systemImage: "music.note",
            message: "收藏的目录单曲将汇总在这里"
        )
        .frame(minHeight: 320)
    }

    private var taskKey: String {
        "\(library.likedPlaylistId ?? "")|\(auth.isCloudAuthenticated)|\(auth.effectiveCloudSessionRevision)"
    }

    private func buildCoverURLs(for works: [Work]) -> [Int: URL] {
        guard let api else { return [:] }
        var urls: [Int: URL] = [:]
        for work in works where urls[work.id] == nil {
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
