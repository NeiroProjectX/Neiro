import SwiftUI
import UIKit

/// 播放列表详情与管理入口，按所有权区分编辑和关注权限。
/// 系统列表限制管理操作；异步写入由服务按账户代次与列表标识隔离。
struct PlaylistDetailView: View {
    let playlist: PlaylistSummary
    @Environment(PlaylistService.self) private var playlists
    @Environment(AuthSession.self) private var auth
    @Environment(\.asmrAPI) private var api
    @Environment(\.dismiss) private var dismiss
    @Environment(UserLibraryService.self) private var library
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @State private var showLogin = false

    @State private var page: Int = 1
    @State private var pageSize: Int = 20
    @State private var paginationContext = PaginationContext()
    @State private var selectedWork: Work?
    @State private var isManageMode = false
    @State private var removeWorkID: Int?
    @State private var showDeleteConfirm = false
    @State private var showShareHint = false
    @State private var showShareMenu = false
    @State private var shareURL: URL?
    @ScaledMetric(relativeTo: .subheadline) private var followActionWidth = 88.0
    @ScaledMetric(relativeTo: .subheadline) private var standaloneActionWidth = 74.0

    var body: some View {
        PagedScrollView(page: [page, pageSize], showsQuickScrollButtons: true, topOverscrollPolicy: .native) {
            VStack(spacing: 0) {
                Color.clear.frame(height: TransparentHeaderStyle.playlistDetail.slotHeight)
                VStack(spacing: 16) {
                    header
                    if isManageMode {
                        manageList
                    } else {
                        worksList
                    }
                }
            }
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .neiroRefreshable {
            guard auth.isCloudAuthenticated else { return }
            page = 1
            await playlists.refreshDetail(playlistID: playlist.id)
        }
        .transparentHeader(.playlistDetail, effectiveSummary.displayName) { dismiss() }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .navigationDestination(item: $selectedWork) { work in
            if let api { WorkDetailView(work: work, api: api) }
        }
        .task(id: taskKey) {
            guard !Task.isCancelled else { return }
            let key = taskKey
            page = paginationContext.page(for: key, retaining: page)
            await playlists.ensureSynced()
            guard !Task.isCancelled, taskKey == key, auth.isCloudAuthenticated else { return }
            let cached = detail
            guard cached.state != .loaded || cached.stale || cached.metadataWarning != nil
                    || cached.page != page || cached.pageSize != pageSize else { return }
            await playlists.loadDetail(playlistID: playlist.id, page: page, pageSize: pageSize)
        }
        .task(id: likedTaskKey) {
            await playlists.ensureSynced()
            guard !Task.isCancelled, auth.isCloudAuthenticated, !auth.isSelfHostedCloudSession else { return }
            if isOthersList {
                await playlists.loadLikedStatus(playlistID: playlist.id)
            }
        }
        .onChange(of: detail.totalPages) { _, newTotal in
            let clamped = max(1, newTotal)
            if page > newTotal, page != clamped {
                page = clamped
                Task { await playlists.loadDetail(playlistID: playlist.id, page: clamped, pageSize: pageSize) }
            }
        }
        .onChange(of: detail.stale) { _, stale in
            guard stale, auth.isCloudAuthenticated else { return }
            Task { await playlists.loadDetail(playlistID: playlist.id, page: page, pageSize: pageSize) }
        }
        .floatingConfirmation(NeiroLocalization.string("移除作品？"), isPresented: Binding(
            get: { removeWorkID != nil },
            set: { if !$0 { removeWorkID = nil } }
        ), message: "从「\(effectiveSummary.displayName)」中移除该作品？", confirmTitle: "移除") {
            guard let workID = removeWorkID else { return }
            Task { await playlists.removeWork(playlistID: playlist.id, workID: workID) }
        }
        .floatingConfirmation(NeiroLocalization.string("删除播放列表？"),
                              isPresented: $showDeleteConfirm,
                              // 插值拼好的 String 查不到表，必须走格式键。
                              message: String(
                                format: NeiroLocalization.string("删除后不可恢复，「%@」将从你的列表中移除。"),
                                effectiveSummary.displayName),
                              confirmTitle: NeiroLocalization.string("删除")) {
            Task {
                let ok = await playlists.deletePlaylist(playlistID: playlist.id)
                if ok { dismiss() }
            }
        }
        .sheet(isPresented: $showLogin) { LoginView() }
        .sheet(isPresented: Binding(
            get: { shareURL != nil },
            set: { if !$0 { shareURL = nil } }
        )) {
            if let shareURL { NeiroLinkShareSheet(url: shareURL).tint(.blue) }
        }
    }

    private var taskKey: String {
        "\(playlist.id)|\(auth.isCloudAuthenticated)|\(auth.effectiveCloudSessionRevision)"
    }

    private var likedTaskKey: String {
        "liked|\(taskKey)|\(isOthersList)"
    }

    private var detail: PlaylistService.DetailPartition {
        playlists.detail(for: playlist.id)
    }

    private var effectiveSummary: PlaylistSummary {
        detail.metadata ?? playlist
    }

    private var canManageWorks: Bool {
        effectiveSummary.canManageWorks(by: currentUserName)
    }

    private var isOthersList: Bool {
        !effectiveSummary.isSystemPlaylist && !effectiveSummary.isOwned(by: currentUserName)
    }

    /// 共享权限与所有权分别判断：系统列表不可分享，自有列表必须确认公开；他人列表仅在明确私享时隐藏分享入口。
    private var canShareCurrent: Bool {
        let summary = effectiveSummary
        if summary.isSystemPlaylist { return false }
        if isOthersList {
            return summary.privacy != 0
        }
        return summary.isShareable
    }

    private var currentUserName: String {
        auth.effectiveCloudUserName
    }


    /// 浏览模式提供作品菜单，管理模式只提供移除操作，避免操作语义冲突。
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


    private var header: some View {
        VStack(alignment: .center, spacing: 12) {
            if let desc = effectiveSummary.description, !desc.isEmpty {
                Text(desc)
                    .font(.system(size: 18))
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 32)
            }
            let detailMetaLine = PlaylistMetadataText.catalogLine(
                worksCount: effectiveSummary.worksCount,
                roleLabel: nil,
                privacy: effectiveSummary.isSystemPlaylist ? nil : effectiveSummary.privacy,
                playbackCount: effectiveSummary.playbackCount
            )
            if !detailMetaLine.isEmpty {
                Text(verbatim: detailMetaLine)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(1)
            }
            actionsRow
            if let warning = detail.metadataWarning {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                    Text(warning)
                        .font(.caption)
                }
                .foregroundStyle(NeiroTheme.warningText)
            }
            if let err = playlists.mutationError(op: "delete", playlistID: playlist.id)
                ?? playlists.mutationError(op: "like", playlistID: playlist.id) {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.dangerText)
            }
            if showShareHint, !canShareCurrent, !effectiveSummary.isSystemPlaylist, !isOthersList {
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 11))
                    Text("设为持链接可见或公开后可分享")
                        .font(.caption)
                }
                .foregroundStyle(NeiroTheme.textTertiary)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    @ViewBuilder
    private var actionsRow: some View {
        if canManageWorks {
            HStack(spacing: 10) {
                if effectiveSummary.canEditMetadata(by: currentUserName) { editButton }
                manageButton
                if !effectiveSummary.isSystemPlaylist && !auth.isSelfHostedCloudSession { shareTextButton }
                if effectiveSummary.canDelete(by: currentUserName) { deleteTextButton }
            }
            .frame(maxWidth: effectiveSummary.isSystemPlaylist ? standaloneActionWidth : 320)
            .frame(maxWidth: .infinity, alignment: .center)
        } else if isOthersList && !auth.isSelfHostedCloudSession {
            HStack(spacing: 8) {
                followButton
                    .frame(maxWidth: followActionWidth)
                Spacer(minLength: 8)
                shareTextButton
                    .frame(maxWidth: followActionWidth)
            }
        }
    }


    private var editButton: some View {
        Button {
            floatingPanel.presentSheet(
                EditPlaylistMetadataView(playlist: effectiveSummary, accountKeyAtPresentation: auth.effectiveCloudSessionKey),
                detents: [.height(340)]
            )
        } label: {
            Text("编辑")
        }
        .buttonStyle(PlaylistActionStyle(compact: true))
        .disabled(playlists.isMutating(op: "edit", playlistID: playlist.id))
        .accessibilityLabel("编辑播放列表")
    }

    private var deleteTextButton: some View {
        let deleting = playlists.isMutating(op: "delete", playlistID: playlist.id)
        return Button {
            showDeleteConfirm = true
        } label: {
            HStack(spacing: 4) {
                if deleting {
                    ProgressView().frame(width: 14, height: 14)
                }
                Text("删除")
            }
        }
        .buttonStyle(PlaylistActionStyle(compact: true))
        .disabled(deleting)
        .accessibilityLabel("删除专辑")
    }

    private var manageButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { isManageMode.toggle() }
        } label: {
            Text(NeiroLocalization.string(isManageMode ? "完成" : "管理"))
        }
        .buttonStyle(PlaylistActionStyle(isActive: isManageMode, compact: true))
        .accessibilityLabel(NeiroLocalization.string(isManageMode ? "完成管理" : "管理曲目"))
        .accessibilityAddTraits(isManageMode ? .isSelected : [])
    }


    /// 私享列表不自动修改隐私；自有列表给出解释，他人列表隐藏无权更改的分享入口。
    @ViewBuilder
    private var shareTextButton: some View {
        let summary = effectiveSummary
        let activeBaseURL = api.flatMap { $0.client.isSelfHostedActive ? $0.client.effectiveBaseURL : nil }
        if canShareCurrent, let url = summary.shareURL(baseURL: activeBaseURL) {
            Button { showShareMenu = true } label: {
                Text("分享")
            }
            .buttonStyle(PlaylistActionStyle(compact: true))
            .accessibilityLabel("分享链接")
            .neiroCompactPopover(isPresented: $showShareMenu) {
                NeiroMenuButton("分享链接", systemImage: "square.and.arrow.up", centersLabel: true) {
                    guard canShareCurrent, effectiveSummary.shareURL(baseURL: activeBaseURL) == url else { return }
                    shareURL = url
                }
                NeiroMenuButton("复制链接", systemImage: "doc.on.doc", centersLabel: true) {
                    guard canShareCurrent, effectiveSummary.shareURL(baseURL: activeBaseURL) == url else { return }
                    ClipboardFeedback.copy(url.absoluteString, message: "已复制链接")
                }
            }
        } else if isOthersList {
            EmptyView()
        } else {
            Button {
                withAnimation { showShareHint.toggle() }
            } label: {
                Text("分享")
            }
            .buttonStyle(PlaylistActionStyle(compact: true))
            .accessibilityLabel("分享链接（不可用）")
            .accessibilityHint("设为持链接可见或公开后可分享")
        }
    }

    @ViewBuilder
    private var followButton: some View {
        let liked = playlists.liked(for: playlist.id)
        let loading = playlists.likedLoading.contains(playlist.id)
        let toggling = playlists.isMutating(op: "like", playlistID: playlist.id)
        let loadError = playlists.mutationError(op: "likeQuery", playlistID: playlist.id)
        if loading || toggling || (liked == nil && loadError == nil) {
            Button {} label: {
                NeiroSkeletonBlock(cornerRadius: 4)
                    .frame(width: 28, height: 12)
            }
            .buttonStyle(PlaylistActionStyle(compact: true))
            .disabled(true)
            .accessibilityLabel(NeiroLocalization.string(toggling ? "正在更新关注状态" : "正在加载关注状态"))
        } else if let isLiked = liked {
            Button {
                Task { await playlists.toggleLike(playlistID: playlist.id) }
            } label: {
                Text(NeiroLocalization.string(isLiked ? "已关注" : "关注"))
            }
            .buttonStyle(PlaylistActionStyle(isActive: isLiked, compact: true))
            .accessibilityLabel(NeiroLocalization.string(isLiked ? "取消关注" : "关注"))
        } else if loadError != nil {
            Button {
                Task { await playlists.loadLikedStatus(playlistID: playlist.id) }
            } label: {
                Text("重试")
            }
            .buttonStyle(PlaylistActionStyle(compact: true))
            .accessibilityLabel("重新加载关注状态")
        }
    }

    @ViewBuilder
    private var worksList: some View {
        let coverURLs = buildCoverURLs()
        let isDetailLoading: Bool = {
            if case .loading = detail.state { return true }
            return false
        }()
        NeiroSkeletonCrossfade(isLoading: isDetailLoading) {
            WorkGridSkeleton()
                .padding(.horizontal, 16)
                .frame(minHeight: 260, alignment: .top)
        } content: {
            if detail.works.isEmpty {
                if case .error(let msg) = detail.state {
                    errorRetryView(message: msg)
                } else {
                    EmptyStateView(title: "列表为空", systemImage: "music.note.list",
                                   message: "该播放列表暂无作品")
                        .frame(minHeight: 200)
                        .padding(.top, 20)
                }
            } else {
                PaginatedWorkListContent(
                    works: detail.works,
                    coverURLs: coverURLs,
                    page: $page,
                    totalPages: detail.totalPages,
                    pageSize: $pageSize,
                    totalCount: detail.totalCount,
                    onTapWork: { work in selectedWork = work },
                    onContextAction: contextRouter.handle,
                    favouriteLabel: favouriteLabel,
                    onRemoveFromPlaylist: canManageWorks ? { work in removeWorkID = work.id } : nil,
                    onApply: {
                        playlists.beginDetailPageTransition(playlistID: playlist.id)
                        Task { await playlists.loadDetail(playlistID: playlist.id, page: page, pageSize: pageSize) }
                    },
                    showsEmptyState: false,
                    appliesBlocklist: false
                )
            }
        }
    }


    private var manageList: some View {
        VStack(spacing: 0) {
            if detail.works.isEmpty {
                EmptyStateView(title: "列表为空", systemImage: "music.note.list",
                               message: "没有可移除的作品")
                    .frame(minHeight: 200)
            } else {
                ForEach(detail.works) { work in
                    manageRow(work)
                    Divider().padding(.leading, 56)
                }
            }
        }
        .padding(.horizontal, 14)
    }

    private func manageRow(_ work: Work) -> some View {
        let inFlight = playlists.inFlightMutations.contains("\(playlist.id)|\(work.id)|remove")
        return HStack(spacing: 12) {
            RemoteImage(
                url: coverURL(for: work.id),
                contentMode: .fill,
                targetPointSize: CGSize(width: 88, height: 88)
            )
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            Text(work.title)
                .font(.body.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(2)
            Spacer()
            Button {
                removeWorkID = work.id
            } label: {
                if inFlight {
                    ProgressView().frame(width: 22, height: 22)
                } else {
                    Image(systemName: "minus.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, NeiroTheme.destructiveAccent)
                        .font(.system(size: 19))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .disabled(inFlight)
            .accessibilityLabel("从列表移除")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }


    private func coverURL(for workID: Int) -> URL? {
        guard let api else { return nil }
        return api.coverURL(workId: workID, type: "main")
    }

    private func buildCoverURLs() -> [Int: URL] {
        guard let api else { return [:] }
        var urls: [Int: URL] = [:]
        for work in detail.works where urls[work.id] == nil {
            urls[work.id] = api.coverURL(workId: work.id, type: "main")
        }
        return urls
    }


    private func errorRetryView(message: String) -> some View {
        EmptyStateView(
            title: "加载失败",
            systemImage: "wifi.exclamationmark",
            message: LocalizedStringKey(message),
            actionTitle: "重试",
            action: { Task { await playlists.loadDetail(playlistID: playlist.id, page: page, pageSize: pageSize) } }
        )
        .frame(minHeight: 280)
    }
}

/// 歌单操作按钮，使用主题主色并区分当前操作状态。
struct PlaylistActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var isActive = false
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.bold))
            .foregroundStyle(.white)
            .tint(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .padding(.horizontal, 8)
            .padding(.vertical, compact ? 4 : 6)
            .frame(maxWidth: .infinity, minHeight: compact ? 28 : 32)
            .background(NeiroTheme.accentCrimson, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isActive ? Color.white.opacity(0.5) : .clear, lineWidth: 0.5)
            }
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.55)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(.easeOut(duration: 0.16), value: configuration.isPressed)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }
}
