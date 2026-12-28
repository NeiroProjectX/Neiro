import SwiftUI
import Foundation
import UIKit
import Observation

/// 展示设备本地可续播记录，空数据隐藏，读取失败时提供重试。
struct ContinueListeningSection: View {
    @Environment(\.playbackPersistenceStore) private var store
    @Environment(AuthSession.self) private var auth
    @Environment(UserLibraryService.self) private var library
    @Environment(UserReviewService.self) private var review: UserReviewService?
    @Environment(BlocklistStore.self) private var blocklist: BlocklistStore?
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(\.asmrAPI) private var api
    @State private var status: ContinueLoadStatus = .loading
    @State private var records: [WorkPlaybackHistoryRecord] = []
    @State private var loadGeneration = 0
    @State private var menuLoader = SnapshotWorkMenuLoader()
    @State private var showLogin = false
    @State private var hasStartedPlaybackInScope = false
    @State private var blockError: String?
    private let player = AudioPlayerService.shared

    private enum DisplayEntry: Identifiable {
        case catalog(WorkPlaybackHistoryRecord)
        case selfHostedDirectory(LocalFileTreeTrackRecord, scope: ExternalLibraryScope)

        var id: String {
            switch self {
            case .catalog(let r): return "cat|\(r.workID)"
            case .selfHostedDirectory(let t, _): return "dir|\(t.trackIdentityKey)"
            }
        }

        var sortDate: Date {
            switch self {
            case .catalog(let r): return r.lastPlayedAt
            case .selfHostedDirectory(let t, _): return t.lastPlayedAt ?? t.updatedAt
            }
        }
    }

    enum ContinueLoadStatus {
        case loading       // 加载中展示专用骨架，避免内容突然弹出
        case hiddenEmpty   // 无可恢复记录（隐藏整行）
        case content       // 有记录显示
        case error         // 数据库错误 / store 未注入，显示紧凑错误+重试
    }

    var body: some View {
        let dirTracks = selfHostedDirectoryTracks
        let isHidden = Self.shouldHideForActivePlayback(
            isPlaybackSessionActive: player.isPlaybackSessionActive,
            hasStartedPlaybackInScope: hasStartedPlaybackInScope
        )
        NeiroSkeletonCrossfade(isLoading: !isHidden && status == .loading && dirTracks.isEmpty) {
            ContinueListeningSkeleton()
        } content: {
            if isHidden {
                EmptyView()
            } else if !visibleRecords.isEmpty || !dirTracks.isEmpty {
                sectionContent(visibleRecords, directoryTracks: dirTracks)
            } else if status == .error {
                errorRow
            }
        }
        .task { await load() }
        .onChange(of: dirTracks.map(\.trackIdentityKey)) { _, keys in
            if !keys.isEmpty && status == .hiddenEmpty {
                status = .content
            } else if keys.isEmpty && visibleRecords.isEmpty && status == .content {
                status = .hiddenEmpty
            }
        }
        .onChange(of: player.isPlaybackSessionActive) { _, isActive in
            guard isActive else { return }
            hasStartedPlaybackInScope = true
            status = .hiddenEmpty
        }
        .onChange(of: player.currentTrack?.id) { oldID, newID in
            if newID == nil {
                hasStartedPlaybackInScope = false
                Task { await load() }
            } else if oldID != nil, oldID != newID {
                hasStartedPlaybackInScope = true
                status = .hiddenEmpty
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .playbackDataCleared)) { _ in
            hasStartedPlaybackInScope = false
            Task { await load() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AccountStorageScope.didSwitchNotification)) { _ in
            hasStartedPlaybackInScope = false
            Task { await load() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .selfHostedCatalogRefreshed)) { _ in
            guard SelfHostedServerStore.shared.isSelfHostedActive else { return }
            Task { await load(revalidateRemoteWorks: true) }
        }
        .sheet(isPresented: $showLogin) {
            LoginView()
        }
        .floatingConfirmation(
            "屏蔽失败",
            isPresented: Binding(
                get: { blockError != nil },
                set: { if !$0 { blockError = nil } }
            ),
            message: blockError ?? "",
            confirmTitle: "好",
            cancelTitle: ""
        ) {}
    }

    // MARK: - 作品菜单

    private var resolvedBlocklist: BlocklistStore { blocklist ?? .shared }

    nonisolated private static func isLocalSnapshotRecord(_ record: WorkPlaybackHistoryRecord) -> Bool {
        record.workID < 0 || (record.lastTrackHash ?? "").hasPrefix("local/")
    }

    /// 判断一条历史记录是否有资格在当前模式下展示于「继续收听」：
    /// 本地导入作品始终保留；自建模式下保留具备正式编目身份（DLsite、DMM 同人、带元数据商业号或经典 Kikoeru 整数 ID）的记录。
    nonisolated static func isEligibleForContinueListening(
        _ record: WorkPlaybackHistoryRecord,
        isSelfHosted: Bool,
        hasLocalRecord: Bool,
        hasCachedCatalogMetadata: Bool = false
    ) -> Bool {
        if isLocalSnapshotRecord(record) {
            return hasLocalRecord
        }
        guard isSelfHosted else { return true }
        let hasCircleMetadata = !record.circleName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return Work.isFormalCatalogIdentity(
            workID: record.workID,
            sourceId: record.sourceID,
            hasStructuredMetadata: hasCircleMetadata || hasCachedCatalogMetadata
        )
    }

    private var visibleRecords: [WorkPlaybackHistoryRecord] {
        let isSelfHosted = SelfHostedServerStore.shared.isSelfHostedActive
        let activeFiltered = records.filter { record in
            let hasLocal = LocalAudioLibraryStore.shared.record(forWorkID: record.workID) != nil
            let cachedHasStructured = (menuLoader.cachedWork(for: record.workID)
                ?? player.cachedWork(for: record.workID))?.hasStructuredCatalogMetadata == true
            return Self.isEligibleForContinueListening(
                record,
                isSelfHosted: isSelfHosted,
                hasLocalRecord: hasLocal,
                hasCachedCatalogMetadata: cachedHasStructured
            )
        }
        if resolvedBlocklist.temporarilyRevealsBlocked { return Array(activeFiltered.prefix(6)) }
        let filtered = activeFiltered.filter { record in
            if let cachedWork = menuLoader.cachedWork(for: record.workID) {
                return !resolvedBlocklist.isBlocked(cachedWork)
            }
            return !resolvedBlocklist.isBlocked(
                workID: record.workID,
                sourceID: record.sourceID,
                circleName: record.circleName,
                scope: Self.isLocalSnapshotRecord(record) ? .local : nil
            )
        }
        return Array(filtered.prefix(6))
    }

    private var selfHostedDirectoryTracks: [LocalFileTreeTrackRecord] {
        guard let server = SelfHostedServerStore.shared.activeServer else { return [] }
        return ExternalPersonalLibraryStore.shared.continueListeningFileTreeTracks(
            scope: .selfHosted(server.id),
            limit: 6
        )
    }

    private func mergedDisplayEntries(
        catalog: [WorkPlaybackHistoryRecord],
        directoryTracks: [LocalFileTreeTrackRecord]
    ) -> [DisplayEntry] {
        var entries: [DisplayEntry] = catalog.map { .catalog($0) }
        if let server = SelfHostedServerStore.shared.activeServer {
            let scope: ExternalLibraryScope = .selfHosted(server.id)
            entries.append(contentsOf: directoryTracks.map { .selfHostedDirectory($0, scope: scope) })
        }
        return Array(entries.sorted { $0.sortDate > $1.sortDate }.prefix(6))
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
            isVerifyingAccount: auth.isVerifyingCloudSession
        )
    }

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

    private func handleRefresh(_ record: WorkPlaybackHistoryRecord) {
        menuLoader.refreshWork(
            record: record,
            api: api,
            auth: auth,
            library: library,
            review: review
        )
    }

    private func handleBlock(_ record: WorkPlaybackHistoryRecord) {
        menuLoader.blockWork(
            record: record,
            blocklist: resolvedBlocklist,
            onSuccess: {
                NeiroHaptics.notification(.success)
            },
            onError: { message in
                blockError = message
            }
        )
    }

    private func handleRemoveContinueRecord(_ record: WorkPlaybackHistoryRecord) {
        records.removeAll { $0.workID == record.workID }
        status = visibleRecords.isEmpty ? .hiddenEmpty : .content
        Task {
            _ = await AudioPlayerService.shared.clearContinueListeningRecord(workID: record.workID)
        }
    }

    @ViewBuilder
    private func sectionContent(_ records: [WorkPlaybackHistoryRecord], directoryTracks: [LocalFileTreeTrackRecord]) -> some View {
        let entries = mergedDisplayEntries(catalog: records, directoryTracks: directoryTracks)
        VStack(alignment: .leading, spacing: 10) {
            Text("继续收听")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
                .padding(.horizontal, 4)

            TimelineView(.periodic(from: .now, by: 30)) { timeline in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(entries) { entry in
                            switch entry {
                            case .catalog(let record):
                                let localRecord = LocalAudioLibraryStore.shared.record(forWorkID: record.workID)
                                let localCoverURL: URL? = localRecord.flatMap { rec in
                                    LocalAudioLibraryStore.shared.worksDirectoryURL.flatMap { rec.coverURL(worksRootURL: $0) }
                                }
                                let allowRemote = localRecord == nil && record.workID > 0
                                ContinueListeningCard(
                                    record: record,
                                    artworkURL: localRecord != nil ? localCoverURL : (allowRemote ? api?.coverURL(workId: record.workID, type: "240x240") : nil),
                                    largeArtworkURL: localRecord != nil ? localCoverURL : (allowRemote ? api?.coverURL(workId: record.workID, type: "main") : nil),
                                    isLocalWork: localRecord != nil,
                                    cachedWork: localRecord?.toWork() ?? menuLoader.cachedWork(for: record.workID),
                                    coverReloadToken: menuLoader.coverReloadToken(for: record.workID),
                                    relativeReferenceDate: timeline.date,
                                    favouriteLabel: favouriteLabel,
                                    isMenuLoading: menuLoader.isLoading(record.workID),
                                    menuErrorMessage: menuLoader.errorMessage(for: record.workID),
                                    onMenuAction: { handleMenuAction(record, $0) },
                                    onRefresh: { handleRefresh(record) },
                                    onBlock: { handleBlock(record) },
                                    onRemove: { handleRemoveContinueRecord(record) }
                                )
                            case .selfHostedDirectory(let track, let scope):
                                SelfHostedContinueDirectoryCard(
                                    track: track,
                                    scope: scope,
                                    relativeReferenceDate: timeline.date
                                )
                            }
                        }
                    }
                    .padding(.horizontal, 4)
                }
            }
        }
    }

    private var errorRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 13))
                .foregroundStyle(NeiroTheme.accentText)
            Text("继续收听读取失败")
                .font(.caption)
                .foregroundStyle(NeiroTheme.textTertiary)
            Spacer()
            Button("重试") {
                Task { await load() }
            }
            .buttonStyle(NeiroCompactTextActionStyle(font: .caption.weight(.semibold)))
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .accessibilityLabel("继续收听读取失败，点按重试")
    }

    /// 播放已起播或用户切换音轨后自动让位于迷你播放器；仅在未起播或切号重置时展示未完续播。
    static func shouldHideForActivePlayback(
        isPlaybackSessionActive: Bool,
        hasStartedPlaybackInScope: Bool
    ) -> Bool {
        isPlaybackSessionActive || hasStartedPlaybackInScope
    }

    nonisolated static func formattedSourceCode(
        workID: Int,
        sourceID: String,
        fallbackTitle: String = ""
    ) -> String {
        let trimmed = sourceID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            if let dmm = Work.normalizedDMMDoujinCode(trimmed) {
                return dmm
            }
            if Work.isRealCatalogCode(trimmed) || Work.isCommercialCatalogCodePattern(trimmed) {
                return trimmed.uppercased()
            }
            return trimmed
        }
        if workID < 0 {
            let trimmedTitle = fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmedTitle.isEmpty ? NeiroLocalization.string("本地作品") : trimmedTitle
        }
        if Work.isRealCatalogIdentity(workID: workID, sourceId: nil) {
            return String(format: "RJ%06d", abs(workID))
        }
        let trimmedTitle = fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedTitle.isEmpty ? "#\(workID)" : trimmedTitle
    }

    // MARK: - 加载

    private func load(revalidateRemoteWorks: Bool = false) async {
        if player.isPlaybackSessionActive {
            hasStartedPlaybackInScope = true
        }
        if Self.shouldHideForActivePlayback(
            isPlaybackSessionActive: player.isPlaybackSessionActive,
            hasStartedPlaybackInScope: hasStartedPlaybackInScope
        ) {
            status = .hiddenEmpty
            return
        }
        guard let store else { status = .error; return }
        loadGeneration += 1
        let gen = loadGeneration
        let result = await store.fetchContinueListening(limit: 24)
        guard gen == loadGeneration else { return }
        if Self.shouldHideForActivePlayback(
            isPlaybackSessionActive: player.isPlaybackSessionActive,
            hasStartedPlaybackInScope: hasStartedPlaybackInScope
        ) {
            status = .hiddenEmpty
            return
        }
        switch result {
        case .success(let r):
            records = r
            let visible = visibleRecords
            if visible.isEmpty && selfHostedDirectoryTracks.isEmpty {
                status = .hiddenEmpty
            } else {
                status = .content
                if !visible.isEmpty {
                    menuLoader.prefetchWorks(
                        visible,
                        api: api,
                        review: review,
                        forceRevalidate: revalidateRemoteWorks || SelfHostedServerStore.shared.isSelfHostedActive
                    )
                }
            }
        case .failure:
            status = .error
        }
    }
}

/// 展示本地续播快照；需要完整作品的菜单操作交由宿主加载。
private struct ContinueListeningCard: View {
    let record: WorkPlaybackHistoryRecord
    let artworkURL: URL?
    let largeArtworkURL: URL?
    var isLocalWork: Bool = false
    let cachedWork: Work?
    let coverReloadToken: Int
    var relativeReferenceDate: Date = Date()
    let favouriteLabel: (Int) -> (title: String, image: String, disabled: Bool)
    let isMenuLoading: Bool
    let menuErrorMessage: String?
    let onMenuAction: (WorkContextAction) -> Void
    let onRefresh: () -> Void
    let onBlock: () -> Void
    var onRemove: (() -> Void)? = nil
    @Environment(UserReviewService.self) private var review: UserReviewService?
    @Environment(WorkPlaylistMembershipService.self) private var playlistMembership: WorkPlaylistMembershipService?
    @Environment(BlocklistStore.self) private var blocklist: BlocklistStore?
    @Environment(\.colorScheme) private var colorScheme
    @State private var showsDetail = false
    @State private var isMenuPresented = false

    var body: some View {
        cardLabel
            .neiroContextActivation(onOpen: { showsDetail = true }) { isMenuPresented = true }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default) { showsDetail = true }
            .accessibilityAction(named: Text("更多操作")) { isMenuPresented = true }
            .neiroCompactPopover(
                isPresented: $isMenuPresented,
                preview: AnyView(menuPreview),
                presentationStyle: .work,
                appearance: .compactActions
            ) {
                let resolvedProgress = isLocalWork
                    ? nil
                    : (review?.snapshot(for: record.workID)?.progress
                        ?? cachedWork?.progress.flatMap { ReviewProgress(rawValue: $0) })
                let isInPlaylist = !isLocalWork && ((playlistMembership?.nonSystemMembershipCount(workID: record.workID) ?? 0) > 0)
                let hasStructuredCatalogMeta = !record.circleName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || (cachedWork?.hasStructuredCatalogMetadata == true)
                snapshotWorkMenuButtons(
                    workID: record.workID,
                    sourceID: record.sourceID,
                    isLocalWork: isLocalWork,
                    hasCircleMetadata: hasStructuredCatalogMeta,
                    progress: resolvedProgress,
                    isInPlaylist: isInPlaylist,
                    favouriteLabel: favouriteLabel,
                    trailingImage: true,
                    showsDividers: true,
                    onRefresh: onRefresh,
                    onBlock: isLocalWork ? nil : onBlock,
                    onRemove: onRemove,
                    onAction: { onMenuAction($0) }
                )
            }
            .navigationDestination(isPresented: $showsDetail) {
                PlaybackHistoryWorkDestination(
                    workID: record.workID,
                    snapshot: PlaybackWorkSnapshot(
                        workID: record.workID,
                        title: record.workTitle,
                        circle: record.circleName.isEmpty ? nil : record.circleName,
                        artworkURL: largeArtworkURL
                    )
                )
            }
            .accessibilityLabel(String(format: NeiroLocalization.string("继续收听：%@"),
                                       ContinueListeningSection.formattedSourceCode(workID: record.workID, sourceID: record.sourceID)))
    }

    private var cardLabel: some View {
        let hasCircle = !record.circleName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (cachedWork?.hasStructuredCatalogMetadata == true)
        let hasFormalCode = Work.isFormalCatalogCode(record.sourceID, hasStructuredMetadata: hasCircle)
        let sourceCode = ContinueListeningSection.formattedSourceCode(
            workID: record.workID,
            sourceID: record.sourceID,
            fallbackTitle: record.workTitle
        )
        let showsWorkTitleInsteadOfID = !hasFormalCode
            && !Work.isRealCatalogIdentity(workID: record.workID, sourceId: record.sourceID)
            && !record.workTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let primaryLabel = showsWorkTitleInsteadOfID ? record.workTitle : sourceCode
        return VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: primaryLabel)
                .font(showsWorkTitleInsteadOfID ? .subheadline.weight(.bold) : .system(.subheadline, design: .monospaced).weight(.bold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)
            Text(verbatim: formatRelativeDate(record.lastPlayedAt, relativeTo: relativeReferenceDate))
                .font(.caption2)
                .foregroundStyle(NeiroTheme.textSecondary)
                .lineLimit(1)
        }
        .padding(.leading, 66)
        .padding(.trailing, 10)
        .frame(width: 176, height: 66, alignment: .leading)
        .background(alignment: .leading) {
            NeiroInsetGradientArtworkLayer(
                url: artworkURL,
                targetPointSize: CGSize(width: 164, height: 112),
                inset: 6,
                cornerRadius: 5,
                maxArtworkWidth: 82,
                widthRatio: 0.46,
                reloadToken: coverReloadToken
            )
        }
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .neiroCardSurface(cornerRadius: 13)
        // 反馈浮层不拦截长按和导航点击。
        .overlay(alignment: .bottomTrailing) {
            menuFeedbackBadge
        }
    }

    @ViewBuilder
    private var menuFeedbackBadge: some View {
        if isMenuLoading {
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
            .padding(6)
            .allowsHitTesting(false)
        } else if let msg = menuErrorMessage {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 9))
                Text(msg)
                    .font(.caption2)
            }
            .foregroundStyle(NeiroTheme.accentText)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(6)
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var menuPreview: some View {
        let resolvedCoverURL = largeArtworkURL ?? artworkURL
        if let cachedWork {
            WorkCardContent(
                work: cachedWork,
                coverURL: resolvedCoverURL,
                density: .detail,
                showsFullTitle: true,
                coverReloadToken: coverReloadToken,
                isMenuPreview: true,
                appliesBlocklistBadge: !isLocalWork
            )
            .padding(10)
            .frame(maxWidth: 320, alignment: .leading)
        } else {
            offlineMenuPreview(coverURL: resolvedCoverURL)
        }
    }

    @ViewBuilder
    private func offlineMenuPreview(coverURL: URL?) -> some View {
        let sourceCode = ContinueListeningSection.formattedSourceCode(workID: record.workID, sourceID: record.sourceID)
        let isRevealedBlocked = !isLocalWork
            && (blocklist?.temporarilyRevealsBlocked ?? false)
            && (blocklist?.isBlocked(
                workID: record.workID,
                sourceID: record.sourceID,
                circleName: record.circleName,
                scope: isLocalWork ? .local : nil
            ) ?? false)
        let snapshotMetadata = isLocalWork ? nil : WorkMetadataSnapshotStore.shared.metadata(forWorkID: record.workID)
        let circleText = record.circleName.isEmpty ? (snapshotMetadata?.circleName ?? "") : record.circleName
        let vaNames = (snapshotMetadata?.vas ?? []).map(\.name)

        VStack(alignment: .leading, spacing: NeiroLayout.informationSpacing) {
            Color(.secondarySystemBackground)
                .overlay {
                    RemoteImage(
                        url: coverURL,
                        contentMode: .fill,
                        reloadToken: coverReloadToken,
                        fallbackImage: isLocalWork ? UIImage(named: "NeiroLogo") : nil
                    )
                }
                .aspectRatio(4.0 / 3.0, contentMode: .fit)
                .fixedSize(horizontal: false, vertical: true)
                .overlay(alignment: .top) {
                    WorkCardTopBadges(
                        displayID: sourceCode,
                        progress: isLocalWork ? nil : review?.progress(for: record.workID)
                    )
                }
                .overlay(alignment: .bottomLeading) {
                    if isRevealedBlocked {
                        Text("已屏蔽")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(NeiroTheme.mediaPrimary)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(NeiroTheme.mediaScrim, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .padding(8)
                            .allowsHitTesting(false)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.16 : 0.04), radius: 6, y: 2)

            Text((record.workTitle.isEmpty ? "未知作品" : record.workTitle).neiroLocalized)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(nil)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            if !circleText.isEmpty || !vaNames.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        if !circleText.isEmpty {
                            Text(circleText)
                                .foregroundStyle(NeiroTheme.infoText)
                            if !vaNames.isEmpty {
                                Text(" ｜ ")
                                    .foregroundStyle(NeiroTheme.textTertiary)
                            }
                        }
                        ForEach(Array(vaNames.enumerated()), id: \.offset) { idx, vaName in
                            if idx > 0 {
                                Text(" ∙ ")
                                    .foregroundStyle(NeiroTheme.textTertiary)
                            }
                            Text(vaName)
                                .foregroundStyle(NeiroTheme.accentText)
                        }
                    }
                    .font(.caption2)
                    .lineLimit(1)
                }
            }

            HStack(spacing: 4) {
                Image(systemName: "clock")
                    .font(.system(size: 9))
                Text(verbatim: formatRelativeDate(record.lastPlayedAt, relativeTo: relativeReferenceDate))
                    .font(.caption2.monospacedDigit())
            }
            .foregroundStyle(NeiroTheme.textSecondary)
            .frame(maxWidth: .infinity, minHeight: 14, alignment: .leading)
        }
        .padding(10)
        .frame(maxWidth: 320, alignment: .leading)
    }
}

/// 跨 actor 传递的作品摘要，在完整作品加载前提供详情占位内容。
struct PlaybackWorkSnapshot: Sendable, Equatable {
    let workID: Int
    let title: String
    let circle: String?
    let artworkURL: URL?

    init(workID: Int, title: String, circle: String? = nil, artworkURL: URL? = nil) {
        self.workID = workID
        self.title = title
        self.circle = circle
        self.artworkURL = artworkURL
    }
}

/// 从播放记录加载完整作品后进入详情页，续播判断由详情页处理。
/// 加载和错误状态使用快照占位及独立页头，成功后由详情页接管页头。
struct PlaybackHistoryWorkDestination: View {
    let workID: Int
    let snapshot: PlaybackWorkSnapshot?
    @Environment(\.asmrAPI) private var api
    @Environment(\.dismiss) private var dismiss
    @State private var work: Work?
    @State private var status: DestStatus = .loading
    @State private var loadGeneration = 0

    enum DestStatus { case loading, loaded, error }

    init(workID: Int, snapshot: PlaybackWorkSnapshot? = nil) {
        self.workID = workID
        self.snapshot = snapshot
    }

    /// 返回快照标题，缺失时使用默认标题；导航页头另用固定标题。
    static func headerTitle(snapshot: PlaybackWorkSnapshot?) -> String {
        let t = snapshot?.title ?? ""
        return t.isEmpty ? "作品详情" : t
    }

    static let fixedHeaderTitle = "作品详情"

    /// 加载和错误状态共用的快照卡片显示数据。
    struct SnapshotCardProjection: Equatable {
        let cardTitle: String
        let cardCircle: String?
        let artworkURL: URL?
    }

    static func cardProjection(
        snapshot: PlaybackWorkSnapshot?,
        derivedArtworkURL: URL?
    ) -> SnapshotCardProjection {
        let title = snapshot?.title ?? ""
        let cardTitle = title.isEmpty ? "未知作品" : title
        let circle: String?
        if let c = snapshot?.circle, !c.isEmpty {
            circle = c
        } else {
            circle = nil
        }
        let artwork = snapshot?.artworkURL ?? derivedArtworkURL
        return SnapshotCardProjection(
            cardTitle: cardTitle,
            cardCircle: circle,
            artworkURL: artwork
        )
    }

    /// 拒绝已取消或被后续请求取代的结果。
    static func shouldApplyResult(
        generation gen: Int,
        currentGeneration: Int,
        isCancelled: Bool
    ) -> Bool {
        gen == currentGeneration && !isCancelled
    }

    var body: some View {
        Group {
            if let api, let localWork = resolvedLocalWork {
                WorkDetailView(work: localWork, api: api)
            } else if workID <= 0 {
                errorView
                    .transparentHeader(.secondary, Self.fixedHeaderTitle) { dismiss() }
                    .navigationBarBackButtonHidden(true)
            } else if let api {
                // 直接进入详情骨架页，由详情页一次性并发拉取详情与音轨树，省去中转等待页与重复请求。
                WorkDetailView(work: directSeedWork, api: api)
            } else {
                fallbackDestinationBody
            }
        }
    }

    @MainActor
    private var resolvedLocalWork: Work? {
        LocalAudioLibraryStore.shared.record(forWorkID: workID)?.toWork()
    }

    /// 优先合并调用方快照与本地元数据快照库，让详情首帧即展示真标题、社团、声优与标签。
    @MainActor
    private var directSeedWork: Work {
        let cached = WorkMetadataSnapshotStore.shared.metadata(forWorkIDs: [workID]).first
        let snapTitle = snapshot?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cachedTitle = cached?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedTitle = !snapTitle.isEmpty ? snapTitle : cachedTitle

        let snapCircle = snapshot?.circle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cachedCircle = cached?.circleName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedCircle = !snapCircle.isEmpty ? snapCircle : (cachedCircle.isEmpty ? nil : cachedCircle)

        let resolvedSourceID = cached?.sourceID.isEmpty == false ? cached?.sourceID : nil
        let resolvedVAs = cached?.vas.map { Va(id: $0.id, name: $0.name) }
        let resolvedTags = cached?.tags.map { Tag(id: $0.id, name: $0.name) }

        return Work.seedPlaceholder(
            id: workID,
            title: resolvedTitle,
            sourceId: resolvedSourceID,
            circleId: cached?.circleID,
            circleName: resolvedCircle,
            vas: resolvedVAs?.isEmpty == true ? nil : resolvedVAs,
            tags: resolvedTags?.isEmpty == true ? nil : resolvedTags
        )
    }

    @ViewBuilder
    private var fallbackDestinationBody: some View {
        Group {
            switch status {
            case .loading:
                loadingView
                    .transparentHeader(.secondary, Self.fixedHeaderTitle) { dismiss() }
                    .navigationBarBackButtonHidden(true)
            case .error:
                errorView
                    .transparentHeader(.secondary, Self.fixedHeaderTitle) { dismiss() }
                    .navigationBarBackButtonHidden(true)
            case .loaded:
                if let work, let api {
                    WorkDetailView(work: work, api: api)
                } else {
                    errorView
                        .transparentHeader(.secondary, Self.fixedHeaderTitle) { dismiss() }
                        .navigationBarBackButtonHidden(true)
                }
            }
        }
        .task(id: workID) { await load() }
    }

    // MARK: - 加载与失败占位

    private var loadingView: some View {
        let proj = Self.cardProjection(snapshot: snapshot, derivedArtworkURL: derivedArtworkURL)
        let hasKnownTitle = !(snapshot?.title ?? "").isEmpty
        return ScrollView {
            VStack(spacing: 18) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight + 8)

                VStack(spacing: 12) {
                    RemoteImage(
                        url: proj.artworkURL,
                        contentMode: .fill,
                        targetPointSize: CGSize(width: 264, height: 264)
                    )
                    .frame(width: 132, height: 132)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(NeiroTheme.hairline, lineWidth: 0.6)
                    }

                    if hasKnownTitle {
                        Text(proj.cardTitle.neiroLocalized)
                            .font(.headline)
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    } else {
                        VStack(spacing: 8) {
                            NeiroSkeletonBlock(cornerRadius: 6)
                                .frame(width: 220, height: 18)
                            NeiroSkeletonBlock(cornerRadius: 5)
                                .frame(width: 150, height: 14)
                        }
                        .padding(.top, 2)
                    }

                    if let circle = proj.cardCircle {
                        Text(circle)
                            .font(.subheadline)
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .lineLimit(1)
                            .padding(.horizontal, 24)
                    } else {
                        NeiroSkeletonBlock(cornerRadius: 5)
                            .frame(width: 110, height: 13)
                    }

                    HStack(spacing: 8) {
                        NeiroSkeletonBlock(cornerRadius: 8).frame(width: 64, height: 26)
                        NeiroSkeletonBlock(cornerRadius: 8).frame(width: 78, height: 26)
                        NeiroSkeletonBlock(cornerRadius: 8).frame(width: 56, height: 26)
                    }
                    .padding(.top, 6)
                }

                DirectoryRowsSkeleton(count: 4, horizontalPadding: 20)
                    .padding(.top, 6)
            }
            .miniPlayerContentPadding()
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.hidden)
        .background(NeiroTheme.background)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(NeiroLocalization.string("加载中…"))
    }

    private var errorView: some View {
        snapshotContainer { errorFooter }
    }

    @ViewBuilder
    private func snapshotContainer<Footer: View>(@ViewBuilder footer: () -> Footer) -> some View {
        VStack(spacing: 16) {
            Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight + 8)
            Spacer(minLength: 24)
            snapshotCard
            footer()
            Spacer(minLength: 48)
            Spacer(minLength: 48)
        }
        .miniPlayerContentPadding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(NeiroTheme.background)
    }

    @ViewBuilder
    private var snapshotCard: some View {
        let proj = Self.cardProjection(snapshot: snapshot, derivedArtworkURL: derivedArtworkURL)
        VStack(spacing: 10) {
            // 按原图解码，避免高像素密度屏幕上的封面模糊。
            RemoteImage(url: proj.artworkURL)
                .frame(width: 132, height: 132)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            Text(proj.cardTitle.neiroLocalized)
                .font(.headline)
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            if let circle = proj.cardCircle {
                Text(circle)
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .lineLimit(1)
                    .padding(.horizontal, 24)
            }
        }
    }

    private var errorFooter: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(NeiroTheme.accentText)
                Text("作品加载失败")
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textSecondary)
            }
            Button("重试") {
                Task { await load() }
            }
            .buttonStyle(NeiroTextActionStyle())
        }
        .accessibilityLabel("作品加载失败，点按重试")
    }

    private var derivedArtworkURL: URL? {
        guard let api else { return nil }
        return api.coverURL(workId: workID, type: "main")
    }

    private func load() async {
        guard let api else { status = .error; return }
        let originRoute: APIOriginRoute = SelfHostedServerStore.shared.currentRouteOverride.map { .selfHosted($0) } ?? .official
        loadGeneration += 1
        let gen = loadGeneration
        status = .loading
        do {
            let loaded = try await api.getWork(id: workID, originRoute: originRoute)
            guard Self.shouldApplyResult(generation: gen, currentGeneration: loadGeneration, isCancelled: Task.isCancelled) else { return }
            work = loaded
            status = .loaded
        } catch {
            guard Self.shouldApplyResult(generation: gen, currentGeneration: loadGeneration, isCancelled: Task.isCancelled) else { return }
            if error.isWorkNotFoundAPIError {
                await AudioPlayerService.shared.purgeDeletedServerWork(
                    workID: workID,
                    api: api,
                    originRoute: originRoute
                )
            }
            status = .error
        }
    }
}

// MARK: - 快照菜单

/// 提供播放快照菜单的动作条件与复制操作；账户业务动作仍需加载完整作品。
enum SnapshotWorkMenu {
    /// 校验真实 RJ 番号，避免把内部作品 ID 当作来源编号。
    static func hasRealRJ(_ sourceID: String?) -> Bool {
        guard let sid = sourceID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sid.isEmpty else { return false }
        return sid.range(of: #"^RJ\d{6,8}$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    @MainActor
    static func copyTitle(_ title: String) {
        ClipboardFeedback.copy(title, message: "已复制标题")
    }

    /// 复制有效 RJ 番号并统一大写；无效来源编号不写剪贴板。
    @MainActor
    static func copyRJ(_ sourceID: String?) {
        guard let sid = sourceID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sid.isEmpty,
              sid.range(of: #"^RJ\d{6,8}$"#, options: [.regularExpression, .caseInsensitive]) != nil else { return }
        ClipboardFeedback.copy(sid.uppercased(), message: "已复制 RJ 号")
    }

    @MainActor
    static func copyCatalogCode(_ sourceID: String?, hasCircleMetadata: Bool = false) {
        guard let sid = sourceID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sid.isEmpty,
              Work.isFormalCatalogCode(sid, hasStructuredMetadata: hasCircleMetadata) else { return }
        if Work.isRealCatalogCode(sid) {
            ClipboardFeedback.copy(sid.uppercased(), message: "已复制 RJ 号")
        } else if let dmm = Work.normalizedDMMDoujinCode(sid) {
            ClipboardFeedback.copy(dmm, message: "已复制编号")
        } else {
            ClipboardFeedback.copy(sid.uppercased(), message: "已复制编号")
        }
    }

    static func hasCopyableCatalogCode(_ sourceID: String?, hasCircleMetadata: Bool = false) -> Bool {
        guard let sid = sourceID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sid.isEmpty else { return false }
        return Work.isFormalCatalogCode(sid, hasStructuredMetadata: hasCircleMetadata)
    }

    static func copyCatalogTitleKey(_ sourceID: String?) -> String {
        guard let sid = sourceID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sid.isEmpty else { return "复制 RJ 号" }
        return Work.isRealCatalogCode(sid) ? "复制 RJ 号" : "复制编号"
    }

    /// 判断动作是否需要加载完整作品；复制操作仅使用本地快照。
    static func requiresFullWork(_ action: WorkContextAction) -> Bool {
        switch action {
        case .favourite, .mark, .addToPlaylist: return true
        case .copyTitle, .copyRJ: return false
        }
    }

    /// 拒绝已取消或被后续菜单操作取代的加载结果。
    static func shouldApplyLoadResult(generation gen: Int, currentGeneration: Int, isCancelled: Bool) -> Bool {
        gen == currentGeneration && !isCancelled
    }

    /// 生成收藏按钮状态；未登录时仍可点击，以便触发登录提示。
    static func favouriteLabelResolved(
        isFavourite: Bool?,
        inProgress: Bool,
        isVerifyingAccount: Bool
    ) -> (title: String, image: String, disabled: Bool) {
        let isFav = isFavourite == true
        let title = isFav ? "取消收藏" : "收藏作品"
        let image = isFav ? "heart.fill" : "heart"
        let disabled = inProgress || isVerifyingAccount
        return (title, image, disabled)
    }

    /// 优先使用菜单加载器缓存的完整作品，其次复用播放器已加载的内存缓存。
    static func effectiveCachedWork(
        workID: Int,
        loadedCache: [Int: Work],
        playerCached: Work?
    ) -> Work? {
        loadedCache[workID] ?? playerCached
    }
}

/// 按需为快照菜单加载完整作品，丢弃过期请求，并将业务动作限定于发起时的登录会话。
/// 加载失败后可重新选择菜单动作重试。
@MainActor
@Observable
final class SnapshotWorkMenuLoader {
    private(set) var workCache: [Int: Work] = [:]
    private(set) var loadingWorkID: Int?
    private(set) var errorWorkID: Int?
    private(set) var coverReloadTokens: [Int: Int] = [:]
    private(set) var refreshingWorkIDs: Set<Int> = []
    private var generation = 0
    private(set) var actionTask: Task<Void, Never>?
    @ObservationIgnored private var prefetchTasks: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var refreshTasks: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private let playerCachedWork: @MainActor (Int) -> Work?
    @ObservationIgnored private let cachePlayerWork: @MainActor (Work) -> Void
    @ObservationIgnored private let recordSnapshotWork: @MainActor (Work) -> Void

    init(
        playerCachedWork: (@MainActor (Int) -> Work?)? = nil,
        cachePlayerWork: (@MainActor (Work) -> Void)? = nil,
        recordSnapshotWork: (@MainActor (Work) -> Void)? = nil
    ) {
        self.playerCachedWork = playerCachedWork ?? { AudioPlayerService.shared.cachedWork(for: $0) }
        self.cachePlayerWork = cachePlayerWork ?? { AudioPlayerService.shared.cacheWork($0) }
        self.recordSnapshotWork = recordSnapshotWork ?? { WorkMetadataSnapshotStore.shared.record(mainSiteWork: $0) }
    }

    func isLoading(_ workID: Int) -> Bool { loadingWorkID == workID }
    func hasError(_ workID: Int) -> Bool { errorWorkID == workID }
    func errorMessage(for workID: Int) -> String? {
        guard errorWorkID == workID else { return nil }
        return "作品信息加载失败"
    }

    func cachedWork(for workID: Int) -> Work? {
        SnapshotWorkMenu.effectiveCachedWork(
            workID: workID,
            loadedCache: workCache,
            playerCached: playerCachedWork(workID)
        )
    }

    func coverReloadToken(for workID: Int) -> Int {
        coverReloadTokens[workID, default: 0]
    }

    /// 预热续播栏完整作品缓存，确保长按预览优先命中共用卡片形态；若服务端返回 404/410 则静默清理已删除作品的本机残留。
    func prefetchWorks(
        _ records: [WorkPlaybackHistoryRecord],
        api: AsmrAPI?,
        review: UserReviewService?,
        forceRevalidate: Bool = false
    ) {
        let activeIDs = Set(records.map(\.workID))
        for (id, task) in prefetchTasks where !activeIDs.contains(id) {
            task.cancel()
            prefetchTasks.removeValue(forKey: id)
        }
        let originRoute: APIOriginRoute = SelfHostedServerStore.shared.currentRouteOverride.map { .selfHosted($0) } ?? .official
        for record in records {
            let workID = record.workID
            if let localRecord = LocalAudioLibraryStore.shared.record(forWorkID: workID) {
                workCache[workID] = localRecord.toWork()
                continue
            }
            guard workID > 0 else { continue }
            if !forceRevalidate {
                if workCache[workID] != nil { continue }
                if let playerCached = playerCachedWork(workID) {
                    workCache[workID] = playerCached
                    recordSnapshotWork(playerCached)
                    review?.hydrate(from: playerCached)
                    continue
                }
            }
            guard let api, prefetchTasks[workID] == nil else { continue }
            prefetchTasks[workID] = Task { @MainActor [weak self] in
                defer { self?.prefetchTasks.removeValue(forKey: workID) }
                do {
                    let work = try await api.getWork(id: workID, originRoute: originRoute)
                    guard !Task.isCancelled else { return }
                    self?.workCache[workID] = work
                    self?.cachePlayerWork(work)
                    self?.recordSnapshotWork(work)
                    review?.hydrate(from: work)
                } catch {
                    guard !Task.isCancelled else { return }
                    if error.isWorkNotFoundAPIError {
                        self?.workCache.removeValue(forKey: workID)
                        await AudioPlayerService.shared.purgeDeletedServerWork(
                            workID: workID,
                            api: api,
                            originRoute: originRoute
                        )
                    }
                }
            }
        }
    }

    /// 刷新续播作品封面磁盘缓存与完整详情；若服务端确认作品已移除（404/410），自动清理该作品本机记录。
    func refreshWork(
        record: WorkPlaybackHistoryRecord,
        api: AsmrAPI?,
        auth: AuthSession,
        library: UserLibraryService,
        review: UserReviewService?
    ) {
        let targetID = record.workID
        guard !refreshingWorkIDs.contains(targetID) else { return }
        coverReloadTokens[targetID, default: 0] &+= 1
        errorWorkID = nil
        if LocalAudioLibraryStore.shared.record(forWorkID: targetID) != nil {
            refreshingWorkIDs.insert(targetID)
            refreshTasks[targetID]?.cancel()
            refreshTasks[targetID] = Task { @MainActor [weak self] in
                defer {
                    self?.refreshingWorkIDs.remove(targetID)
                    self?.refreshTasks.removeValue(forKey: targetID)
                }
                if let updated = await LocalAudioLibraryStore.shared.refreshWork(workID: targetID) {
                    self?.workCache[targetID] = updated.toWork()
                }
            }
            return
        }
        guard targetID > 0, let api else { return }
        let originRoute: APIOriginRoute = SelfHostedServerStore.shared.currentRouteOverride.map { .selfHosted($0) } ?? .official
        refreshingWorkIDs.insert(targetID)
        refreshTasks[targetID]?.cancel()
        refreshTasks[targetID] = Task { @MainActor [weak self] in
            defer {
                self?.refreshingWorkIDs.remove(targetID)
                self?.refreshTasks.removeValue(forKey: targetID)
            }
            let imageContext = originRoute.sourceRequestContext
            await ImageDiskCache.shared.remove(
                api.coverURL(workId: targetID, type: "main", originRoute: originRoute),
                sourceContext: imageContext
            )
            await ImageDiskCache.shared.remove(
                api.coverURL(workId: targetID, type: "240x240", originRoute: originRoute),
                sourceContext: imageContext
            )
            let sessionRevision = auth.sessionRevision
            do {
                let fresh = try await api.getWork(id: targetID, originRoute: originRoute)
                guard !Task.isCancelled else { return }
                self?.workCache[targetID] = fresh
                self?.cachePlayerWork(fresh)
                if !auth.isSelfHostedCloudSession, auth.state == .authenticated, auth.sessionRevision == sessionRevision {
                    self?.recordSnapshotWork(fresh)
                }
                review?.hydrate(from: fresh)
            } catch {
                guard !Task.isCancelled else { return }
                if error.isWorkNotFoundAPIError {
                    self?.workCache.removeValue(forKey: targetID)
                    await AudioPlayerService.shared.purgeDeletedServerWork(
                        workID: targetID,
                        api: api,
                        originRoute: originRoute
                    )
                    return
                }
            }
            if auth.isCloudAuthenticated, !Task.isCancelled {
                await library.loadFavouriteStatus(workID: targetID)
                await review?.ensureCompleteReview(for: targetID, forceRefresh: true)
            }
        }
    }

    /// 屏蔽续播作品：优先使用已缓存完整作品，离线时回退本地快照字段，无需联网阻塞。
    func blockWork(
        record: WorkPlaybackHistoryRecord,
        blocklist: BlocklistStore,
        onSuccess: () -> Void,
        onError: (String) -> Void
    ) {
        let targetWork: Work
        if let cached = cachedWork(for: record.workID) {
            targetWork = cached
        } else {
            let title = record.workTitle.isEmpty
                ? ContinueListeningSection.formattedSourceCode(workID: record.workID, sourceID: record.sourceID)
                : record.workTitle
            let sourceID: String? = SnapshotWorkMenu.hasCopyableCatalogCode(
                record.sourceID,
                hasCircleMetadata: !record.circleName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || (cachedWork(for: record.workID)?.hasStructuredCatalogMetadata == true)
            ) ? (Work.normalizedDMMDoujinCode(record.sourceID) ?? record.sourceID.uppercased()) : nil
            targetWork = Work.seedPlaceholder(
                id: record.workID,
                title: title,
                sourceId: sourceID,
                circleName: record.circleName.isEmpty ? nil : record.circleName
            )
        }
        do {
            try BlockTarget.work(targetWork).block(in: blocklist)
            onSuccess()
        } catch {
            onError(NetworkErrorText.message(for: error))
        }
    }

    /// 执行快照菜单动作；复制无需登录，账户动作要求登录并取得完整作品。
    func perform(
        record: WorkPlaybackHistoryRecord,
        action: WorkContextAction,
        api: AsmrAPI?,
        router: WorkContextActionRouter,
        floatingPanel: FloatingPanelCoordinator,
        onLogin: @escaping () -> Void
    ) {
        actionTask?.cancel()
        actionTask = nil
        generation += 1
        let gen = generation
        loadingWorkID = nil
        errorWorkID = nil
        if action == .copyTitle {
            SnapshotWorkMenu.copyTitle(record.workTitle)
            return
        }
        if action == .copyRJ {
            SnapshotWorkMenu.copyCatalogCode(
                record.sourceID,
                hasCircleMetadata: !record.circleName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || (cachedWork(for: record.workID)?.hasStructuredCatalogMetadata == true)
            )
            return
        }
        guard record.workID > 0,
              LocalAudioLibraryStore.shared.record(forWorkID: record.workID) == nil else {
            return
        }
        if router.auth.isSelfHostedCloudSession {
            if !router.auth.isCloudAuthenticated {
                floatingPanel.present(LoginPromptFloatingCard(
                    message: "请登录当前自建服务器",
                    onLogin: {
                        floatingPanel.dismiss()
                        SelfHostedLoginPresenter.presentActiveServerEditor()
                    },
                    onCancel: { floatingPanel.dismiss() }
                ))
                return
            }
        } else {
            switch router.auth.state {
            case .authenticating:
                return
            case .restoring:
                // 验证在途时静默忽略；离线保留凭据的终态引导重新验证，避免点击无响应。
                guard !router.auth.isVerifyingAccount else { return }
                floatingPanel.present(LoginPromptFloatingCard(
                    message: "此操作需要登录 ASMR.ONE 账户",
                    onLogin: { floatingPanel.dismiss(); onLogin() },
                    onCancel: { floatingPanel.dismiss() }
                ))
                return
            case .loggedOut, .expired:
                floatingPanel.present(LoginPromptFloatingCard(
                    onLogin: { floatingPanel.dismiss(); onLogin() },
                    onCancel: { floatingPanel.dismiss() }
                ))
                return
            case .authenticated:
                break
            }
        }
        let sessionRevision = router.auth.effectiveCloudSessionRevision
        if let cached = cachedWork(for: record.workID) {
            workCache[record.workID] = cached
            router.handle(cached, action)
            return
        }
        loadingWorkID = record.workID
        errorWorkID = nil
        guard record.workID > 0, let api else {
            applyFailure(workID: record.workID, gen: gen)
            return
        }
        actionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let work = try await api.getWork(id: record.workID)
                guard SnapshotWorkMenu.shouldApplyLoadResult(
                    generation: gen, currentGeneration: self.generation, isCancelled: Task.isCancelled) else { return }
                self.workCache[record.workID] = work
                self.cachePlayerWork(work)
                self.loadingWorkID = nil
                // 元数据可跨账户缓存；账户画像快照与延迟业务动作只能属于发起时的同一已登录或自建会话。
                guard router.auth.isCloudAuthenticated,
                      router.auth.effectiveCloudSessionRevision == sessionRevision else { return }
                if !router.auth.isSelfHostedCloudSession {
                    self.recordSnapshotWork(work)
                }
                router.handle(work, action)
            } catch {
                guard SnapshotWorkMenu.shouldApplyLoadResult(
                    generation: gen, currentGeneration: self.generation, isCancelled: Task.isCancelled) else { return }
                self.loadingWorkID = nil
                guard router.auth.isCloudAuthenticated,
                      router.auth.effectiveCloudSessionRevision == sessionRevision else { return }
                self.applyFailure(workID: record.workID, gen: gen)
            }
        }
    }

    private func applyFailure(workID: Int, gen: Int) {
        guard gen == generation else { return }
        loadingWorkID = nil
        errorWorkID = workID
    }
}

/// 为续播卡片与历史记录共用作品菜单，收藏状态由宿主提供。
@ViewBuilder
func snapshotWorkMenuButtons(
    workID: Int,
    sourceID: String?,
    isLocalWork: Bool = false,
    hasCircleMetadata: Bool = false,
    progress: ReviewProgress? = nil,
    isInPlaylist: Bool = false,
    favouriteLabel: @escaping (Int) -> (title: String, image: String, disabled: Bool),
    trailingImage: Bool = false,
    showsDividers: Bool = false,
    onRefresh: (() -> Void)? = nil,
    onBlock: (() -> Void)? = nil,
    onRemove: (() -> Void)? = nil,
    onAction: @escaping (WorkContextAction) -> Void
) -> some View {
    let canCopyCatalog = SnapshotWorkMenu.hasCopyableCatalogCode(sourceID, hasCircleMetadata: hasCircleMetadata)
    let actions: [WorkContextAction] = isLocalWork
        ? (canCopyCatalog ? [.copyTitle, .copyRJ] : [.copyTitle])
        : WorkContextAction.allCases
    ForEach(actions, id: \.self) { action in
        if action == .favourite {
            let state = favouriteLabel(workID)
            NeiroMenuButton(LocalizedStringKey(state.title), systemImage: state.image, trailingImage: trailingImage) {
                onAction(action)
            }
            .disabled(state.disabled)
        } else {
            let actionTitle: String = switch action {
            case .copyRJ:
                SnapshotWorkMenu.copyCatalogTitleKey(sourceID)
            case .mark:
                progress?.workMenuLocalizationKey ?? action.title
            case .addToPlaylist:
                isInPlaylist ? "已加入播放列表" : action.title
            case .favourite, .copyTitle:
                action.title
            }
            let actionImage: String = switch action {
            case .mark:
                progress?.iconName ?? action.systemImage
            case .addToPlaylist:
                isInPlaylist ? "rectangle.stack.fill" : action.systemImage
            case .favourite, .copyTitle, .copyRJ:
                action.systemImage
            }
            NeiroMenuButton(LocalizedStringKey(actionTitle), systemImage: actionImage, trailingImage: trailingImage) {
                onAction(action)
            }
            .disabled(action == .copyRJ && !canCopyCatalog)
        }
        if showsDividers && (action != actions.last || onRefresh != nil || onBlock != nil || onRemove != nil) {
            Divider()
        }
    }
    if let onRefresh {
        NeiroMenuButton("刷新作品", systemImage: "arrow.2.circlepath", trailingImage: trailingImage, action: onRefresh)
        if showsDividers && (onBlock != nil || onRemove != nil) {
            Divider()
        }
    }
    if let onBlock {
        NeiroMenuButton("屏蔽作品", systemImage: "eye.slash", trailingImage: trailingImage, action: onBlock)
        if showsDividers && onRemove != nil {
            Divider()
        }
    }
    if let onRemove {
        NeiroMenuButton("移除记录", systemImage: "trash", role: .destructive, trailingImage: trailingImage, action: onRemove)
    }
}

/// 自建目录单曲在「继续收听」中的横滑卡片，样式与主站 `ContinueListeningCard` 一致。
private struct SelfHostedContinueDirectoryCard: View {
    let track: LocalFileTreeTrackRecord
    let scope: ExternalLibraryScope
    let relativeReferenceDate: Date

    @Environment(\.asmrAPI) private var api
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel

    var body: some View {
        let artworkURL = track.isSourceRemoved ? nil : track.artworkURLString.flatMap(URL.init(string:))
        let fallbackImage = ExternalFallbackArtwork.trackRowFallbackImage(for: track)
        let cardSurface = VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: track.trackTitle)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)

            if track.isSourceRemoved {
                Text("已移除")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(NeiroTheme.accentText)
                    .lineLimit(1)
            } else {
                Text(verbatim: formatRelativeDate(track.lastPlayedAt ?? track.updatedAt, relativeTo: relativeReferenceDate))
                    .font(.caption2)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.leading, 66)
        .padding(.trailing, 10)
        .frame(width: 176, height: 66, alignment: .leading)
        .background(alignment: .leading) {
            NeiroInsetGradientArtworkLayer(
                url: artworkURL,
                targetPointSize: CGSize(width: 164, height: 112),
                inset: 6,
                cornerRadius: 5,
                maxArtworkWidth: 82,
                widthRatio: 0.46,
                fallbackImage: fallbackImage
            )
            .opacity(track.isSourceRemoved ? 0.65 : 1.0)
        }
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .neiroCardSurface(cornerRadius: 13)
        .contentShape(Rectangle())

        if let node = makeTrackNode() {
            cardSurface
                .modifier(FileTreeTrackLongPressModifier(
                    scope: scope,
                    providerID: track.providerID,
                    instanceID: track.instanceID,
                    twoLetterCode: track.twoLetterCode,
                    directoryPath: track.directoryPath,
                    rawWorkKey: track.rawWorkKey,
                    node: node,
                    selfHostedWorkID: track.selfHostedWorkID,
                    subtitleLine: track.formattedMetaLine,
                    artworkURLString: track.artworkURLString,
                    isSourceRemoved: track.isSourceRemoved,
                    showsMarkingActions: !track.isSourceRemoved,
                    onOpenDirectory: (!track.isSourceRemoved ? { SelfHostedDirectoryJumpTarget.navigate(for: track, scope: scope) } : nil),
                    removeRecordTitle: track.isSourceRemoved ? "清理" : "移除记录",
                    onRemoveRecord: {
                        if track.isSourceRemoved {
                            ExternalPersonalLibraryStore.shared.removeFileTreeTrack(scope: scope, trackIdentityKey: track.trackIdentityKey)
                        } else {
                            ExternalPersonalLibraryStore.shared.clearFileTreeTrackContinueListening(scope: scope, trackIdentityKey: track.trackIdentityKey)
                        }
                    },
                    onPrimaryTap: { openTrack() }
                ))
        } else {
            Button {
                openTrack()
            } label: {
                cardSurface
            }
            .buttonStyle(.plain)
        }
    }

    private func openTrack() {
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

    private func makeTrackNode() -> TrackNode? {
        let ext = track.fileExt.lowercased()
        let isVideo = ["mp4", "mov", "m4v", "mkv", "webm", "avi", "flv"].contains(ext)
        return try? TrackNode(
            type: isVideo ? .video : .audio,
            title: track.trackTitle,
            hash: track.selfHostedTrackHash ?? track.rawTrackKey,
            mediaStreamUrl: track.mediaStreamUrl,
            size: track.fileSize,
            duration: track.durationSeconds,
            formatHint: ext.isEmpty ? nil : ext
        )
    }
}

/// 格式化播放时长为 m:ss 或 h:mm:ss；非正数或非有限值返回 "--:--"。
func formatPlaybackTime(seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "--:--" }
    let total = Int(seconds.rounded())
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
}
