import SwiftUI
import SwiftData
import UIKit

#if !NEIRO_INTERACTION_HARNESS
/// 接收系统后台 URLSession 唤醒事件，确保杀进程或挂起期间的离线下载完成回调直达无头运行时。
final class NeiroAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        InterfaceOrientationController.shared.supportedInterfaceOrientations
    }

    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == BackgroundAudioDownloadManager.sessionIdentifier else {
            completionHandler()
            return
        }
        AppAudioCacheRuntime.shared.backgroundDownloadManager.handleBackgroundEvents(
            completionHandler: completionHandler
        )
    }
}

/// 装配应用服务，并为各窗口注入依赖与外观、隐私策略。
@main
struct NeiroApp: App {
    @UIApplicationDelegateAdaptor(NeiroAppDelegate.self) private var appDelegate
    @State private var appearance = AppearanceSettings.shared
    @State private var languagePreference = LanguagePreference.shared
    @State private var apiClient: APIClient
    @State private var api: AsmrAPI
    @State private var keychain: KeychainStore
    @State private var accountRegistry: AccountRegistryStore
    @State private var auth: AuthSession
    @State private var library: UserLibraryService
    @State private var review: UserReviewService
    @State private var playlistMembership: WorkPlaylistMembershipService
    @State private var resumeSettings: ResumePromptSettings
    @State private var playlists: PlaylistService
    @State private var recommendation: RecommendationService
    @State private var similarWorks: SimilarWorksService
    @State private var creatorWorks: CreatorWorksService
    @State private var relatedDisplay: RelatedWorksDisplaySettings
    @State private var checkpointStore: PlaybackCheckpointStore
    @State private var avatarStore: AvatarStore
    @State private var persistence: PlaybackPersistenceStore
    @State private var persistenceAllocator: PersistentRevisionAllocator
    @State private var endpointSettings: EndpointSettingsStore
    @State private var audioCacheSettings: AudioCacheSettings
    @State private var audioCacheMaintenance: AudioCacheMaintenance
    @State private var audioCacheClearing: AudioCacheClearing
    @State private var audioDiskCache: AudioDiskCache
    @State private var prefetchCoordinator: AudioPrefetchCoordinator
    @State private var cacheProgressStore = AudioCacheProgressStore.shared
    @State private var externalSourceSettings: ExternalSourcesSettings
    @State private var externalSources: ExternalSourceRegistry
    @State private var noticeStore = FirstLaunchNoticeStore.shared
    @State private var showLaunchSplash: Bool
    @State private var didTriggerAppLaunchMaintenance = false

    init() {
        _ = LanguagePreference.shared
        TemporaryStorageCleaner.markApplicationStarted()
        let cacheRuntime = AppAudioCacheRuntime.shared
        let routingPolicy = cacheRuntime.routingPolicy
        SelfHostedServerStore.shared.attachRoutingPolicy(routingPolicy)
        let endpointStore = EndpointSettingsStore(policy: routingPolicy)
        let client = APIClient(policy: routingPolicy, prepareRouting: { [endpointStore] in
            // 异步触发端点探测，不阻塞冷启动首个网络请求。
            await endpointStore.startRoutingMeasurementIfNeeded()
        })
        let asmrAPI = AsmrAPI(client: client)
        let keychain = KeychainStore()
        let registry = AccountRegistryStore()
        let activeSelfHostedKey = SelfHostedServerStore.shared.activeServer?.storageAccountKey
        if activeSelfHostedKey == nil,
           registry.activeAccountKey == nil,
           !keychain.hasLegacyToken(),
           !AccountStorageScope.isLegacyStorageMigrated() {
            AccountStorageScope.migrateLegacyStorageIfNeeded(toAccountKey: nil)
        }
        let initialScopeKey = activeSelfHostedKey ?? registry.activeAccountKey
        let authSession = AuthSession(api: asmrAPI, keychain: keychain, registry: registry)
        // 初始化失败时保留诊断信息并禁用持久化，但不阻断启动或删除既有数据库。
        let storeURL = AccountStorageScope.playbackStoreURL(forAccountKey: initialScopeKey)
        let bootstrap = PlaybackContainerBootstrap.make(url: storeURL)
        let container = bootstrap.container
        let persistenceStore = PlaybackPersistenceStore(container: container)
        persistenceStore.reportContainerFailure(bootstrap.failureDiagnostic)
        let checkpoint = PlaybackCheckpointStore(container: container, writer: persistenceStore)
        SoundBookmarkStore.shared.switchDirectory(AccountStorageScope.bookmarksDirectory(forAccountKey: initialScopeKey))
        WorkMetadataSnapshotStore.shared.switchDirectory(AccountStorageScope.workMetadataDirectory(forAccountKey: initialScopeKey))
        FootprintsStore.shared.switchDirectory(AccountStorageScope.footprintsDirectory(forAccountKey: initialScopeKey))
        SearchHistoryStore.shared.switchScope(initialScopeKey)
        let avatarStore = AvatarStore(auth: authSession)
        let membershipService = WorkPlaylistMembershipService(api: asmrAPI, auth: authSession)
        let library = UserLibraryService(api: asmrAPI, auth: authSession, membership: membershipService)
        _apiClient = State(initialValue: client)
        _api = State(initialValue: asmrAPI)
        _keychain = State(initialValue: keychain)
        _accountRegistry = State(initialValue: registry)
        _auth = State(initialValue: authSession)
        _library = State(initialValue: library)
        _review = State(initialValue: UserReviewService(api: asmrAPI, auth: authSession))
        _playlists = State(initialValue: PlaylistService(api: asmrAPI, auth: authSession, membership: membershipService))
        _recommendation = State(initialValue: RecommendationService(api: asmrAPI, auth: authSession))
        _similarWorks = State(initialValue: SimilarWorksService(api: asmrAPI))
        _creatorWorks = State(initialValue: CreatorWorksService(api: asmrAPI))
        _relatedDisplay = State(initialValue: RelatedWorksDisplaySettings())
        _playlistMembership = State(initialValue: membershipService)
        _resumeSettings = State(initialValue: ResumePromptSettings())
        _checkpointStore = State(initialValue: checkpoint)
        _avatarStore = State(initialValue: avatarStore)
        _persistence = State(initialValue: persistenceStore)
        // 同步初始化无法等待数据库最大 revision；RootView 完成播种后才创建持久化协调器。
        let allocator = PersistentRevisionAllocator(suiteName: "neiro.p4b0.revision")
        _persistenceAllocator = State(initialValue: allocator)
        _endpointSettings = State(initialValue: endpointStore)
        let audioStack = cacheRuntime.stack
        AudioPlayerService.shared.configureAudioCache(
            store: audioStack.storeAdapter,
            resolver: audioStack.resolver,
            maintenance: audioStack.maintenance)
        _audioCacheSettings = State(initialValue: audioStack.settings)
        _audioCacheMaintenance = State(initialValue: audioStack.maintenance)
        _audioCacheClearing = State(initialValue: audioStack.clearingAdapter)
        let prefetchCoordinator = cacheRuntime.prefetchCoordinator
        _audioDiskCache = State(initialValue: audioStack.diskCache)
        _prefetchCoordinator = State(initialValue: prefetchCoordinator)
        // 外源网站默认开启且默认挂载在设置半屏，注册表内的 provider 只在总开关打开时对外可用。
        let sourceSettings = ExternalSourcesSettings.shared
        let sourceRegistry = ExternalSourceRegistry(settings: sourceSettings)
        for profile in AListInstanceProfile.all {
            sourceRegistry.register(AListSourceProvider(profile: profile))
        }
        sourceRegistry.register(JasmrSourceProvider())
        sourceRegistry.register(AsmrHentaiSourceProvider())
        sourceRegistry.register(Asmr18FansSourceProvider())
        sourceRegistry.register(HentaiAsmrSourceProvider())
        sourceRegistry.register(JapaneseAsmrSourceProvider())
        AudioPlayerService.shared.configureExternalMediaResolver { reference in
            try await sourceRegistry.resolveMedia(for: reference)
        }
        _externalSourceSettings = State(initialValue: sourceSettings)
        _externalSources = State(initialValue: sourceRegistry)
        // 启动时仅配置 playback 类别以兼容静音开关，不提前激活音频会话。
        AudioPlayerService.shared.setupAudioSession()
        AudioPlayerService.shared.checkpointStore = checkpoint
        // 仅已确认首次须知且开启启动动画时在本次冷启动呈现开屏，避免后台切回重复触发。
        _showLaunchSplash = State(
            initialValue: FirstLaunchNoticeStore.shared.hasAccepted
                && InteractionPreferences.isLaunchSplashEnabled()
        )
        // 迷你播放器待命队列随主站用户作用域（或访客）互通，跨自建源与主站/外源浏览时保持连续不跳转旧轨。
        AudioPlayerService.shared.configureInitialStandbyDirectory(
            AccountStorageScope.standbyDirectory(forAccountKey: registry.activeAccountKey)
        )
    }

    var body: some Scene {
        WindowGroup {
            FirstLaunchNoticeGateView(store: noticeStore) {
                ZStack {
                    RootView(api: api, auth: auth, accountRegistry: accountRegistry, library: library, review: review,
                             playlists: playlists, recommendation: recommendation,
                             playlistMembership: playlistMembership,
                             resumeSettings: resumeSettings,
                             checkpointStore: checkpointStore,
                             avatarStore: avatarStore,
                             similarWorks: similarWorks,
                             creatorWorks: creatorWorks,
                             relatedDisplay: relatedDisplay,
                             persistenceStore: persistence,
                             persistenceAllocator: persistenceAllocator,
                             externalSources: externalSources)

                    if showLaunchSplash {
                        LaunchSplashView {
                            showLaunchSplash = false
                        }
                        .zIndex(500)
                    }
                }
                .environment(\.isLaunchSplashActive, showLaunchSplash)
            }
            .environment(\.asmrAPI, api)
            .environment(\.checkpointStore, checkpointStore)
            .environment(accountRegistry)
            .environment(endpointSettings)
            .environment(appearance)
            .environment(languagePreference)
            .environment(\.locale, languagePreference.resolvedLocale)
            .environment(externalSourceSettings)
            .environment(externalSources)
            .modifier(AppAppearanceModifier(appearance: appearance))
            .modifier(AppPrivacyModifier())
            .environment(audioCacheSettings)
            .environment(\.audioCacheClearing, audioCacheClearing)
            .environment(\.audioCacheMaintenance, audioCacheMaintenance)
            .environment(\.audioPrefetchCoordinator, prefetchCoordinator)
            .environment(\.audioDiskCache, audioDiskCache)
            .environment(\.audioCacheProgressStore, cacheProgressStore)
            .scrollIndicators(.hidden)
            // 仅在用户确认首次使用须知后启动网络路由探测与磁盘维护，避免同意前产生主动网络请求。
            .task(id: noticeStore.hasAccepted) {
                guard noticeStore.hasAccepted else { return }
                await endpointSettings.refreshForRoutingIfNeeded()
                guard !didTriggerAppLaunchMaintenance else { return }
                didTriggerAppLaunchMaintenance = true
                audioCacheMaintenance.trigger(.appLaunch)
            }
        }
    }
}
#endif

// MARK: - AsmrAPI 环境键

private struct AsmrAPIKey: EnvironmentKey {
    static let defaultValue: AsmrAPI? = nil
}

extension EnvironmentValues {
    var asmrAPI: AsmrAPI? {
        get { self[AsmrAPIKey.self] }
        set { self[AsmrAPIKey.self] = newValue }
    }
}
