import SwiftUI

/// 展示并筛选播放列表，提供创建与详情入口。
/// 系统收藏由“我的收藏”呈现，服务端标记列表保留在播放列表中。
struct PlaylistsView: View {
    @Environment(PlaylistService.self) private var playlists
    @Environment(AuthSession.self) private var auth
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel

    @State private var filter: PlaylistFilter = .all
    @State private var page: Int = 1
    @State private var pageSize: Int = 20
    @State private var paginationContext = PaginationContext()
    @State private var selectedPlaylist: PlaylistSummary?
    @State private var showLogin = false
    @State private var scrollTracker = NeiroScrollOffsetTracker()
    @State private var scrollTopAnchor = UUID()
    @State private var scrollBottomAnchor = UUID()
    @State private var showsQuickScrollButtons = false
    @State private var showsScrollToBottomButton = true
    @State private var hideQuickButtonsTask: Task<Void, Never>?
    @State private var viewportController = NeiroScrollViewportController()
    @ScaledMetric(relativeTo: .subheadline) private var playlistTitleSize: CGFloat = 20

    var body: some View {
        ScrollViewReader { scrollProxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                VStack(spacing: 0) {
                    Color.clear
                        .frame(height: 1)
                        .id(scrollTopAnchor)
                    Color.clear.frame(height: TransparentHeaderStyle.secondary.visualHeight)
                    if !auth.isCloudAuthenticated {
                        notAuthenticatedView
                    } else {
                        VStack(spacing: 12) {
                            if !auth.isSelfHostedCloudSession {
                                filterBar
                                    .modifier(NeiroScrollFadeOutModifier(tracker: scrollTracker, fadeStart: 8, fadeEnd: 24))
                            }
                            contentSection
                        }
                    }
                    Color.clear
                        .frame(height: 1)
                        .id(scrollBottomAnchor)
                }
                .miniPlayerContentPadding()
            }
            .scrollIndicators(.hidden)
            .neiroScrollViewport(topOverscrollPolicy: .bounded(maxDistance: 52), controller: viewportController) { offset in
                handlePlaylistScrollOffset(offset)
            }

                NeiroScrollQuickButtonsOverlay(
                    isVisible: showsQuickScrollButtons,
                    showsScrollToBottom: showsScrollToBottomButton,
                    onScrollToTop: {
                        if viewportController.scrollToTop(animated: true) { return }
                        withAnimation(.easeInOut(duration: 0.28)) {
                            scrollProxy.scrollTo(scrollTopAnchor, anchor: .top)
                        }
                    },
                    onScrollToBottom: {
                        if viewportController.scrollToBottom(animated: true) { return }
                        withAnimation(.easeInOut(duration: 0.28)) {
                            scrollProxy.scrollTo(scrollBottomAnchor, anchor: .bottom)
                        }
                    }
                )
            }
            .transparentHeader(.secondary, NeiroLocalization.string("播放列表"), onBack: { dismiss() }) {
                if auth.isCloudAuthenticated {
                    Button { presentCreatePlaylist() } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(colorScheme == .dark ? .white : NeiroTheme.textPrimary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("新建播放列表")
                }
            } subbar: {
                if auth.isCloudAuthenticated && !auth.isSelfHostedCloudSession {
                    NeiroDockedTransitionHost(
                        tracker: scrollTracker,
                        dockStart: 10,
                        dockEnd: 26
                    ) {
                        compactFilterSubbar
                    }
                }
            }
        }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .onDisappear {
            hideQuickButtonsTask?.cancel()
            hideQuickButtonsTask = nil
        }
        .navigationDestination(item: $selectedPlaylist) { playlist in
            PlaylistDetailView(playlist: playlist)
        }
        .sheet(isPresented: $showLogin) {
            LoginView()
        }
        .task(id: taskKey) {
            guard !Task.isCancelled else { return }
            let key = taskKey
            page = paginationContext.page(for: key, retaining: page)
            await playlists.ensureSynced()
            guard !Task.isCancelled, taskKey == key, auth.isCloudAuthenticated else { return }
            let cached = partition
            guard cached.state != .loaded || cached.page != page || cached.pageSize != pageSize else { return }
            await playlists.loadList(filter: effectiveFilter, page: page, pageSize: pageSize)
        }
        .onChange(of: partition.totalPages) { _, newTotal in
            let shPlaylists: [LocalPersonalPlaylist] = auth.isSelfHostedCloudSession
                ? SelfHostedServerStore.shared.activeServer.map { ExternalPersonalLibraryStore.shared.playlists(for: .selfHosted($0.id)) } ?? []
                : []
            guard shPlaylists.isEmpty else { return }
            let clamped = max(1, newTotal)
            if page > newTotal, page != clamped {
                page = clamped
                Task { await playlists.loadList(filter: effectiveFilter, page: clamped, pageSize: pageSize) }
            }
        }
    }

    private func presentCreatePlaylist() {
        guard auth.isCloudAuthenticated else { return }
        floatingPanel.presentSheet(
            CreatePlaylistView(onCreateSuccess: { floatingPanel.dismiss() }),
            detents: [.height(340)]
        )
    }

    @ViewBuilder
    private var contentSection: some View {
        let p = partition
        let shServer = auth.isSelfHostedCloudSession ? SelfHostedServerStore.shared.activeServer : nil
        let shPlaylists: [LocalPersonalPlaylist] = shServer.map {
            ExternalPersonalLibraryStore.shared.playlists(for: .selfHosted($0.id))
        } ?? []
        let isPlaylistLoading: Bool = {
            if case .loading = p.state, p.playlists.isEmpty, shPlaylists.isEmpty { return true }
            return false
        }()
        NeiroSkeletonCrossfade(isLoading: isPlaylistLoading) {
            PlaylistListSkeleton(count: 5, horizontalPadding: 20)
                .frame(minHeight: 300, alignment: .top)
        } content: {
            if case .error(let msg) = p.state, p.playlists.isEmpty, shPlaylists.isEmpty {
                errorRetryView(message: msg)
            } else if p.playlists.isEmpty && shPlaylists.isEmpty {
                emptyView
            } else if let shServer, !shPlaylists.isEmpty {
                let merged = SelfHostedUnifiedPlaylistItem.merge(local: shPlaylists, catalog: visiblePlaylists)
                let totalCount = merged.count
                let size = max(1, pageSize)
                let totalPages = Pagination.pageCount(totalCount: totalCount, pageSize: size)
                let clampedPage = min(max(1, page), totalPages)
                let start = (clampedPage - 1) * size
                let end = min(totalCount, start + size)
                let pageItems = start < end ? Array(merged[start..<end]) : []

                VStack(alignment: .leading, spacing: 12) {
                    if case .loading = p.state, visiblePlaylists.isEmpty {
                        PlaylistListSkeleton(count: 2, horizontalPadding: 20)
                    }
                    LazyVStack(spacing: 12) {
                        ForEach(pageItems) { item in
                            switch item {
                            case .local(let pl):
                                NavigationLink {
                                    LocalPersonalPlaylistDetailView(playlistID: pl.id, scope: .selfHosted(shServer.id))
                                } label: {
                                    LocalPersonalPlaylistCardRow(playlist: pl, scope: .selfHosted(shServer.id), resolvedSiteCodes: [])
                                }
                                .buttonStyle(.plain)
                            case .catalog(let summary):
                                playlistCard(summary)
                            }
                        }
                    }
                    .padding(.horizontal, 14)

                    NumericPaginationBar(
                        page: $page,
                        totalPages: totalPages,
                        pageSize: $pageSize,
                        totalCount: totalCount
                    )
                    .padding(.horizontal, 14)
                    .onChange(of: totalPages) { _, newTotal in
                        let clamped = max(1, newTotal)
                        if page > clamped { page = clamped }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 24) {
                    if visiblePlaylists.isEmpty {
                        emptyView
                    } else {
                        playlistGrid
                        if p.totalCount > 0 {
                            NumericPaginationBar(
                                page: $page,
                                totalPages: p.totalPages,
                                pageSize: $pageSize,
                                totalCount: p.totalCount,
                                onApply: { Task { await playlists.loadList(filter: effectiveFilter, page: page, pageSize: pageSize) } }
                            )
                            .padding(.horizontal, 14)
                        }
                    }
                }
            }
        }
    }

    private var effectiveFilter: PlaylistFilter {
        auth.isSelfHostedCloudSession ? .owned : filter
    }

    private var taskKey: String {
        "\(effectiveFilter.rawValue)|\(auth.isCloudAuthenticated)|\(auth.effectiveCloudSessionRevision)"
    }

    private var partition: PlaylistService.ListPartition {
        playlists.partition(for: effectiveFilter)
    }


    private var filterBar: some View {
        HStack(spacing: 8) {
            ForEach(PlaylistFilter.allCases) { f in
                filterTab(f)
            }
        }
        .padding(.horizontal, 14)
    }

    private var compactFilterSubbar: some View {
        HStack(spacing: 8) {
            ForEach(PlaylistFilter.allCases) { f in
                let selected = filter == f
                Button {
                    filter = f
                } label: {
                    Text(f.displayName)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .neiroSelection(isSelected: selected, compact: true)
                        .frame(height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, -14)
        .padding(.bottom, 4)
    }

    private func handlePlaylistScrollOffset(_ newOffset: CGFloat) {
        scrollTracker.offset = newOffset
        let canScrollBottom = viewportController.distanceToBottom > 110
        if showsScrollToBottomButton != canScrollBottom {
            showsScrollToBottomButton = canScrollBottom
        }
        if newOffset > 68 {
            if !showsQuickScrollButtons { showsQuickScrollButtons = true }
            hideQuickButtonsTask?.cancel()
            hideQuickButtonsTask = Task {
                try? await Task.sleep(nanoseconds: 1_800_000_000)
                guard !Task.isCancelled else { return }
                showsQuickScrollButtons = false
            }
        } else {
            hideQuickButtonsTask?.cancel()
            if showsQuickScrollButtons { showsQuickScrollButtons = false }
        }
    }

    private func filterTab(_ f: PlaylistFilter) -> some View {
        let selected = filter == f
        return Button {
            filter = f
        } label: {
            Text(f.displayName)
                .fixedSize(horizontal: true, vertical: false)
                .frame(maxWidth: .infinity, alignment: .center)
                .neiroSelection(isSelected: selected)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 服务端使用 UUID 作为 id，系统标记由 name 识别；过滤只影响此页展示。
    private var visiblePlaylists: [PlaylistSummary] {
        partition.playlists.filter {
            $0.name != UserLibraryService.likedPlaylistName
        }
    }


    private var playlistGrid: some View {
        LazyVStack(spacing: 12) {
            ForEach(visiblePlaylists) { playlist in
                playlistCard(playlist)
            }
        }
        .padding(.horizontal, 14)
    }

    private func playlistCard(_ playlist: PlaylistSummary) -> some View {
        Button {
            selectedPlaylist = playlist
        } label: {
            HStack(alignment: .center, spacing: 10) {
                HStack(alignment: .center, spacing: 16) {
                    PlaylistCover(playlist: playlist)
                        .frame(width: 70, height: 70)

                    let roleLabel: String? = playlist.isSystemPlaylist
                        ? "系统"
                        : (playlist.isOwned(by: currentUserName) ? "我的" : nil)
                    let metaLine = PlaylistMetadataText.catalogLine(
                        worksCount: playlist.worksCount,
                        roleLabel: roleLabel,
                        privacy: playlist.privacy
                    )
                    PlaylistRowTextLayout {
                        Text(playlist.displayName.neiroLocalized)
                            .font(.system(size: playlistTitleSize, weight: .semibold))
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .lineLimit(1)
                            .fixedSize(horizontal: false, vertical: true)
                    } metadata: {
                        if !metaLine.isEmpty {
                            Text(verbatim: metaLine)
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(NeiroTheme.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12))
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(14)
            .neiroCardSurface(cornerRadius: 15)
        }
        .buttonStyle(.plain)
    }

    private var currentUserName: String {
        auth.effectiveCloudUserName
    }


    private var emptyView: some View {
        EmptyStateView(
            title: LocalizedStringKey(partition.totalPages > 1 ? "本页暂无可显示的播放列表" : (effectiveFilter == .owned ? "还没有自己的播放列表" : "暂无播放列表")),
            systemImage: "rectangle.stack.badge.plus",
            message: effectiveFilter == .owned ? "创建或收藏歌单后将显示在这里" : "收藏推荐歌单后将显示在这里"
        )
        .frame(minHeight: 320)
    }

    private func errorRetryView(message: String) -> some View {
        EmptyStateView(
            title: "加载失败",
            systemImage: "wifi.exclamationmark",
            message: LocalizedStringKey(message),
            actionTitle: "重试",
            action: { Task { await playlists.loadList(filter: effectiveFilter, page: page, pageSize: pageSize) } }
        )
        .frame(minHeight: 280)
    }

    private var notAuthenticatedView: some View {
        VStack(spacing: 14) {
            Image(systemName: "person.crop.circle.badge.questionmark")
                .font(.system(size: 48))
                .foregroundStyle(NeiroTheme.textSecondary)
            Text(LocalizedStringKey(auth.isSelfHostedCloudSession ? "请登录当前自建服务器" : "请先登录 asmr.one 账户"))
                .font(.headline)
                .foregroundStyle(NeiroTheme.textPrimary)
            if !auth.isSelfHostedCloudSession {
                Text("登录后可管理你的播放列表")
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textSecondary)
            }
            Button("登录") {
                if auth.isSelfHostedCloudSession {
                    SelfHostedLoginPresenter.presentActiveServerEditor()
                } else {
                    showLogin = true
                }
            }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 22)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(NeiroTheme.accentCrimson))
        }
        .frame(maxWidth: .infinity, minHeight: 260)
    }
}
