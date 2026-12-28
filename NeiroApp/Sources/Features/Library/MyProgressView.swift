import SwiftUI

/// 按评价进度筛选并分页展示作品，由 `UserReviewService` 驱动。
/// 评价进度独立于本地秒级续播位置；切换筛选时重置页码。
struct MyProgressView: View {
    @Environment(UserReviewService.self) private var review
    @Environment(AuthSession.self) private var auth
    @Environment(\.asmrAPI) private var api
    @Environment(\.dismiss) private var dismiss
    @Environment(UserLibraryService.self) private var library
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @State private var showLogin = false

    @State private var filter: ReviewProgress = .marked
    @State private var order: ReviewOrder = .markedAt
    @State private var trackSortOrder: FileTreeTrackSortOrder = .markedAt
    @State private var sort: WorkSort = .desc
    @State private var page: Int = 1
    @State private var pageSize: Int = 20
    @State private var trackPage: Int = 1
    @State private var trackPageSize: Int = 20
    @State private var contentMode: LibraryContentMode = .works
    @State private var didSelectInitialMode = false
    @State private var paginationContext = PaginationContext()
    @State private var selectedWork: Work?
    @State private var isManaging = false
    @State private var selection = ProgressManagementSelection()
    @State private var selectedFileTreeTrackIDs: Set<String> = []
    @State private var isSelectingAll = false
    @State private var isSubmittingBatch = false
    @State private var managementTask: Task<Void, Never>?
    @State private var managementGeneration = 0
    @State private var managementError: String?
    @State private var showSelectionMenu = false
    @State private var showProgressMenu = false
    @State private var batchFailures: [Int: String] = [:]
    @State private var scrollTracker = NeiroScrollOffsetTracker()

    private let filters: [ReviewProgress] = ReviewProgress.allCases

    private var hasDirectoryTracksInProgress: Bool {
        guard auth.isSelfHostedCloudSession,
              let server = SelfHostedServerStore.shared.activeServer else { return false }
        return ExternalPersonalLibraryStore.shared.hasAnyProgressFileTreeTracks(scope: .selfHosted(server.id))
    }

    var body: some View {
        let activeMode: LibraryContentMode = hasDirectoryTracksInProgress ? contentMode : .works
        PagedScrollView(
            page: "\(activeMode.rawValue)|\(trackSortOrder.rawValue)|\(sort.rawValue)|\(page)|\(pageSize)|\(trackPage)|\(trackPageSize)",
            showsQuickScrollButtons: true,
            topOverscrollPolicy: .bounded(maxDistance: 52),
            scrollTracker: scrollTracker
        ) {
            VStack(spacing: 0) {
                Color.clear.frame(height: (TransparentHeaderStyle.secondary.slotHeight
                                           + TransparentHeaderStyle.secondary.contentHeight) / 2)
                if !auth.isCloudAuthenticated {
                    notAuthenticatedView
                } else {
                    filterBar
                        .modifier(NeiroScrollFadeOutModifier(tracker: scrollTracker, fadeStart: 6, fadeEnd: 26))
                    sortBar
                        .modifier(NeiroScrollFadeOutModifier(tracker: scrollTracker, fadeStart: 30, fadeEnd: 50))
                    if isManaging { managementBar }
                    Color.clear.frame(height: 16)
                    contentList
                }
            }
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .transparentHeader(.secondary, NeiroLocalization.string("我的进度"), onBack: { dismiss() }) {
            if auth.isCloudAuthenticated && hasDirectoryTracksInProgress {
                CatalogContentModeToggleButton(mode: $contentMode, isDisabled: managementBusy) {
                    isManaging = false
                    resetManagement()
                }
            }
        } subbar: {
            if auth.isCloudAuthenticated {
                NeiroDockedTransitionHost(
                    tracker: scrollTracker,
                    dockStart: 28,
                    dockEnd: 46
                ) {
                    stickyCompactBar
                }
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
            await review.ensureSynced()
            guard !Task.isCancelled, taskKey == key, auth.isCloudAuthenticated else { return }
            guard review.myListState != .loaded || review.myListStale
                    || review.myFilter != filter || review.myPage != page
                    || review.myPageSize != pageSize || review.myOrder != order || review.mySort != sort else { return }
            await review.loadMyProgress(filter: filter, page: page, pageSize: pageSize, order: order, sort: sort)
        }
        .onChange(of: review.myListStale) { _, stale in
            guard stale, !review.isBatchUpdating, !isSubmittingBatch, auth.isCloudAuthenticated else { return }
            Task { await review.loadMyProgress(filter: filter, page: page, pageSize: pageSize, order: order, sort: sort) }
        }
        .onChange(of: review.myTotalPages) { _, newTotal in
            guard !review.isBatchUpdating else { return }
            let clamped = max(1, newTotal)
            if page > newTotal, page != clamped {
                page = clamped
                Task { await review.loadMyProgress(filter: filter, page: clamped, pageSize: pageSize, order: order, sort: sort) }
            }
        }
        .onChange(of: review.myListState, initial: true) { _, newState in
            guard !didSelectInitialMode, auth.isSelfHostedCloudSession,
                  let server = SelfHostedServerStore.shared.activeServer else { return }
            switch newState {
            case .loaded:
                didSelectInitialMode = true
                if review.myWorks.isEmpty, !sortedFileTreeTracks(for: .selfHosted(server.id)).isEmpty {
                    contentMode = .tracks
                }
            case .error:
                didSelectInitialMode = true
                if !sortedFileTreeTracks(for: .selfHosted(server.id)).isEmpty {
                    contentMode = .tracks
                }
            case .idle, .loading:
                break
            }
        }
        .onChange(of: filter) { _, _ in
            trackPage = 1
            selection.clear()
            selectedFileTreeTrackIDs.removeAll()
        }
        .onChange(of: trackSortOrder) { _, _ in
            trackPage = 1
            selectedFileTreeTrackIDs.removeAll()
        }
        .onChange(of: isSubmittingBatch) { _, updating in
            guard !updating, review.myListStale, auth.isCloudAuthenticated else { return }
            page = min(page, max(1, review.myTotalPages))
            Task { await review.loadMyProgress(filter: filter, page: page, pageSize: pageSize, order: order, sort: sort) }
        }
        .onChange(of: auth.effectiveCloudSessionRevision) { _, _ in
            resetManagement()
            isManaging = false
            contentMode = .works
            didSelectInitialMode = false
        }
        .onChange(of: auth.isCloudAuthenticated) { _, ready in
            if !ready { resetManagement(); isManaging = false }
        }
        .onChange(of: selection.ids) { _, ids in
            managementError = nil
            batchFailures = batchFailures.filter { ids.contains($0.key) }
        }
        .onDisappear { managementTask?.cancel() }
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

    // MARK: - 列表

    private var filterBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                filterCapsules
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity, alignment: .center)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    filterCapsules
                }
                .padding(.horizontal, 14)
            }
        }
        .padding(.vertical, 8)
        .disabled(managementBusy)
    }

    private var sortBar: some View {
        let isTracks = hasDirectoryTracksInProgress && contentMode == .tracks
        return HStack(spacing: 12) {
            if isTracks {
                NeiroCompactMenu {
                    ForEach(FileTreeTrackSortOrder.allCases) { option in
                        NeiroMenuButton(LocalizedStringKey(option.label), isSelected: trackSortOrder == option) {
                            trackSortOrder = option
                            sort = option.defaultAscending ? .asc : .desc
                        }
                        if option != FileTreeTrackSortOrder.allCases.last {
                            Divider().padding(.horizontal, 14)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(LocalizedStringKey(trackSortOrder.label)).lineLimit(1).minimumScaleFactor(0.7)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .frame(minHeight: 44)
                }
                .disabled(managementBusy)
            } else {
                NeiroCompactMenu {
                    ForEach(ReviewOrder.allCases) { option in
                        NeiroMenuButton(LocalizedStringKey(option.label), isSelected: order == option) {
                            sort = option.sortOnSelection(from: sort)
                            order = option
                        }
                        if option != ReviewOrder.allCases.last {
                            Divider().padding(.horizontal, 14)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(LocalizedStringKey(order.label)).lineLimit(1).minimumScaleFactor(0.7)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .frame(minHeight: 44)
                }
                .accessibilityLabel(String(format: NeiroLocalization.string("排序字段：%@"),
                                           NeiroLocalization.string(order.label)))
                .accessibilityHint(order.isAgeOrder ? NeiroLocalization.string("按年龄分级优先排序，保留所有作品") : "")
            }
            Spacer(minLength: 4)
            if isManaging {
                let totalSel = isTracks ? selectedFileTreeTrackIDs.count : selection.count
                HStack(spacing: 4) {
                    if managementBusy { ProgressView().controlSize(.mini) }
                    Text("已选 \(totalSel) 部")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .accessibilityLabel("已选 \(totalSel) 部作品")
            }
            ProgressSortActionButtons(
                isAscending: sort == .asc,
                isManaging: isManaging,
                isCompact: false,
                isSortDisabled: managementBusy,
                isManageDisabled: !isManaging && managementBusy,
                accessibilitySortLabel: String(
                    format: NeiroLocalization.string("当前%@，点击切换排序方向"),
                    NeiroLocalization.string(sort.label)
                ),
                onToggleSort: {
                    sort = sort == .desc ? .asc : .desc
                    if !isTracks && order.isAgeOrder { order = sort == .desc ? .r18 : .allAges }
                },
                onToggleManage: {
                    isManaging.toggle()
                    if !isManaging { resetManagement() }
                }
            )
        }
        .padding(.horizontal, 16)
        .disabled(!isManaging && managementBusy)
    }

    @ViewBuilder
    private var filterCapsules: some View {
        ForEach(filters) { f in
            let selected = f == filter
            Button {
                guard !selected else { return }
                filter = f
            } label: {
                Text(f.localizedKey)
                    .neiroSelection(isSelected: selected)
            }
            .buttonStyle(.plain)
            .frame(height: 44)
            .contentShape(Rectangle())
            .accessibilityLabel(f.localizedDisplayName)
            .accessibilityValue(selected ? NeiroLocalization.string("已选中") : "")
        }
    }

    private var stickyCompactBar: some View {
        let isTracks = hasDirectoryTracksInProgress && contentMode == .tracks
        return HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(filters) { f in
                        let selected = f == filter
                        Button {
                            guard !selected else { return }
                            filter = f
                        } label: {
                            Text(f.localizedKey)
                                .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? .white : NeiroTheme.textSecondary)
                                .padding(.horizontal, 7.5)
                                .padding(.vertical, 3)
                                .background(
                                    selected ? NeiroTheme.accentCrimson : NeiroTheme.controlFill,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(managementBusy)
                    }
                }
            }

            if isTracks {
                NeiroCompactMenu(minHitWidth: 0, minHitHeight: 28) {
                    ForEach(FileTreeTrackSortOrder.allCases) { option in
                        NeiroMenuButton(LocalizedStringKey(option.label), isSelected: trackSortOrder == option) {
                            trackSortOrder = option
                            sort = option.defaultAscending ? .asc : .desc
                        }
                        if option != FileTreeTrackSortOrder.allCases.last {
                            Divider().padding(.horizontal, 14)
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(LocalizedStringKey(trackSortOrder.label))
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                            .fixedSize()
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .padding(.horizontal, 4)
                    .frame(height: 28)
                    .contentShape(Rectangle())
                }
                .fixedSize()
                .layoutPriority(1)
                .disabled(managementBusy)
            } else {
                NeiroCompactMenu(minHitWidth: 0, minHitHeight: 28) {
                    ForEach(ReviewOrder.allCases) { option in
                        NeiroMenuButton(LocalizedStringKey(option.label), isSelected: order == option) {
                            sort = option.sortOnSelection(from: sort)
                            order = option
                        }
                        if option != ReviewOrder.allCases.last {
                            Divider().padding(.horizontal, 14)
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(LocalizedStringKey(order.label))
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                            .fixedSize()
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .padding(.horizontal, 4)
                    .frame(height: 28)
                    .contentShape(Rectangle())
                }
                .fixedSize()
                .layoutPriority(1)
                .disabled(managementBusy)
            }

            ProgressSortActionButtons(
                isAscending: sort == .asc,
                isManaging: isManaging,
                isCompact: true,
                isSortDisabled: managementBusy,
                isManageDisabled: !isManaging && managementBusy,
                onToggleSort: {
                    sort = sort == .desc ? .asc : .desc
                    if !isTracks && order.isAgeOrder { order = sort == .desc ? .r18 : .allAges }
                },
                onToggleManage: {
                    isManaging.toggle()
                    if !isManaging { resetManagement() }
                }
            )
        }
        .frame(height: 28)
        .padding(.horizontal, 14)
        .padding(.top, -14)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private var contentList: some View {
        let s = review.myListState
        let isEmpty = review.myWorks.isEmpty
        let selfHostedScope: ExternalLibraryScope? = auth.isSelfHostedCloudSession
            ? SelfHostedServerStore.shared.activeServer.map { .selfHosted($0.id) }
            : nil
        let shFileTreeTracks: [LocalFileTreeTrackRecord] = selfHostedScope.map {
            sortedFileTreeTracks(for: $0)
        } ?? []
        let activeMode: LibraryContentMode = (selfHostedScope != nil && hasDirectoryTracksInProgress) ? contentMode : .works
        let isLoadingCatalogWorks: Bool = auth.isCloudAuthenticated && {
            switch s {
            case .loading: return !review.isRefreshingFromCache
            case .idle: return true
            case .error, .loaded: return false
            }
        }()

        if activeMode == .tracks, let selfHostedScope {
            if shFileTreeTracks.isEmpty {
                emptyTracksView
            } else {
                let slice = LibrarySingleKindSlice.slice(shFileTreeTracks, page: trackPage, pageSize: trackPageSize)
                VStack(alignment: .leading, spacing: 16) {
                    FileTreeTracksLibrarySection(
                        scope: selfHostedScope,
                        tracks: slice.items,
                        isManaging: isManaging,
                        selectedTrackIDs: selectedFileTreeTrackIDs,
                        showsSiteCode: false,
                        showsProgressBadge: true,
                        onToggleSelect: { track in
                            if selectedFileTreeTrackIDs.contains(track.trackIdentityKey) {
                                selectedFileTreeTrackIDs.remove(track.trackIdentityKey)
                            } else {
                                selectedFileTreeTrackIDs.insert(track.trackIdentityKey)
                            }
                        },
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
                    .disabled(managementBusy)
                    .onChange(of: slice.totalPages) { _, newTotal in
                        let clamped = max(1, newTotal)
                        if trackPage > clamped { trackPage = clamped }
                    }
                }
                .id("sh-prog-tracks-\(filter.rawValue)-\(trackSortOrder.rawValue)-\(sort.rawValue)-\(trackPage)-\(trackPageSize)-\(isManaging ? 1 : 0)")
            }
        } else {
            NeiroSkeletonCrossfade(isLoading: isLoadingCatalogWorks) {
                WorkGridSkeleton()
                    .padding(.horizontal, 16)
                    .frame(minHeight: 300, alignment: .top)
            } content: {
                if isEmpty, case .error(let msg) = s {
                    errorRetryView(message: msg)
                } else if isEmpty {
                    emptyStateView
                } else {
                    let coverURLs = buildCoverURLs(for: review.myWorks)
                    if isManaging {
                        VStack(spacing: 0) {
                            ProgressManagementGrid(works: review.myWorks, coverURLs: coverURLs,
                                                   selectedIDs: selection.ids, onToggle: { selection.toggle($0) })
                                .disabled(managementBusy)
                            NumericPaginationBar(page: $page, totalPages: review.myTotalPages, pageSize: $pageSize,
                                                 totalCount: review.myTotalCount,
                                                 onApply: {
                                                     review.beginMyProgressPageTransition(filter: filter, page: page, pageSize: pageSize, order: order, sort: sort)
                                                     Task { await review.loadMyProgress(filter: filter, page: page, pageSize: pageSize, order: order, sort: sort) }
                                                 })
                                .padding(.horizontal, 14)
                                .disabled(managementBusy || s == .loading)
                        }
                    } else {
                        PaginatedWorkListContent(
                            works: review.myWorks,
                            coverURLs: coverURLs,
                            page: $page,
                            totalPages: review.myTotalPages,
                            pageSize: $pageSize,
                            totalCount: review.myTotalCount,
                            onTapWork: { work in selectedWork = work },
                            onContextAction: contextRouter.handle,
                            favouriteLabel: favouriteLabel,
                            onApply: {
                                review.beginMyProgressPageTransition(filter: filter, page: page, pageSize: pageSize, order: order, sort: sort)
                                Task { await review.loadMyProgress(filter: filter, page: page, pageSize: pageSize, order: order, sort: sort) }
                            },
                            showsEmptyState: false,
                            appliesBlocklist: false
                        )
                    }
                }
            }
        }
    }

    private func sortedFileTreeTracks(for scope: ExternalLibraryScope) -> [LocalFileTreeTrackRecord] {
        ExternalPersonalLibraryStore.shared.progressFileTreeTracks(
            scope: scope,
            for: filter,
            sortOrder: trackSortOrder,
            ascending: sort == .asc
        )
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

    // MARK: - 批量管理

    private var managementBusy: Bool { isSelectingAll || isSubmittingBatch || review.isBatchUpdating }

    private var managementBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button("选择") {
                    if isSelectingAll { managementTask?.cancel() }
                    else { showSelectionMenu = true }
                }
                .buttonStyle(ProgressManagementActionStyle())
                .disabled(!isSelectingAll && managementBusy)
                .neiroCompactPopover(isPresented: $showSelectionMenu) {
                    NeiroMenuButton("全选本页") {
                        if hasDirectoryTracksInProgress && contentMode == .tracks,
                           let server = SelfHostedServerStore.shared.activeServer {
                            let tracks = sortedFileTreeTracks(for: .selfHosted(server.id))
                            let slice = LibrarySingleKindSlice.slice(tracks, page: trackPage, pageSize: trackPageSize)
                            for t in slice.items {
                                selectedFileTreeTrackIDs.insert(t.trackIdentityKey)
                            }
                        } else {
                            selection.selectPage(review.myWorks)
                        }
                    }
                    NeiroMenuButton("全选当前进度") { selectAllProgress() }
                    NeiroMenuButton("取消全部选择") {
                        selection.clear()
                        selectedFileTreeTrackIDs.removeAll()
                    }
                }

                Button("修改进度") { showProgressMenu = true }
                    .buttonStyle(ProgressManagementActionStyle())
                    .disabled(managementBusy || (selection.count + selectedFileTreeTrackIDs.count) == 0)
                    .neiroCompactPopover(isPresented: $showProgressMenu) {
                        ForEach(ReviewProgress.allCases) { progress in
                            NeiroMenuButton(progress.localizedKey) { updateSelected(to: progress) }
                        }
                        Divider().padding(.horizontal, 14)
                        NeiroMenuButton("清除标记") { updateSelected(to: nil) }
                    }

                Button("加入列表") { addSelectedToPlaylist() }
                    .buttonStyle(ProgressManagementActionStyle())
                    .disabled(managementBusy || (selection.count + selectedFileTreeTrackIDs.count) == 0)
            }
            if let managementError {
                Text(managementError).font(.caption).foregroundStyle(NeiroTheme.dangerText)
            }
            if !batchFailures.isEmpty {
                DisclosureGroup("\(batchFailures.count) 部未完成，已保留选择") {
                    ForEach(batchFailures.keys.sorted(), id: \.self) { id in
                        Text("\(selection.works[id]?.title ?? String(format: NeiroLocalization.string("作品 %lld"), id))：\(batchFailures[id] ?? "")")
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.dangerText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .font(.caption)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    private func resetManagement() {
        managementGeneration += 1
        managementTask?.cancel()
        managementTask = nil
        isSelectingAll = false
        isSubmittingBatch = false
        selection.clear()
        selectedFileTreeTrackIDs.removeAll()
        showSelectionMenu = false
        showProgressMenu = false
        managementError = nil
        batchFailures.removeAll()
    }

    private func selectAllProgress() {
        if hasDirectoryTracksInProgress && contentMode == .tracks {
            if let server = SelfHostedServerStore.shared.activeServer {
                let tracks = ExternalPersonalLibraryStore.shared.progressFileTreeTracks(scope: .selfHosted(server.id), for: filter)
                for t in tracks { selectedFileTreeTrackIDs.insert(t.trackIdentityKey) }
            }
            return
        }
        guard !managementBusy, let sessionKey = auth.effectiveCloudSessionKey else { return }
        let revision = auth.effectiveCloudSessionRevision
        managementGeneration += 1
        let generation = managementGeneration
        isSelectingAll = true
        managementError = nil
        batchFailures.removeAll()
        managementTask = Task {
            defer { if revision == auth.effectiveCloudSessionRevision, generation == managementGeneration { isSelectingAll = false } }
            do {
                let works = try await review.loadProgressSelection(filter: filter, order: order, sort: sort,
                                                                   expectedSessionKey: sessionKey)
                guard !Task.isCancelled, revision == auth.effectiveCloudSessionRevision, generation == managementGeneration else { return }
                selection.selectPage(works)
                managementError = nil
            } catch {
                guard revision == auth.effectiveCloudSessionRevision, generation == managementGeneration else { return }
                managementError = (Task.isCancelled || error is CancellationError)
                    ? nil : NetworkErrorText.message(for: error, fallback: "操作失败，请稍后重试")
            }
        }
    }

    private func updateSelected(to progress: ReviewProgress?) {
        let trackIDs = selectedFileTreeTrackIDs
        if !trackIDs.isEmpty, auth.isSelfHostedCloudSession, let server = SelfHostedServerStore.shared.activeServer {
            let scope: ExternalLibraryScope = .selfHosted(server.id)
            let store = ExternalPersonalLibraryStore.shared
            let matching = store.progressFileTreeTracks(scope: scope, for: filter).filter { trackIDs.contains($0.trackIdentityKey) }
            for tr in matching {
                if let node = try? TrackNode(
                    type: .audio,
                    title: tr.trackTitle,
                    hash: tr.selfHostedTrackHash ?? tr.rawTrackKey,
                    mediaStreamUrl: tr.mediaStreamUrl,
                    size: tr.fileSize,
                    duration: tr.durationSeconds,
                    sourceTrackMount: SourceTrackMount(rawTrackKey: tr.rawTrackKey),
                    formatHint: tr.fileExt.isEmpty ? nil : tr.fileExt
                ) {
                    store.setFileTreeTrackProgress(
                        scope: scope,
                        providerID: tr.providerID,
                        instanceID: tr.instanceID,
                        twoLetterCode: tr.twoLetterCode,
                        directoryPath: tr.directoryPath,
                        rawWorkKey: tr.rawWorkKey,
                        node: node,
                        progress: progress,
                        selfHostedWorkID: tr.selfHostedWorkID
                    )
                }
            }
            selectedFileTreeTrackIDs.removeAll()
            if selection.count == 0 {
                isManaging = false
                return
            }
        }
        guard !managementBusy, selection.count > 0, let sessionKey = auth.effectiveCloudSessionKey else { return }
        isSubmittingBatch = true
        let works = selection.selectedWorks
        let revision = auth.effectiveCloudSessionRevision
        managementGeneration += 1
        let generation = managementGeneration
        batchFailures.removeAll()
        managementError = nil
        managementTask = Task {
            defer { if revision == auth.effectiveCloudSessionRevision, generation == managementGeneration { isSubmittingBatch = false } }
            let result = await review.updateProgressBatch(works: works, to: progress, expectedSessionKey: sessionKey)
            guard revision == auth.effectiveCloudSessionRevision, generation == managementGeneration, auth.isCloudAuthenticated else { return }
            selection.remove(result.succeeded)
            batchFailures = result.failures
            managementError = nil
        }
    }

    private func addSelectedToPlaylist() {
        let trackIDs = selectedFileTreeTrackIDs
        guard !managementBusy, (selection.count + trackIDs.count) > 0 else { return }
        if selection.count == 0,
           !trackIDs.isEmpty,
           auth.isSelfHostedCloudSession,
           let server = SelfHostedServerStore.shared.activeServer {
            let kinds = trackIDs.sorted().map { LocalPersonalPlaylistEntry.Kind.fileTreeTrack(identityKey: $0) }
            floatingPanel.presentSheet(
                LocalPersonalAddToPlaylistSheet(
                    scope: .selfHosted(server.id),
                    entryKinds: kinds,
                    onCompleted: {
                        selectedFileTreeTrackIDs.removeAll()
                        isManaging = false
                    }
                ),
                detents: [.medium, .large]
            )
            return
        }
        guard selection.count > 0 else { return }
        let revision = auth.effectiveCloudSessionRevision
        let generation = managementGeneration
        floatingPanel.presentSheet(AddToPlaylistSheet(workIDs: selection.ids.sorted(), onCompleted: { ids in
            guard revision == auth.effectiveCloudSessionRevision, generation == managementGeneration, auth.isCloudAuthenticated else { return }
            selection.remove(Set(ids))
            for id in ids { batchFailures[id] = nil }
            managementError = nil
            if !trackIDs.isEmpty,
               auth.isSelfHostedCloudSession,
               let server = SelfHostedServerStore.shared.activeServer {
                let kinds = trackIDs.sorted().map { LocalPersonalPlaylistEntry.Kind.fileTreeTrack(identityKey: $0) }
                floatingPanel.presentSheet(
                    LocalPersonalAddToPlaylistSheet(
                        scope: .selfHosted(server.id),
                        entryKinds: kinds,
                        onCompleted: {
                            selectedFileTreeTrackIDs.removeAll()
                            isManaging = false
                        }
                    ),
                    detents: [.medium, .large]
                )
            }
        }), detents: [.medium, .large])
    }

    private var emptyTracksView: some View {
        EmptyStateView(
            title: "暂无目录单曲",
            systemImage: "music.note",
            message: "换个进度标签试试"
        )
        .frame(minHeight: 280)
    }

    private var taskKey: String {
        "\(filter.rawValue)|\(order.rawValue)|\(sort.rawValue)|\(auth.isCloudAuthenticated)|\(auth.effectiveCloudSessionRevision)"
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
                Text("登录后可查看你的作品状态")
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

    private var emptyStateView: some View {
        EmptyStateView(
            title: "暂无进度记录",
            systemImage: "checkmark.circle",
            message: "标记作品进度后即可查看"
        )
        .frame(minHeight: 320)
    }

    private func errorRetryView(message: String) -> some View {
        EmptyStateView(
            title: "加载失败",
            systemImage: "wifi.exclamationmark",
            message: LocalizedStringKey(message),
            actionTitle: "重试",
            action: { Task { await review.loadMyProgress(filter: filter, page: page, pageSize: pageSize, order: order, sort: sort) } }
        )
        .frame(minHeight: 280)
    }
}
