import SwiftUI
import UIKit
import Observation
import SwiftData
import OSLog

/// 根导航栈中的作品路由；设置使用独立呈现会话。
enum RootRoute: Hashable {
    case work(Work)
}

/// 装配根导航、全局浮层与播放器转场，共享服务及协调器。
struct RootView: View {
    let api: AsmrAPI
    let auth: AuthSession
    var accountRegistry: AccountRegistryStore = AccountRegistryStore()
    let library: UserLibraryService
    let review: UserReviewService
    let playlists: PlaylistService
    let recommendation: RecommendationService
    let playlistMembership: WorkPlaylistMembershipService
    let resumeSettings: ResumePromptSettings
    let checkpointStore: PlaybackCheckpointStore
    let avatarStore: AvatarStore
    let similarWorks: SimilarWorksService
    let creatorWorks: CreatorWorksService
    let relatedDisplay: RelatedWorksDisplaySettings
    let persistenceStore: PlaybackPersistenceStore
    let persistenceAllocator: PersistentRevisionAllocator
    /// 外部音源注册表；总开关关闭时内部 provider 不可用。
    let externalSources: ExternalSourceRegistry
    var subtitleLibrary: SubtitleLibraryStore = .shared
    var blocklist: BlocklistStore = .shared

    /// 会话代次或数据源切换代次变化时重新同步隔离存储和页面数据。
    private var accountSyncKey: String {
        "\(auth.state)|\(auth.sessionRevision)|\(selfHostedStore.switchRevision)"
    }
    private var effectiveStorageAccountKey: String? {
        selfHostedStore.activeServer?.storageAccountKey ?? auth.storageAccountKey
    }
    @State private var selfHostedStore = SelfHostedServerStore.shared
    @State private var lyricsPiPManager = LyricsPiPManager()
    @State private var lyricsStore = LyricsStore()
    @State private var requestedLyricsSourceKey: String?
    @State private var lyricsPreparationTask: Task<Void, Never>?
    private let player = AudioPlayerService.shared
    private let appearanceSettings = AppearanceSettings.shared
    private let subtitleLogger = Logger(subsystem: "com.neiro.app", category: "SubtitleLibrary")
    private let lifecycleLogger = NeiroLogger(category: "App")
    @State private var bootstrap = RootBootstrapTask()
    /// 当前已挂载到本地隔离存储（SQLite/打点/画像/足迹/待命队列）的账户键；nil 代表访客存储。
    @State private var activeStorageAccountKey: String?
    @State private var activeAuthAccountKey: String?
    @State private var didInitializeStorageScope = false
    /// 启动初期的基础设施（旧数据认领 + 协调器注入）就绪任务；切号同步须先等其完成。
    @State private var coreBootstrapTask: Task<Void, Never>?
    @State private var storageSwitchTask: Task<Void, Never>?

    private var lyricsPresentationKey: String {
        SubtitlePlaybackRequest(track: player.currentTrack, library: subtitleLibrary).presentationKey
    }
    @State private var coordinator = PlayerPresentationCoordinator()
    @State private var miniPlayerOverlay = WindowMiniPlayerOverlay()
    @State private var resumeCoordinator = ResumePromptCoordinator()
    @State private var floatingPanel = FloatingPanelCoordinator()
    @State private var clipboardCoordinator = ClipboardWorkCoordinator.shared
    @State private var path: [RootRoute] = []
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(LanguagePreference.self) private var language

    private var pipAppearanceSyncKey: String {
        "\(appearanceSettings.mode.rawValue)|\(appearanceSettings.pipFollowsAppearance)|\(appearanceSettings.pipBackgroundRGB)|\(appearanceSettings.pipTextRGB)|\(colorScheme == .dark)"
    }

    var body: some View {
        // 读取 auth.state 与自建开关建立依赖，使 onChange 能捕获切换变化。
        let _ = auth.state
        let _ = selfHostedStore.switchRevision
        ZStack {
            NavigationStack(path: $path) {
                HomeView(api: api, path: $path)
                    .navigationDestination(for: RootRoute.self) { route in
                        switch route {
                        case .work(let work):
                            WorkDetailView(work: work, api: api, externalSources: externalSources)
                                .environment(
                                    \.sourceRequestContext,
                                    work.sourceMount == nil
                                        ? selfHostedStore.imageRequestContext(
                                            forURL: api.coverURL(workId: work.id, type: "main"),
                                            fallbackToActive: true
                                        )
                                        : .external
                                )
                        }
                    }
            }
            .tint(NeiroTheme.accentText)
            // 覆盖层占高只由滚动内容消费一次，不能再叠加 safeAreaInset；转场透明度不改变占高。
            .environment(\.miniPlayerContentInset,
                         player.currentTrack != nil ? MiniPlayer.occupiedHeight : 0)
            .allowsHitTesting(!floatingPanel.isPresented)
            .accessibilityHidden(floatingPanel.isPresented)

            // 停止仅隐藏卡片，保留其已打开的作品详情与模态导航实例。
            PlayerCardTransitionHost(cardProgress: coordinator.cardProgress,
                                     horizontalProgress: coordinator.horizontalProgress,
                                     sourceFrameProvider: {
                                         coordinator.phase == .expanding
                                             ? .opening(miniPlayerOverlay.sourceFrame)
                                             : .returning(miniPlayerOverlay.sourceFrame)
                                     })
                .opacity(coordinator.phase == .mini ? 0 : 1)
                .allowsHitTesting(coordinator.phase != .mini && !floatingPanel.isPresented)
                .accessibilityHidden(coordinator.phase == .mini || floatingPanel.isPresented)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .zIndex(100)

            FloatingPanelHost()
                .zIndex(200)

            NeiroPersistentVideoPiPHostOverlay()

            LyricsPiPHostOverlay(manager: lyricsPiPManager)
                .frame(width: LyricsPiPManager.hostPointSize.width,
                       height: LyricsPiPManager.hostPointSize.height)
                .clipShape(RoundedRectangle(cornerRadius: LyricsPiPManager.hostCornerRadius, style: .continuous))
                .padding(.top, lyricsPiPManager.hostTopOffset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .ignoresSafeArea()
                .transaction { $0.animation = nil }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .zIndex(lyricsPiPManager.hostOverlayZIndex)
        }
        // 在共同祖先注入，使导航、底部占位和浮层都能继承同一协调器。
        .environment(coordinator)
        .environment(miniPlayerOverlay)
        .environment(clipboardCoordinator)
        .background {
            WindowMiniPlayerRegistration(overlay: miniPlayerOverlay, coordinator: coordinator,
                                         blocked: floatingPanel.isPresented) { [coordinator] _ in coordinator.expand() }
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        }
        .environment(auth)
        .environment(library)
        .environment(blocklist)
        .environment(review)
        .environment(playlists)
        .environment(recommendation)
        .environment(playlistMembership)
        .environment(resumeSettings)
        .environment(avatarStore)
        .environment(resumeCoordinator)
        .environment(floatingPanel)
        .environment(lyricsPiPManager)
        .environment(lyricsStore)
        .environment(subtitleLibrary)
        // 界面语言由 LanguagePreference 决定：已固定的语言优先，否则按系统语言归一，
        // 不认识的语言回落简体中文。不使用 autoupdatingCurrent，避免 CFBundle 自行挑选。
        // 作品原文、站点内容与目录名始终保持原始语言。
        .environment(\.locale, language.resolvedLocale)
        .environment(similarWorks)
        .environment(creatorWorks)
        .environment(relatedDisplay)
        .environment(\.sourceRequestContext, selfHostedStore.activeImageRequestContext)
        .environment(\.playbackPersistenceStore, persistenceStore)
        .onAppear {
            miniPlayerOverlay.scenePhaseChanged(scenePhase)
            coordinator.reduceMotion = reduceMotion
            lyricsPiPManager.bindSubtitleServices(library: subtitleLibrary, store: lyricsStore)
            lyricsPiPManager.refreshAppearance()
            bootstrap.start { await bootstrapApplication() }
        }
        .onChange(of: pipAppearanceSyncKey) { _, _ in
            lyricsPiPManager.refreshAppearance()
        }
        .onChange(of: player.currentTrack?.id) { _, trackID in
            guard trackID == nil else { return }
            lyricsPiPManager.tearDown()
            coordinator.resetAfterPlaybackStopped()
        }
        .onChange(of: player.isPlaying) { _, _ in
            lyricsPiPManager.handlePlaybackStateChanged()
        }
        .onChange(of: player.isPlaybackSessionActive) { _, _ in
            lyricsPiPManager.handlePlaybackStateChanged()
        }
        .onChange(of: player.duration > 0 && player.duration.isFinite) { _, _ in
            lyricsPiPManager.handlePlaybackStateChanged()
        }
        .onChange(of: player.speed) { _, _ in
            lyricsPiPManager.handlePlaybackStateChanged()
        }
        .onChange(of: reduceMotion) { _, newValue in coordinator.reduceMotion = newValue }
        .onChange(of: player.currentTrack?.subtitleContext, initial: true) { _, context in
            guard let context else { return }
            let work = SubtitleWorkReference(
                catalogueID: context.catalogueID,
                workID: context.workID,
                sourceID: context.sourceID,
                title: player.currentTrack?.album ?? ""
            )
            // 仅当字幕库里确实存在可补全关联的对应番号组时才写盘，避免播放无字幕作品触发整库重压。
            Task { @MainActor in
                do {
                    try await subtitleLibrary.registerPlaybackWorkIfRelevant(work)
                } catch {
                    subtitleLogger.error("字幕作品关联失败：\(error.localizedDescription)")
                }
            }
        }
        // 偏移只重配已缓存时间轴；同源仍在加载时保留任务，完成后应用最新偏移。
        .onChange(of: lyricsPresentationKey, initial: true) { _, _ in
            let request = SubtitlePlaybackRequest(track: player.currentTrack, library: subtitleLibrary)
            if requestedLyricsSourceKey == request.key {
                let state = lyricsStore.state(for: request.key)
                if case .loaded = state {
                    lyricsPiPManager.configure(document: request.document(from: state), track: player.currentTrack)
                }
                return
            }
            requestedLyricsSourceKey = request.key
            lyricsPreparationTask?.cancel()
            lyricsPreparationTask = Task { await preparePlaybackLyrics(for: request.key) }
        }
        .onChange(of: accountSyncKey) { _, newScope in
            let targetKey = effectiveStorageAccountKey
            if targetKey != activeStorageAccountKey || auth.storageAccountKey != activeAuthAccountKey {
                similarWorks.clearAll()
                creatorWorks.clearAll()
            }
            enqueueAccountStorageSync(targetKey: targetKey)
            clipboardCoordinator.reprobeVisibleMatchIfNeeded(api: api, scopeKey: newScope)
        }
        .onChange(of: selfHostedStore.switchRevision) { _, _ in
            similarWorks.clearAll()
            creatorWorks.clearAll()
        }
        .onChange(of: selfHostedStore.isSelfHostedActive) { wasSelfHosted, isSelfHosted in
            if wasSelfHosted && !isSelfHosted && auth.state == .restoring && auth.isOffline {
                Task { await auth.restoreSession() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: SelfHostedServerStore.loginRequestedNotification)) { _ in
            SelfHostedLoginPresenter.presentActiveServerEditor()
        }
        .onChange(of: player.speakerGuardNoticeRevision) { _, _ in
            guard let message = player.speakerGuardNoticeMessage else { return }
            ClipboardFeedback.showTopNotice(message: message, systemImage: "speaker.slash")
        }
        // 仅在 background 发送持久化事件，避免 inactive → background 连续触发重复 flush。
        .onChange(of: scenePhase) { _, phase in
            miniPlayerOverlay.scenePhaseChanged(phase)
            lyricsPiPManager.handleScenePhase(phase)
            if phase == .inactive || phase == .background {
                player.forceCheckpoint()
            }
            if phase == .background {
                player.sendBackgroundPersistenceEvent()
            }
            if phase == .active {
                clipboardCoordinator.checkClipboard(api: api, scopeKey: accountSyncKey)
                Task { await NeiroUpdateService.shared.performAutomaticCheckIfDue() }
            }
        }
        .onOpenURL { url in
            Task { @MainActor in
                LocalAudioImportCoordinator.shared.handleIncomingExternalURL(url)
            }
        }
    }

    private func bootstrapApplication() async {
        let coreTask = Task { @MainActor in
            if !didInitializeStorageScope {
                activeStorageAccountKey = selfHostedStore.activeServer?.storageAccountKey ?? accountRegistry.activeAccountKey
                activeAuthAccountKey = auth.storageAccountKey
                didInitializeStorageScope = true
            }
            AudioPlayerService.shared.persistenceRevisionAllocator = persistenceAllocator
            AudioPlayerService.shared.updateMountedStorageScope(
                activeStorageAccountKey,
                officialAccountKey: activeAuthAccountKey,
                persistenceStore: persistenceStore,
                checkpointStore: checkpointStore
            )
            // 启动阶段先检查当前已激活账号是否尚未认领旧版遗留或 guest 历史数据，避免首个账号看到空统计。
            await claimLegacyStorageIfNeeded(forKey: activeStorageAccountKey)

            // 从数据库最大 revision 续接；播放器上的实例防止 Root 重建时重复注入。
            if AudioPlayerService.shared.persistenceCoordinator == nil {
                let maxSessionRev = await persistenceStore.maxKnownSessionRevision()
                let initialGeneration = AudioPlayerService.shared.advancePersistenceGenerationForStorageSwitch()
                let coordinator = PlaybackPersistenceCoordinator(
                    store: persistenceStore,
                    checkpointStore: checkpointStore,
                    revisionAllocator: persistenceAllocator,
                    initialSessionRevision: maxSessionRev)
                _ = await coordinator.resetForAccountSwitch(
                    initialSessionRevision: maxSessionRev,
                    minimumGeneration: initialGeneration
                )
                AudioPlayerService.shared.persistenceCoordinator = coordinator
                _ = await coordinator.recoverActiveSessions(now: Date())
                AudioPlayerService.shared.seedPersistenceFromCurrentState()
            }
        }
        coreBootstrapTask = coreTask
        await coreTask.value

        // 等待数据库期间若用户已登录或退出，不再发起隐式恢复。
        if auth.sessionRevision == 0 { await auth.restoreSession() }
        LocalAudioImportCoordinator.purgeStaleTemporaryImportFiles()
        let targetKey = effectiveStorageAccountKey
        let initialSync = enqueueAccountStorageSync(targetKey: targetKey, claimLegacyAfterSwitch: !selfHostedStore.isSelfHostedActive)
        await initialSync.value
        lifecycleLogger.info("应用启动完成，当前存储作用域: \(targetKey ?? "guest")")
        if scenePhase == .active {
            await NeiroUpdateService.shared.performAutomaticCheckIfDue()
        }
    }

    @discardableResult
    private func enqueueAccountStorageSync(targetKey: String?, claimLegacyAfterSwitch: Bool = false) -> Task<Void, Never> {
        let prev = storageSwitchTask
        let coreTask = coreBootstrapTask
        let task = Task { @MainActor in
            if let prev { await prev.value }
            if let coreTask { await coreTask.value }
            // 若队列在等待期间已被更新的切号或切服操作取代，跳过中间态的网络同步与指标写回。
            guard targetKey == effectiveStorageAccountKey else { return }
            // 严格按 FIFO 顺序串行执行，避免启动恢复与手动切号并发交错。
            await switchIsolatedStorageIfNeeded(to: targetKey)
            if claimLegacyAfterSwitch, !selfHostedStore.isSelfHostedActive {
                await claimLegacyStorageIfNeeded(forKey: targetKey)
            }
            guard targetKey == effectiveStorageAccountKey else { return }
            async let libraryTask: Void = library.ensureSynced()
            async let reviewTask: Void = review.ensureSynced()
            async let playlistsTask: Void = playlists.ensureSynced()
            async let membershipTask: Void = playlistMembership.ensureSynced()
            if selfHostedStore.isSelfHostedActive {
                _ = await (libraryTask, reviewTask, playlistsTask, membershipTask)
            } else {
                async let recommendationTask: Void = recommendation.ensureSynced()
                _ = await (libraryTask, reviewTask, playlistsTask, recommendationTask, membershipTask)
            }
            guard targetKey == effectiveStorageAccountKey else { return }
            avatarStore.syncWithCurrentAccount()
            await refreshAccountSummaryMetrics(forKey: targetKey)
            guard targetKey == auth.storageAccountKey else { return }
            if player.queue.count <= 1, player.currentTrack != nil {
                await player.hydrateQueueUsingTrackSelectionPolicy(api: api)
            }
        }
        storageSwitchTask = task
        return task
    }

    private func switchIsolatedStorageIfNeeded(to nextKey: String?) async {
        if !didInitializeStorageScope {
            activeStorageAccountKey = selfHostedStore.activeServer?.storageAccountKey ?? accountRegistry.activeAccountKey
            activeAuthAccountKey = auth.storageAccountKey
            didInitializeStorageScope = true
        }
        let currentAuthKey = auth.storageAccountKey
        if nextKey == activeStorageAccountKey {
            // 自建源保持激活期间若官方登录态变化，需同步基准认证键，防止稍后切回主站或外源时误判换号并覆写迷你播放器。
            activeAuthAccountKey = currentAuthKey
            player.updateMountedStorageScope(
            nextKey,
            officialAccountKey: currentAuthKey,
            persistenceStore: persistenceStore,
            checkpointStore: checkpointStore
        )
            return
        }
        let previousKey = activeStorageAccountKey
        let authAccountChanged = (currentAuthKey != activeAuthAccountKey)
        let preserveActivePlayback = !authAccountChanged && (player.currentTrack != nil || player.hasActiveDirectVideoSession)

        await player.prepareForStorageScopeSwitch(
            preservingActivePlayback: preserveActivePlayback,
            releasingTarget: .scope(nextKey)
        )
        defer { player.resumePersistenceAfterScopeSwitchIfNeeded() }
        if let previousKey {
            let previousSeconds = await persistenceStore.totalListeningSeconds()
            if let prevServer = selfHostedStore.servers.first(where: { $0.storageAccountKey == previousKey }) {
                selfHostedStore.updateListeningSeconds(previousSeconds, forServerID: prevServer.id)
            } else {
                let ownedPart = playlists.partition(for: .owned)
                let previousOwned = ownedPart.state == .loaded ? ownedPart.totalCount : nil
                accountRegistry.updateStats(
                    forAccountKey: previousKey,
                    listeningSeconds: previousSeconds,
                    ownedPlaylistCount: previousOwned
                )
            }
        }

        // 先关闭当前容器以归并 WAL 并释放句柄，避免随后认领迁移时冲突或被空库占位覆盖。
        await persistenceStore.switchContainer(nil, failureReason: nil)
        await checkpointStore.switchContainer(nil)
        if let nextKey, !selfHostedStore.isSelfHostedActive, !AccountStorageScope.hasFirstAccountClaimedLegacyStorage() {
            AccountStorageScope.claimLegacyOrGuestStorageForFirstAccountIfNeeded(toAccountKey: nextKey)
        }
        let storeURL = AccountStorageScope.playbackStoreURL(forAccountKey: nextKey)
        let nextBootstrap = PlaybackContainerBootstrap.make(url: storeURL)
        await persistenceStore.switchContainer(nextBootstrap.container, failureReason: nextBootstrap.failureDiagnostic)
        await checkpointStore.switchContainer(nextBootstrap.container)
        let maxRev = await persistenceStore.maxKnownSessionRevision()
        player.updateMountedStorageScope(
            nextKey,
            officialAccountKey: currentAuthKey,
            persistenceStore: persistenceStore,
            checkpointStore: checkpointStore,
            keepsSwitchSuspensionUntilSeed: true
        )
        if let coordinator = player.persistenceCoordinator {
            let syncGeneration = player.advancePersistenceGenerationForStorageSwitch()
            let actualGeneration = await coordinator.resetForAccountSwitch(
                initialSessionRevision: maxRev,
                minimumGeneration: syncGeneration
            )
            player.alignPersistenceGeneration(atLeast: actualGeneration)
            if preserveActivePlayback {
                player.seedPersistenceFromCurrentState()
            } else {
                _ = await coordinator.recoverActiveSessions(now: Date())
            }
        }

        // 切换账号与自建服务器隔离的单例存储；屏蔽规则全机共享，不随账号切换。
        SoundBookmarkStore.shared.switchDirectory(AccountStorageScope.bookmarksDirectory(forAccountKey: nextKey))
        WorkMetadataSnapshotStore.shared.switchDirectory(AccountStorageScope.workMetadataDirectory(forAccountKey: nextKey))
        FootprintsStore.shared.switchDirectory(AccountStorageScope.footprintsDirectory(forAccountKey: nextKey))
        SearchHistoryStore.shared.switchScope(nextKey)
        // 待命迷你播放器队列按当前官方账号（或访客）统一维护，使主站、外源与自建音源切换时持续保持同一播放条，仅在切换账号时切换待命队列。
        player.finishStorageScopeSwitch(
            toDirectory: AccountStorageScope.standbyDirectory(forAccountKey: currentAuthKey),
            preservingActivePlayback: preserveActivePlayback
        )

        activeStorageAccountKey = nextKey
        activeAuthAccountKey = currentAuthKey
        NotificationCenter.default.post(name: AccountStorageScope.didSwitchNotification, object: nil)
    }

    private func claimLegacyStorageIfNeeded(forKey accountKey: String?) async {
        guard let accountKey, !accountKey.isEmpty,
              !selfHostedStore.isSelfHostedActive,
              !accountKey.hasPrefix("selfhosted_"),
              !AccountStorageScope.hasFirstAccountClaimedLegacyStorage() else { return }
        let existingHasRecords = await persistenceStore.hasAnyRecords()
        if existingHasRecords {
            AccountStorageScope.markFirstAccountClaimedLegacyStorage()
            return
        }
        await persistenceStore.switchContainer(nil, failureReason: nil)
        await checkpointStore.switchContainer(nil)
        let didClaim = AccountStorageScope.claimLegacyOrGuestStorageForFirstAccountIfNeeded(
            toAccountKey: accountKey,
            existingTargetHasRecords: false
        )
        let storeURL = AccountStorageScope.playbackStoreURL(forAccountKey: accountKey)
        let nextBootstrap = PlaybackContainerBootstrap.make(url: storeURL)
        await persistenceStore.switchContainer(nextBootstrap.container, failureReason: nextBootstrap.failureDiagnostic)
        await checkpointStore.switchContainer(nextBootstrap.container)
        if didClaim {
            let maxRev = await persistenceStore.maxKnownSessionRevision()
            if let coordinator = player.persistenceCoordinator {
                let syncGeneration = player.advancePersistenceGenerationForStorageSwitch()
                let actualGeneration = await coordinator.resetForAccountSwitch(
                    initialSessionRevision: maxRev,
                    minimumGeneration: syncGeneration
                )
                player.alignPersistenceGeneration(atLeast: actualGeneration)
                _ = await coordinator.recoverActiveSessions(now: Date())
            }
            SoundBookmarkStore.shared.switchDirectory(AccountStorageScope.bookmarksDirectory(forAccountKey: accountKey))
            WorkMetadataSnapshotStore.shared.switchDirectory(AccountStorageScope.workMetadataDirectory(forAccountKey: accountKey))
            FootprintsStore.shared.switchDirectory(AccountStorageScope.footprintsDirectory(forAccountKey: accountKey))
            SearchHistoryStore.shared.switchScope(accountKey)
            player.finishAccountSwitchAndRestoreStandby(toDirectory: AccountStorageScope.standbyDirectory(forAccountKey: accountKey))
            NotificationCenter.default.post(name: AccountStorageScope.didSwitchNotification, object: nil)
        }
    }

    private func refreshAccountSummaryMetrics(forKey key: String?) async {
        guard let key, key == effectiveStorageAccountKey else { return }
        let seconds = await persistenceStore.totalListeningSeconds()
        guard key == effectiveStorageAccountKey else { return }
        if let activeServer = selfHostedStore.activeServer, key == activeServer.storageAccountKey {
            selfHostedStore.updateListeningSeconds(seconds, forServerID: activeServer.id)
            return
        }
        if auth.state == .authenticated,
           playlists.partition(for: .owned).state == .idle {
            await playlists.loadList(filter: .owned, page: 1, pageSize: 20)
        }
        guard key == auth.storageAccountKey, !selfHostedStore.isSelfHostedActive else { return }
        let ownedPart = playlists.partition(for: .owned)
        let count = ownedPart.state == .loaded ? ownedPart.totalCount : nil
        accountRegistry.updateStats(
            forAccountKey: key,
            listeningSeconds: seconds,
            ownedPlaylistCount: count
        )
    }

    private func preparePlaybackLyrics(for sourceKey: String) async {
        guard !Task.isCancelled, let track = player.currentTrack else { return }
        let request = SubtitlePlaybackRequest(track: track, library: subtitleLibrary)
        guard request.key == sourceKey else { return }
        lyricsPiPManager.beginSourceTransition(track: track, sourceKey: sourceKey)
        guard let source = request.source else {
            lyricsPiPManager.configure(document: nil, track: track, sourceKey: sourceKey)
            return
        }
        await lyricsStore.ensureLoaded(key: sourceKey, source: source)
        let currentRequest = SubtitlePlaybackRequest(track: player.currentTrack, library: subtitleLibrary)
        guard !Task.isCancelled, currentRequest.key == sourceKey else { return }
        let document = currentRequest.document(from: lyricsStore.state(for: sourceKey))
        lyricsPiPManager.configure(document: document, track: player.currentTrack, sourceKey: sourceKey)
    }
}

// MARK: - 预览宿主

/// 预览使用内存数据库和隔离的 UserDefaults suite，避免写入生产数据。
private struct PreviewHost: View {
    private let api: AsmrAPI
    private let auth: AuthSession
    private let library: UserLibraryService
    private let review: UserReviewService
    private let playlists: PlaylistService
    private let recommendation: RecommendationService
    private let playlistMembership: WorkPlaylistMembershipService
    private let resumeSettings: ResumePromptSettings
    private let checkpointStore: PlaybackCheckpointStore
    private let avatarStore: AvatarStore
    private let similarWorks: SimilarWorksService
    private let creatorWorks: CreatorWorksService
    private let relatedDisplay: RelatedWorksDisplaySettings
    private let persistenceStore: PlaybackPersistenceStore
    private let persistenceAllocator: PersistentRevisionAllocator
    private let externalSources: ExternalSourceRegistry
    private let externalSourceSettings: ExternalSourcesSettings
    private let blocklist: BlocklistStore
    private let previewDefaults: UserDefaults
    private let subtitleLibrary: SubtitleLibraryStore
    /// 预览专用的语言偏好：绑定隔离 defaults，避免写进生产设置。
    /// 必须存为属性，不能在 body 里构造，否则每次求值都会换一个新对象。
    private let previewLanguage: LanguagePreference
    init() {
        guard let defaults = UserDefaults(suiteName: "com.neiro.preview.root") else {
            preconditionFailure("Cannot create isolated preview defaults")
        }
        self.previewDefaults = defaults
        self.previewLanguage = LanguagePreference(defaults: defaults)
        self.subtitleLibrary = SubtitleLibraryStore(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("NeiroSubtitlePreview-\(UUID().uuidString)", isDirectory: true))
        self.blocklist = BlocklistStore(defaults: defaults)
        let api = AsmrAPI()
        self.api = api
        let auth = AuthSession(api: api)
        self.auth = auth
        let membership = WorkPlaylistMembershipService(api: api, auth: auth)
        self.playlistMembership = membership
        let library = UserLibraryService(api: api, auth: auth, membership: membership)
        self.library = library
        self.review = UserReviewService(api: api, auth: auth)
        self.playlists = PlaylistService(api: api, auth: auth, membership: membership)
        self.recommendation = RecommendationService(api: api, auth: auth)
        self.similarWorks = SimilarWorksService(api: api)
        self.creatorWorks = CreatorWorksService(api: api)
        self.relatedDisplay = RelatedWorksDisplaySettings()
        self.resumeSettings = ResumePromptSettings()
        self.avatarStore = AvatarStore(auth: auth)
        // 预览同样走版本化 schema + 迁移计划，避免预览与正式构建的容器形态分叉。
        let container = PlaybackContainerBootstrap.make(inMemory: true).container
        self.persistenceStore = PlaybackPersistenceStore(container: container)
        let checkpointStore = PlaybackCheckpointStore(container: container, writer: persistenceStore)
        AudioPlayerService.shared.checkpointStore = checkpointStore
        self.checkpointStore = checkpointStore
        let externalSettings = ExternalSourcesSettings(defaults: defaults)
        let externalRegistry = ExternalSourceRegistry(settings: externalSettings)
        for profile in AListInstanceProfile.all {
            externalRegistry.register(AListSourceProvider(profile: profile))
        }
        externalRegistry.register(HentaiAsmrSourceProvider())
        self.externalSourceSettings = externalSettings
        self.externalSources = externalRegistry
        let allocator = PersistentRevisionAllocator(suiteName: "preview.p4b0.revision")
        self.persistenceAllocator = allocator
        let coordinator = PlaybackPersistenceCoordinator(
            store: persistenceStore,
            checkpointStore: checkpointStore,
            revisionAllocator: allocator,
            initialSessionRevision: 0)
        AudioPlayerService.shared.persistenceCoordinator = coordinator
    }
    var body: some View {
        RootView(api: api, auth: auth, accountRegistry: AccountRegistryStore(fileURL: nil), library: library,
                 review: review, playlists: playlists,
                 recommendation: recommendation,
                 playlistMembership: playlistMembership,
                 resumeSettings: resumeSettings,
                 checkpointStore: checkpointStore,
                 avatarStore: avatarStore,
                 similarWorks: similarWorks,
                 creatorWorks: creatorWorks,
                 relatedDisplay: relatedDisplay,
                 persistenceStore: persistenceStore,
                 persistenceAllocator: persistenceAllocator,
                 externalSources: externalSources,
                 subtitleLibrary: subtitleLibrary,
                 blocklist: blocklist)
            .environment(externalSourceSettings)
            .environment(externalSources)
            .environment(AppearanceSettings.shared)
            .environment(previewLanguage)
            .environment(AccountRegistryStore(fileURL: nil))
            .defaultAppStorage(previewDefaults)
    }
}

#Preview {
    PreviewHost()
}
