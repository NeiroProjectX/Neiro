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

    /// 会话代次用于识别同账号重新登录，避免沿用上一会话的缓存。
    private var accountSyncKey: String {
        "\(auth.state)|\(auth.sessionRevision)"
    }
    @State private var lyricsPiPManager = LyricsPiPManager()
    @State private var lyricsStore = LyricsStore()
    @State private var requestedLyricsSourceKey: String?
    @State private var lyricsPreparationTask: Task<Void, Never>?
    private let player = AudioPlayerService.shared
    private let subtitleLogger = Logger(subsystem: "com.neiro.app", category: "SubtitleLibrary")
    /// 防止同一视图重复引导；跨视图重建以播放器已有的协调器为准。
    @State private var didBootstrapPersistence = false
    @State private var bootstrap = RootBootstrapTask()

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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(LanguagePreference.self) private var language

    var body: some View {
        // 读取 auth.state 建立依赖，使 onChange 能捕获 @Observable 属性变化。
        let _ = auth.state
        ZStack {
            NavigationStack(path: $path) {
                HomeView(api: api, path: $path)
                    .navigationDestination(for: RootRoute.self) { route in
                        switch route {
                        case .work(let work):
                            WorkDetailView(work: work, api: api, externalSources: externalSources)
                        }
                    }
            }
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
        .environment(\.playbackPersistenceStore, persistenceStore)
        .onAppear {
            miniPlayerOverlay.scenePhaseChanged(scenePhase)
            coordinator.reduceMotion = reduceMotion
            bootstrap.start { await bootstrapApplication() }
        }
        .onChange(of: player.currentTrack?.id) { _, trackID in
            guard trackID == nil else { return }
            lyricsPiPManager.tearDown()
            coordinator.resetAfterPlaybackStopped()
        }
        .onChange(of: reduceMotion) { _, newValue in coordinator.reduceMotion = newValue }
        .onChange(of: player.currentTrack?.subtitleContext, initial: true) { _, context in
            guard let context else { return }
            do {
                try subtitleLibrary.registerVerifiedWork(SubtitleWorkReference(
                    catalogueID: context.catalogueID, workID: context.workID,
                    sourceID: context.sourceID, title: player.currentTrack?.album ?? ""))
            } catch {
                // 存储层保留错误供字幕管理页显示，音频继续播放。
                subtitleLogger.error("字幕作品关联失败：\(error.localizedDescription)")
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
        .onChange(of: accountSyncKey) { _, _ in
            Task {
                await library.ensureSynced()
                await review.ensureSynced()
                await playlists.ensureSynced()
                await recommendation.ensureSynced()
                await playlistMembership.ensureSynced()
            }
            avatarStore.syncWithCurrentAccount()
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
                clipboardCoordinator.checkClipboard(api: api)
            }
        }
    }

    private func bootstrapApplication() async {
        // 从数据库最大 revision 续接；播放器上的实例防止 Root 重建时重复注入。
        if AudioPlayerService.shared.persistenceCoordinator == nil {
            let maxSessionRev = await persistenceStore.maxKnownSessionRevision()
            let coordinator = PlaybackPersistenceCoordinator(
                store: persistenceStore,
                checkpointStore: checkpointStore,
                revisionAllocator: persistenceAllocator,
                initialSessionRevision: maxSessionRev)
            AudioPlayerService.shared.persistenceCoordinator = coordinator
            didBootstrapPersistence = true
            _ = await coordinator.recoverActiveSessions(now: Date())
            AudioPlayerService.shared.seedPersistenceFromCurrentState()
        } else if !didBootstrapPersistence {
            didBootstrapPersistence = true
        }
        // 等待数据库期间若用户已登录或退出，不再发起隐式恢复。
        if auth.sessionRevision == 0 { await auth.restoreSession() }
        await library.ensureSynced()
        await review.ensureSynced()
        await playlists.ensureSynced()
        await recommendation.ensureSynced()
        await playlistMembership.ensureSynced()
        avatarStore.syncWithCurrentAccount()
        if player.queue.count <= 1, player.currentTrack != nil {
            await player.hydrateQueueUsingTrackSelectionPolicy(api: api)
        }
    }

    private func preparePlaybackLyrics(for sourceKey: String) async {
        guard !Task.isCancelled, let track = player.currentTrack else { return }
        let request = SubtitlePlaybackRequest(track: track, library: subtitleLibrary)
        guard request.key == sourceKey else { return }
        lyricsPiPManager.beginSourceTransition(track: track)
        guard let source = request.source else {
            lyricsPiPManager.configure(document: nil, track: track)
            return
        }
        await lyricsStore.ensureLoaded(key: sourceKey, source: source)
        let currentRequest = SubtitlePlaybackRequest(track: player.currentTrack, library: subtitleLibrary)
        guard !Task.isCancelled, currentRequest.key == sourceKey else { return }
        let document = currentRequest.document(from: lyricsStore.state(for: sourceKey))
        lyricsPiPManager.configure(document: document, track: player.currentTrack)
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
        RootView(api: api, auth: auth, library: library,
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
            .environment(previewLanguage)
            .defaultAppStorage(previewDefaults)
    }
}

#Preview {
    PreviewHost()
}
