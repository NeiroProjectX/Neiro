import SwiftUI
import Foundation

/// 分页展示本设备的播放历史，加载完整作品后进入详情。
/// 加载更多失败时保留现有列表并提供重试；异步结果经代次校验后更新。
struct PlaybackHistoryView: View {
    @Environment(\.playbackPersistenceStore) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(AuthSession.self) private var auth
    @Environment(UserLibraryService.self) private var library
    @Environment(UserReviewService.self) private var review: UserReviewService?
    @Environment(WorkPlaylistMembershipService.self) private var playlistMembership: WorkPlaylistMembershipService?
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(\.asmrAPI) private var api

    @State private var records: [WorkPlaybackHistoryRecord] = []
    @State private var status: LoadStatus = .loading
    /// 加载更多失败时保留列表并显示内联重试入口。
    @State private var loadMoreFailed = false
    @State private var loadGeneration = 0
    @State private var hasLoadedInitialPage = false
    @State private var fetchedOffset = 0
    private let pageSize = 20
    @State private var deletingWorkID: Int?
    @State private var showDeleteConfirm = false
    @State private var isClearing = false
    @State private var clearError: String?
    @State private var pendingWorkID: Int?
    @State private var menuLoader = SnapshotWorkMenuLoader()
    @State private var showLogin = false
    @State private var selectedWorkID: Int?
    @State private var swipedWorkID: Int?
    @State private var contextMenuWorkID: Int?

    enum LoadStatus {
        case loading
        case content
        case empty
        case error
        case end
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
                NeiroSkeletonCrossfade(isLoading: status == .loading) {
                    PlaybackHistorySkeleton(count: 6, horizontalPadding: 20)
                        .padding(.top, 2)
                } content: {
                    switch status {
                    case .loading:
                        EmptyView()
                    case .empty:
                        emptyState
                    case .error:
                        errorState
                    case .content, .end:
                        historyList
                        if status == .content {
                            if loadMoreFailed {
                                loadMoreError
                            } else {
                                loadMoreFooter
                            }
                        }
                    }
                }
            }
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .transparentHeader(.secondary, NeiroLocalization.string("播放历史")) { dismiss() }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .navigationDestination(item: $selectedWorkID) { workID in
            let rec = records.first(where: { $0.workID == workID })
            PlaybackHistoryWorkDestination(
                workID: workID,
                snapshot: rec.map {
                    PlaybackWorkSnapshot(
                        workID: $0.workID,
                        title: $0.workTitle,
                        circle: $0.circleName.isEmpty ? nil : $0.circleName,
                        artworkURL: $0.workID > 0 ? api?.coverURL(workId: $0.workID, type: "main") : nil
                    )
                }
            )
        }
        .task {
            guard !hasLoadedInitialPage else { return }
            await loadFirst()
        }
        .onReceive(NotificationCenter.default.publisher(for: .playbackDataCleared)) { _ in
            Task { await loadFirst(resetExisting: true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: AccountStorageScope.didSwitchNotification)) { _ in
            Task { await loadFirst(resetExisting: true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .selfHostedCatalogRefreshed)) { _ in
            guard SelfHostedServerStore.shared.isSelfHostedActive else { return }
            Task { await loadFirst() }
        }
        .floatingConfirmation(NeiroLocalization.string("删除本作品数据？"),
                              isPresented: $showDeleteConfirm,
                              message: "将删除该作品在本机的播放历史、收听会话与断点，不可恢复。",
                              confirmTitle: "删除") {
            guard let workID = deletingWorkID else { return }
            Task { await deleteWork(workID) }
        }
        .floatingConfirmation(NeiroLocalization.string("删除失败"),
                              isPresented: Binding(get: { clearError != nil },
                                                   set: { if !$0 { clearError = nil } }),
                              message: clearError ?? NeiroLocalization.string("删除失败，请重试"),
                              confirmTitle: "重试") {
            Task { await retryDelete() }
        }
        .sheet(isPresented: $showLogin) {
            LoginView()
        }
    }


    private var contextRouter: WorkContextActionRouter {
        WorkContextActionRouter(
            auth: auth,
            library: library,
            floatingPanel: floatingPanel,
            onLogin: { showLogin = true }
        )
    }

    private func favouriteLabel(_ workID: Int) -> (title: String, image: String, disabled: Bool) {
        SnapshotWorkMenu.favouriteLabelResolved(
            isFavourite: library.isFavourite(workID: workID),
            inProgress: contextRouter.favouriteInProgress(for: workID),
            isVerifyingAccount: auth.isVerifyingAccount
        )
    }

    /// 复制使用本地快照；其他操作经加载器校验请求代次与作品身份后路由。
    private func handleMenuAction(_ record: WorkPlaybackHistoryRecord, _ action: WorkContextAction) {
        menuLoader.perform(
            record: record,
            action: action,
            api: api,
            router: contextRouter,
            floatingPanel: floatingPanel,
            onLogin: { showLogin = true }
        )
    }


    private var historyList: some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(records.enumerated()), id: \.element.workID) { idx, record in
                // ScrollView 中系统行滑动操作不可用，使用互斥拖动手势显示删除入口。
                swipeDeleteRow(record)
                if idx < records.count - 1 {
                    Divider().padding(.leading, 60)
                }
            }
        }
        .neiroCardSurface(cornerRadius: 12)
        .padding(.horizontal, 20)
        .padding(.top, 14)
    }

    /// 前景内容通过互斥手势区分点击与滑动，并保留按钮的无障碍操作。
    private func swipeDeleteRow(_ record: WorkPlaybackHistoryRecord) -> some View {
        let isOpen = swipedWorkID == record.workID
        return ZStack(alignment: .trailing) {
            Button(role: .destructive) {
                deletingWorkID = record.workID
                showDeleteConfirm = true
                swipedWorkID = nil
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 72, height: 44)
                    .background(NeiroTheme.accentCrimson, in: Rectangle())
            }
            .buttonStyle(.plain)
            .allowsHitTesting(isOpen)
            .accessibilityHidden(true)
            historyRow(record)
                .offset(x: isOpen ? -72 : 0)
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction {
                    // 无障碍操作同样先关闭已展开的删除区。
                    let decision = RowInteractionDecision.resolveTap(
                        isSwipeOpen: isOpen,
                        isOtherSwipeOpen: swipedWorkID != nil && swipedWorkID != record.workID)
                    switch decision {
                    case .navigate:
                        navigateToWork(record.workID)
                    case .closeSelf, .closeOther:
                        withAnimation(.easeOut(duration: 0.2)) { swipedWorkID = nil }
                    case .open, .close, .none:
                        break
                    }
                }
                .neiroCompactPopover(isPresented: Binding(
                    get: { contextMenuWorkID == record.workID },
                    set: { value in
                        if value { contextMenuWorkID = record.workID }
                        else if contextMenuWorkID == record.workID { contextMenuWorkID = nil }
                    }
                )) {
                    snapshotWorkMenuButtons(
                        workID: record.workID,
                        sourceID: record.sourceID,
                        hasCircleMetadata: !record.circleName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                        progress: review?.snapshot(for: record.workID)?.progress
                            ?? menuLoader.cachedWork(for: record.workID)?.progress.flatMap { ReviewProgress(rawValue: $0) },
                        isInPlaylist: (playlistMembership?.nonSystemMembershipCount(workID: record.workID) ?? 0) > 0,
                        favouriteLabel: favouriteLabel,
                        onAction: { handleMenuAction(record, $0) }
                    )
                    NeiroMenuButton("删除本作品数据", systemImage: "trash", role: .destructive) {
                        deletingWorkID = record.workID
                        showDeleteConfirm = true
                        swipedWorkID = nil
                    }
                }
                .accessibilityAction(named: Text("更多操作")) { contextMenuWorkID = record.workID }
                .simultaneousGesture(historyInteractionGesture(record, isOpen: isOpen))
        }
        .clipped()
        .overlay(alignment: .bottomTrailing) {
            menuFeedbackBadge(for: record.workID)
        }
    }

    /// 前景行的长按、点按与横滑互斥，删除按钮不参与该手势图。
    private func historyInteractionGesture(_ record: WorkPlaybackHistoryRecord, isOpen: Bool) -> some Gesture {
        LongPressGesture(minimumDuration: 0.45, maximumDistance: 10)
            .exclusively(before: TapGesture().exclusively(before: DragGesture(minimumDistance: 12)))
            .onEnded { value in
                switch value {
                case .first(true):
                    contextMenuWorkID = record.workID
                case .second(.first):
                    let decision = RowInteractionDecision.resolveTap(
                        isSwipeOpen: isOpen,
                        isOtherSwipeOpen: swipedWorkID != nil && swipedWorkID != record.workID)
                    switch decision {
                    case .navigate: navigateToWork(record.workID)
                    case .closeSelf, .closeOther:
                        withAnimation(.easeOut(duration: 0.2)) { swipedWorkID = nil }
                    case .open, .close, .none: break
                    }
                case .second(.second(let drag)):
                    let decision = RowInteractionDecision.resolveDrag(
                        translationWidth: drag.translation.width,
                        translationHeight: drag.translation.height)
                    switch decision {
                    case .open:
                        withAnimation(.easeOut(duration: 0.2)) { swipedWorkID = record.workID }
                    case .close:
                        withAnimation(.easeOut(duration: 0.2)) { swipedWorkID = nil }
                    case .none, .navigate, .closeSelf, .closeOther: break
                    }
                default: break
                }
            }
    }

    /// 菜单异步动作加载中或失败的局部提示，不拦截行手势与导航。
    @ViewBuilder
    private func menuFeedbackBadge(for workID: Int) -> some View {
        if menuLoader.isLoading(workID) {
            HStack(spacing: 5) {
                NeiroSkeletonBlock(cornerRadius: 4)
                    .frame(width: 10, height: 10)
                Text("加载中…")
                    .font(.caption2)
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(8)
            .allowsHitTesting(false)
        } else if menuLoader.hasError(workID) {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 9))
                Text(menuLoader.errorMessage(for: workID) ?? "")
                    .font(.caption2)
            }
            .foregroundStyle(NeiroTheme.accentText)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(8)
            .allowsHitTesting(false)
        }
    }

    private func navigateToWork(_ workID: Int) {
        selectedWorkID = workID
    }

    private func historyRow(_ record: WorkPlaybackHistoryRecord) -> some View {
        let artworkURL = record.workID > 0 ? api?.coverURL(workId: record.workID, type: "240x240") : nil
        return HStack(spacing: 12) {
            RemoteImage(
                url: artworkURL,
                contentMode: .fill,
                targetPointSize: CGSize(width: 88, height: 88)
            )
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text((record.workTitle.isEmpty ? "未知作品" : record.workTitle).neiroLocalized)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(1)
                    if record.completed {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(NeiroTheme.successText)
                    }
                }
                if !record.circleName.isEmpty {
                    Text(record.circleName)
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                }
                HStack(spacing: 8) {
                    if !record.lastTrackTitle.isEmpty {
                        Text(record.lastTrackTitle)
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .lineLimit(1)
                    }
                    Text("\(formatPlaybackTime(seconds: record.lastPosition)) / \(formatPlaybackTime(seconds: record.lastDuration))")
                        .font(.caption2)
                        .foregroundStyle(NeiroTheme.accentText)
                }
                Text("更新于 \(formatRelativeDate(record.lastPlayedAt))")
                    .font(.caption2)
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.system(size: 12))
                .foregroundStyle(NeiroTheme.textTertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("进入作品详情")
    }


    private var loadMoreFooter: some View {
        Button {
            Task { await loadMore() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle")
                Text("加载更多")
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        }
        .buttonStyle(.plain)
        .font(.caption.weight(.semibold))
        .foregroundStyle(NeiroTheme.accentText)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .accessibilityLabel("加载更多历史")
    }

    private var loadMoreError: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 13))
                .foregroundStyle(NeiroTheme.accentText)
            Text("加载更多失败")
                .font(.caption)
                .foregroundStyle(NeiroTheme.textTertiary)
            Spacer()
            Button("重试") {
                Task { await loadMore() }
            }
            .buttonStyle(.plain)
        .font(.caption.weight(.semibold))
        .foregroundStyle(NeiroTheme.accentText)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .accessibilityLabel("加载更多失败，点按重试")
    }


    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 40))
                .foregroundStyle(NeiroTheme.textTertiary)
            Text("还没有播放历史")
                .font(.body.weight(.medium))
                .foregroundStyle(NeiroTheme.textSecondary)
            Text("收听作品后，这里会显示最近播放。\n历史仅保存在本机。")
                .font(.caption)
                .foregroundStyle(NeiroTheme.textTertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
        .padding(.horizontal, 40)
    }

    private var errorState: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40))
                .foregroundStyle(NeiroTheme.accentText)
            Text("历史读取失败")
                .font(.body.weight(.medium))
                .foregroundStyle(NeiroTheme.textSecondary)
            Button("重试") {
                Task { await loadFirst() }
            }
            .buttonStyle(NeiroTextActionStyle())
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
        .accessibilityLabel("历史读取失败，点按重试")
    }


    private func loadFirst(resetExisting: Bool = false) async {
        guard let store else { status = .empty; return }
        loadGeneration += 1
        let gen = loadGeneration
        if resetExisting || records.isEmpty {
            status = .loading
            records = []
        }
        fetchedOffset = 0
        loadMoreFailed = false
        let result = await fetchFilteredMainSitePage(store: store, startingAt: 0)
        guard gen == loadGeneration, !Task.isCancelled else { return }
        hasLoadedInitialPage = true
        switch result {
        case .success(let fetched):
            records = fetched.items
            fetchedOffset = fetched.nextOffset
            if fetched.items.isEmpty {
                status = .empty
            } else if !fetched.hasMore {
                status = .end
            } else {
                status = .content
            }
        case .failure:
            status = .error
        }
    }

    private func loadMore() async {
        guard let store, status == .content else { return }
        loadGeneration += 1
        let gen = loadGeneration
        let result = await fetchFilteredMainSitePage(store: store, startingAt: fetchedOffset)
        guard gen == loadGeneration else { return }
        switch result {
        case .success(let fetched):
            records.append(contentsOf: fetched.items)
            fetchedOffset = fetched.nextOffset
            loadMoreFailed = false
            if !fetched.hasMore {
                status = .end
            }
        case .failure:
            loadMoreFailed = true
        }
    }

    /// 播放历史列表仅保留主站收听记录；本地作品只出现在「继续收听」中。
    private func fetchFilteredMainSitePage(
        store: PlaybackPersistenceStore,
        startingAt startOffset: Int
    ) async -> Result<(items: [WorkPlaybackHistoryRecord], nextOffset: Int, hasMore: Bool), PlaybackPersistenceError> {
        var cursor = startOffset
        var collected: [WorkPlaybackHistoryRecord] = []
        var hasMore = true

        while collected.count < pageSize && hasMore {
            let result = await store.fetchRecentHistoriesPage(offset: cursor, limit: pageSize + 1)
            switch result {
            case .failure(let error):
                return .failure(error)
            case .success(let raw):
                let slice = Array(raw.prefix(pageSize))
                cursor += slice.count
                hasMore = raw.count > pageSize
                let isSelfHosted = SelfHostedServerStore.shared.isSelfHostedActive
                let mainSiteOnly = slice.filter {
                    guard $0.workID > 0 && !($0.lastTrackHash ?? "").hasPrefix("local/") else {
                        return false
                    }
                    if isSelfHosted {
                        let hasCircle = !$0.circleName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        let trimmedSourceID = $0.sourceID.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmedSourceID.isEmpty && Work.isGenericCatalogCodePattern(trimmedSourceID) {
                            return true
                        }
                        return Work.isFormalCatalogIdentity(
                            workID: $0.workID,
                            sourceId: $0.sourceID,
                            hasStructuredMetadata: hasCircle
                        )
                    }
                    return true
                }
                collected.append(contentsOf: mainSiteOnly)
                if slice.isEmpty { hasMore = false }
            }
        }
        return .success((items: collected, nextOffset: cursor, hasMore: hasMore))
    }


    /// 删除单作品本机数据（历史+会话+断点）。成功后由 .playbackDataCleared 通知刷新。
    /// 无轨/暂停/播放三状态均可调用（不停止当前音频）。
    private func deleteWork(_ workID: Int) async {
        guard !isClearing else { return }
        isClearing = true
        defer { isClearing = false }
        let outcome = await AudioPlayerService.shared.privacyClearWork(workID: workID)
        if outcome.isFullySuccessful {
            pendingWorkID = nil
            clearError = nil
        } else {
            // 失败保留 workID 供重试，显示 diagnostics 或稳定文案；不刷新（数据未删）。
            pendingWorkID = workID
            clearError = outcome.diagnostics ?? "删除失败，请重试"
        }
    }

    private func retryDelete() async {
        clearError = nil
        guard let workID = pendingWorkID else { return }
        await deleteWork(workID)
    }
}

func formatRelativeDate(_ date: Date, relativeTo now: Date = Date()) -> String {
    RelativeDateTimeFormatter().localizedString(for: date, relativeTo: now)
}


/// 决定行点击与滑动的交互结果，供历史列表和时间轴共用。
enum RowInteractionDecision: Sendable, Equatable {
    case navigate
    case closeSelf
    case closeOther
    case open
    case close
    case none

    /// 有展开行时点击只关闭该行，避免一次点击同时收起操作区并导航。
    static func resolveTap(isSwipeOpen: Bool, isOtherSwipeOpen: Bool) -> RowInteractionDecision {
        if isSwipeOpen { return .closeSelf }
        if isOtherSwipeOpen { return .closeOther }
        return .navigate
    }

    /// 仅横向主导的拖动改变展开状态，避免与列表纵向滚动冲突。
    static func resolveDrag(translationWidth: CGFloat, translationHeight: CGFloat) -> RowInteractionDecision {
        guard abs(translationWidth) > abs(translationHeight) else { return .none }
        if translationWidth < -28 { return .open }
        if translationWidth > 28 { return .close }
        return .none
    }

    static func isHorizontalDrag(translationWidth: CGFloat, translationHeight: CGFloat) -> Bool {
        abs(translationWidth) > abs(translationHeight)
    }
}
