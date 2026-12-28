import SwiftUI

/// 左缘手势首次越过死区后锁定的方向归属。
enum PlayerEdgeDragOwner: Equatable {
    case idle
    case horizontalActive
    case verticalActive
    case blocked
}

/// 仲裁左缘水平与纵向拖动；已确定的归属保持到本次手势结束。
enum PlayerEdgeDragDirectionLock {
    static func resolve(owner: PlayerEdgeDragOwner,
                        translationWidth: CGFloat,
                        translationHeight: CGFloat,
                        horizontalDeadZone: CGFloat = 10,
                        verticalDeadZone: CGFloat = PlayerVerticalDragMetrics.deadZone)
        -> PlayerEdgeDragOwner {
        guard owner == .idle else { return owner }
        let width = abs(translationWidth)
        let height = abs(translationHeight)

        if width > height {
            guard width >= horizontalDeadZone else { return .idle }
            return translationWidth > 0 ? .horizontalActive : .blocked
        }
        if height > width {
            guard height >= verticalDeadZone else { return .idle }
            return translationHeight > 0 ? .verticalActive : .blocked
        }
        guard width >= horizontalDeadZone || height >= verticalDeadZone else { return .idle }
        return .blocked
    }
}

/// 为悬浮歌词选取已加载的非空同步字幕；须同时具备当前曲目与字幕来源。
enum FloatingLyricsStartupPolicy {
    static func resolvedDocument(state: LyricsStore.State, hasTrack: Bool, hasSource: Bool) -> SubtitleDocument? {
        guard hasTrack, hasSource else { return nil }
        guard case .loaded(let doc) = state, doc.isSynchronized, !doc.entries.isEmpty else { return nil }
        return doc
    }
}

/// 当关闭行内字幕或当前音轨无可用同步字幕时，将标题/社团/声优与右侧切页入口平滑下沉以收拢空档。
enum PlayerTrackInfoLayoutPolicy {
    static let compactTitleDropOffset: CGFloat = 22
    static let compactChevronDropOffset: CGFloat = 12

    static func reservesInlineSubtitleSpace(
        showInlineSubtitle: Bool,
        request: SubtitlePlaybackRequest,
        state: LyricsStore.State
    ) -> Bool {
        guard showInlineSubtitle, request.source != nil else { return false }
        switch state {
        case .loaded:
            guard let doc = request.document(from: state) else { return false }
            return doc.isSynchronized && !doc.entries.isEmpty
        case .loading, .idle:
            // 字幕来源存在且尚未加载完成时暂留占位，避免切曲后先下沉再回弹。
            return true
        case .failed:
            return false
        }
    }
}

/// 统一记录播放器子呈现，决定停止播放后能否释放宿主。
struct PlayerChildPresentations {
    var queue = false
    var sleepTimer = false
    var audioEffects = false
    var subtitles = false
    var audioChapters: SourceAudioChaptersRequest?
    var workDetail: PlayerDetailRequest?
    var shareURL: URL?
    var menuPanel = false
    var posterExport = false
    var videoCoverTrack: AudioTrack? = nil
    var isPresented: Bool {
        queue || sleepTimer || audioEffects || subtitles || audioChapters != nil || workDetail != nil || shareURL != nil || menuPanel || posterExport || videoCoverTrack != nil
    }
}

/// 播放器详情请求绑定会话作品与来源，异步结果只有仍属于当前作品时才能登记。
struct PlayerWorkRequest: Hashable {
    let workID: Int
    let sourceMount: SourceMountIdentity?
    let isExternalSource: Bool
    let isLocalSource: Bool
    let isSelfHostedSource: Bool
    let selfHostedServerID: UUID?
    let originSelfHostedURLString: String?
    let retryRevision: UInt64

    init?(track: AudioTrack?, retryRevision: UInt64 = 0) {
        guard let track, let workID = track.workId else { return nil }
        self.workID = workID
        self.sourceMount = track.sourceMount
        self.isExternalSource = track.mediaRoute.isExternal || track.sourceMount != nil
        self.isLocalSource = track.mediaRoute.isLocal
        self.isSelfHostedSource = track.mediaRoute.isSelfHosted
        self.selfHostedServerID = track.selfHostedServerID
        if track.mediaRoute.isSelfHosted {
            self.originSelfHostedURLString = track.streamUrl ?? track.artworkUrl
        } else {
            self.originSelfHostedURLString = nil
        }
        self.retryRevision = retryRevision
    }

    @MainActor
    func resolvedOriginRoute() -> APIOriginRoute? {
        guard !isExternalSource, !isLocalSource else { return nil }
        if isSelfHostedSource {
            if let selfHostedServerID {
                return SelfHostedServerStore.shared.routeOverride(forServerID: selfHostedServerID).map { .selfHosted($0) }
            }
            let url = originSelfHostedURLString.flatMap(URL.init(string:))
            if let override = SelfHostedServerStore.shared.routeOverride(forURL: url)
                ?? SelfHostedServerStore.shared.currentRouteOverride {
                return .selfHosted(override)
            }
            return nil
        }
        return .official
    }

    func matches(_ work: Work) -> Bool {
        guard work.id == workID else { return false }
        if isLocalSource {
            return work.isLocalImported
        }
        if isExternalSource {
            guard let sourceMount else { return false }
            return work.sourceMount?.identityKey == sourceMount.identityKey
        }
        return work.sourceMount == nil && !work.isLocalImported
    }

    @MainActor
    func load(api: AsmrAPI?, externalSources: ExternalSourceRegistry,
              isCurrent: () -> Bool) async throws -> Work {
        try Task.checkCancellation()
        if isLocalSource {
            guard let localRecord = LocalAudioLibraryStore.shared.record(forWorkID: workID) else {
                throw CocoaError(.fileNoSuchFile)
            }
            let localWork = localRecord.toWork()
            guard isCurrent() else { throw CancellationError() }
            return localWork
        }
        if isExternalSource {
            guard let sourceMount,
                  let provider = externalSources.provider(for: sourceMount) else {
                throw ExternalSourceError.providerUnavailable
            }
            let loaded = try await provider.fetchWork(
                ref: SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: sourceMount.rawWorkKey)
            )
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            guard externalSources.provider(for: sourceMount)?.descriptor == provider.descriptor else {
                throw ExternalSourceError.providerUnavailable
            }
            guard let stamped = externalSources.stampLocalID(loaded, mount: sourceMount),
                  stamped.id == workID else {
                throw ExternalSourceError.identityAllocationFailed
            }
            return stamped
        }
        guard let api else { throw URLError(.resourceUnavailable) }
        let originRoute = resolvedOriginRoute()
        let loaded = try await api.getWork(id: workID, originRoute: originRoute)
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        guard matches(loaded) else { throw URLError(.cannotParseResponse) }
        return loaded
    }
}

/// 外源优先展示已解析的社团与声优，缺失时回退来源网站名；主源显示社团和声优。
enum PlayerTrackSubtitle {
    static func text(for track: AudioTrack, work: Work?) -> String? {
        if let mount = track.sourceMount {
            if let work, PlayerWorkRequest(track: track)?.matches(work) == true,
               let formatted = format(
                   circle: work.resolvedExternalCircleName ?? "",
                   voiceActors: work.resolvedExternalVoiceActors
               ) {
                return formatted
            }
            if track.validatedSourceTrackRef != nil {
                let artist = track.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let trackVaNames = AudioTrack.normalizedVoiceActorNames(track.voiceActors)
                if let formatted = format(circle: artist, voiceActors: trackVaNames) {
                    return formatted
                }
            }
            return ExternalSourceID.displayName(for: "\(mount.providerID)|\(mount.instanceID)")
        }
        if let work, PlayerWorkRequest(track: track)?.matches(work) == true {
            let circle = work.circleTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let uniqueVaNames = AudioTrack.normalizedVoiceActorNames(work.vas?.map(\.name))
            if let formatted = format(circle: circle, voiceActors: uniqueVaNames) {
                return formatted
            }
        }
        // 详情尚未到达或不可用时，使用音轨自带的社团与声优，首帧即可完整展示。
        let artist = track.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trackVaNames = AudioTrack.normalizedVoiceActorNames(track.voiceActors)
        return format(circle: artist, voiceActors: trackVaNames)
    }

    private static func format(circle: String, voiceActors: [String]) -> String? {
        let circlePart: String? = circle.isEmpty ? nil : circle
        let vasPart: String? = voiceActors.isEmpty ? nil : voiceActors.joined(separator: "·")
        switch (circlePart, vasPart) {
        case let (c?, v?): return "\(c) ｜ \(v)"
        case (let c?, nil): return c
        case (nil, let v?): return v
        case (nil, nil): return nil
        }
    }
}

/// 在固定全屏画布上展示播放控件、歌词和曲目详情，内部布局不随卡片转场进度缩放。
struct FullScreenPlayerView: View {
    private let player = AudioPlayerService.shared
    @Environment(PlayerPresentationCoordinator.self) private var coordinator
    @Environment(\.asmrAPI) private var api
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var backgroundImageLoader = ImageLoader()
    @State private var detailArtworkSource = PlayerDetailArtworkEndpoint()
    /// 子层真正退出后才释放宿主，不能只依据呈现绑定已清空。
    @State private var children = PlayerChildPresentations()
    @State private var currentWork: Work?
    @State private var workLoadFailure: (request: PlayerWorkRequest, message: String)?
    @State private var workLoadRetryRevision: UInt64 = 0
    @State private var isLoadingCurrentWork = false
    /// 缓存当前副标题（社团 ｜ 声优），用于重载期间展示。
    @State private var stickySubtitle: String?
    @State private var subtitleTrackID: String?
    @State private var artworkPalette: ArtworkPaletteSnapshot?
    @State private var edgeState: PlayerEdgeDragOwner = .idle
    @GestureState private var edgeGestureActive = false
    @State private var gestureGeneration: UInt64 = 0
    @State private var edgeHorizontalVelocityTracker = PlayerDragVelocityTracker()
    @State private var edgeVerticalVelocityTracker = PlayerDragVelocityTracker()

    /// 大封面已解码的 UIImage 实例，供迷你头栏复用以避免重复解码。
    @State private var heroArtworkImage: UIImage?

    @State private var abLoopUIState: ABLoopUIState = .idle
    /// 选择模式中记录的待定端点（归一化 0...1）。selectingSecond 时保存第一个点。
    @State private var abLoopPendingFirst: Double?
    /// 当前激活区间（归一化 0...1，已排序 start<=end）。nil 表示未激活。
    @State private var abLoopSliceRatio: (start: Double, end: Double)?
    @State private var activeToast: PlayerToastItem?
    @State private var toastTask: Task<Void, Never>?
    @State private var pendingSharePosterURL: URL? = nil
    @State private var pendingMenuSheetAction: PendingMenuSheetAction?

    private enum PendingMenuSheetAction {
        case workDetail
        case viewDirectory
        case audioChapters(SourceAudioChaptersRequest)
        case share(URL)
        case subtitles
        case posterExport
    }

    /// 左边缘右滑死区：未超阈值前不写 horizontalProgress，避免采样噪声。
    private static let edgeActivationThreshold: CGFloat = 10

    @Environment(LyricsStore.self) private var lyricsStore
    @Environment(SubtitleLibraryStore.self) private var subtitleLibrary

    @Environment(LyricsPiPManager.self) private var lyricsPiPManager
    @Environment(ExternalSourceRegistry.self) private var externalSources

    @AppStorage(PlayerPreferencesKeys.pagingEnabled) private var playerPagingEnabled = true
    @AppStorage(PlayerPreferencesKeys.pageOrder) private var playerPageOrder = ""
    @AppStorage(PlayerPreferencesKeys.disabledPages) private var playerDisabledPages = ""
    @AppStorage(PlayerPreferencesKeys.seekStepSeconds) private var storedSeekStepSeconds = 15
    @AppStorage("neiro.player.showInlineSubtitle") private var showInlineSubtitle = false
    @AppStorage(PlayerPreferencesKeys.systemVolumeEnabled) private var systemVolumeEnabled = false
    @AppStorage(InteractionPreferencesKeys.playerArtworkZoomEnabled) private var playerArtworkZoomEnabled = true
    @State private var holdsIdleSurface = false
    @State private var isScrubbingTimeline = false
    @State private var scrubbingPreviewRatio: Double?
    @State private var systemVolumeBridge = SystemVolumeBridge.shared
    @State private var videoSwitchSeekSeconds: Double = 0

    private var activePlayerPages: [PlayerPageDescriptor] {
        PlayerPagePreferences.activeDescriptors(
            orderString: playerPageOrder,
            disabledString: playerDisabledPages,
            isPagingEnabled: playerPagingEnabled
        )
    }

    /// 内部画布尚需预留的安全区；宿主已扣除的部分传零。
    let topSafeArea: CGFloat
    let bottomSafeArea: CGFloat
    let verticalDismissDistance: CGFloat
    var onChildPresentationChange: ((Bool) -> Void)? = nil
    var onJewelPaletteChange: ((JewelFlowPalette?) -> Void)? = nil

    private var playerPrimary: Color { NeiroTheme.mediaPrimary }
    private var playerSecondary: Color { NeiroTheme.mediaSecondary }
    private var playerAccent: Color { NeiroTheme.mediaPrimary }
    private var playerControlTint: Color { NeiroTheme.mediaSecondary }

    private var artworkPaletteRequest: ArtworkPaletteRequestID {
        let fallbackKey: String = {
            guard coverURL == nil else { return "" }
            if player.currentTrack?.mediaRoute.isLocal == true { return "local" }
            return player.currentTrack?.sourceMount?.identityKey ?? ""
        }()
        return ArtworkPaletteRequestID(
            request: artworkRequest,
            loadedRequest: backgroundImageLoader.imageRequest,
            image: backgroundImageLoader.image,
            fallbackKey: fallbackKey
        )
    }

    private var currentArtworkImage: UIImage? {
        if coverURL != nil,
           backgroundImageLoader.imageRequest == artworkRequest,
           let loaded = backgroundImageLoader.image {
            return loaded
        }
        return player.currentTrack.flatMap { ExternalFallbackArtwork.image(for: $0) }
    }

    private var currentArtworkPalette: ArtworkPalette? {
        guard artworkPalette?.request == artworkPaletteRequest else { return nil }
        return artworkPalette?.colors
    }

    private var childPresented: Bool {
        children.isPresented
    }

    var body: some View {
        attachStateObservers(attachSheets(playerCanvas))
    }

    private var playerCanvas: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let top = topSafeArea
            let bottom = max(bottomSafeArea, 0)
            let pageSize = CGSize(width: size.width, height: max(0, size.height - top - bottom))
            let metrics = PlayerLayoutMetrics(
                contentHeight: pageSize.height,
                width: max(0, size.width - 32),
                bottom: bottom
            )

            ZStack(alignment: .top) {
                PlayerErrorToastWatcher(player: player) { message in
                    showToast(message, icon: "exclamationmark.triangle")
                }

                ArtworkBackground(
                    image: currentArtworkImage,
                    palette: currentArtworkPalette,
                    isAnimating: player.isPlaying && !reduceMotion && scenePhase == .active && coordinator.phase == .expanded
                )
                    .ignoresSafeArea()

                if systemVolumeEnabled {
                    SystemVolumeHiddenHost()
                        .frame(width: 1, height: 1)
                        .opacity(0.001)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }

                PlayerPagingContainer(
                    pageSize: pageSize,
                    pages: activePlayerPages,
                    isInteractionEnabled: coordinator.activeSurface == .player && !childPresented,
                    verticalDismissDistance: verticalDismissDistance
                ) {
                    playerPageMain(metrics: metrics, pageSize: pageSize)
                } pageContent: { descriptor in
                    featurePageView(for: descriptor, metrics: metrics)
                }
                .frame(width: pageSize.width, height: pageSize.height, alignment: .top)
                .padding(.top, top)
                .allowsHitTesting(coordinator.activeSurface == .player)
                .accessibilityHidden(coordinator.activeSurface != .player)

                if coordinator.isLyricsPresented && hasLyricsSource {
                    ExpandedLyricsView(
                        surfaceColor: currentArtworkPalette.map { Color($0.lyricsSurface) }
                            ?? Color(red: 0.16, green: 0.16, blue: 0.17),
                        topSafeArea: topSafeArea,
                        bottomSafeArea: bottomSafeArea,
                        title: currentTitle,
                        subtitle: currentSubtitle,
                        store: lyricsStore,
                        request: subtitleRequest,
                        onManage: { children.subtitles = true }
                    )
                    .offset(y: coordinator.lyricsPresentationProgress * size.height)
                    .allowsHitTesting(coordinator.isLyricsActive)
                    .accessibilityHidden(!coordinator.isLyricsActive)
                    .zIndex(10)
                }
            }
            .overlay(alignment: .leading) {
                // 左缘 24pt 的右滑收起常驻挂载，收起过渡期仅关闭命中而不做结构移除以免松手帧卡顿。
                if !coordinator.isLyricsPresented,
                   coordinator.currentPageIndex == 0, coordinator.pagingProgress == 0 {
                    leftEdgePan(screenWidth: size.width,
                                topInset: top, headerH: metrics.headerHeight)
                        .allowsHitTesting(coordinator.phase == .expanded)
                }
            }
            .overlay(alignment: .top) {
                if let toast = activeToast {
                    HStack(spacing: 8) {
                        if let iconName = toast.iconName {
                            Image(systemName: iconName)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(NeiroTheme.accentCrimson)
                        }
                        Text(toast.message)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(NeiroTheme.textPrimary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(
                        NeiroTheme.surface,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
                    )
                    .shadow(color: Color.black.opacity(0.35), radius: 10, x: 0, y: 4)
                    .padding(.top, top + 8)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    .zIndex(100)
                }
            }
            .frame(width: size.width, height: size.height)
            // 播放器卡片内部统一采用深调宝石流光呈现，避免污染外部 .sheet 模态外观。
            .environment(\.colorScheme, .dark)
        }
    }

    private func attachSheets<Content: View>(_ content: Content) -> some View {
        content
            .sheet(isPresented: $children.menuPanel, onDismiss: handleMenuPanelDismiss) {
                menuPanelSheetContent
            }
            .sheet(isPresented: $children.posterExport, onDismiss: {
                childDidDismiss()
                if let url = pendingSharePosterURL {
                    pendingSharePosterURL = nil
                    ShareSheetPresenter.present(url: url)
                }
            }) {
                if let work = currentWork {
                    WorkPolaroidExportSheet(work: work, subtitle: currentSubtitle, preloadedImage: currentArtworkImage) { url in
                        pendingSharePosterURL = url
                        children.posterExport = false
                    }
                }
            }
            .sheet(isPresented: $children.queue, onDismiss: childDidDismiss) {
                QueueView().presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $children.sleepTimer, onDismiss: childDidDismiss) {
                SleepTimerView()
                    .presentationBackground(NeiroTheme.background)
            }
            .sheet(isPresented: $children.audioEffects, onDismiss: childDidDismiss) {
                AudioEffectsView()
                    .presentationBackground(NeiroTheme.background)
            }
            .sheet(item: $children.audioChapters, onDismiss: childDidDismiss) { request in
                SourceAudioChaptersSheet(request: request)
                    .neiroSheetSurface()
                    .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $children.subtitles, onDismiss: childDidDismiss) {
                SubtitleSelectionView(onShowLyrics: {
                    guard hasLyrics else { return }
                    children.subtitles = false
                    coordinator.openLyrics()
                })
                .presentationBackground(NeiroTheme.background)
                .presentationDetents([.medium, .large])
            }
            .background {
                NeiroAudioToVideoPresentationBridge(
                    track: $children.videoCoverTrack,
                    initialSeekSeconds: videoSwitchSeekSeconds,
                    onSwitchBackToAudioOnly: { time in
                        player.seek(to: time)
                        player.play()
                    },
                    onDismiss: childDidDismiss
                )
            }
            .sheet(isPresented: Binding(
                get: { children.shareURL != nil },
                set: { if !$0 { children.shareURL = nil } }
            ), onDismiss: childDidDismiss) {
                if let url = children.shareURL { NeiroLinkShareSheet(url: url).tint(.blue) }
            }
            .background {
                if let api {
                    PlayerWorkDetailPresenter(request: $children.workDetail, api: api,
                                              externalSources: externalSources, onDismiss: childDidDismiss)
                }
            }
    }

    private func attachStateObservers<Content: View>(_ content: Content) -> some View {
        content
            .onAppear {
                seedCurrentWorkFromCacheIfNeeded()
                syncScreenIdleTimer(active: coordinator.phase == .expanded)
                if systemVolumeEnabled {
                    systemVolumeBridge.startObserving()
                }
                player.setSystemVolumeEnabled(systemVolumeEnabled)
            }
            .onChange(of: systemVolumeEnabled) { _, enabled in
                if enabled {
                    systemVolumeBridge.startObserving()
                }
                player.setSystemVolumeEnabled(enabled)
            }
            .task(id: currentWorkRequest) {
                await loadCurrentWork()
                // 记录当前副标题用于重载时兜底。
                rememberSubtitle()
            }
            .task(id: artworkRequest) {
                // 切换封面时重置实例缓存。
                heroArtworkImage = nil
                // 头栏槽位 48pt，以 ~144px 满足 @3x 显示需求。
                backgroundImageLoader.load(coverURL, targetPointSize: CGSize(width: 144, height: 144),
                                           sourceContext: currentImageContext)
            }
            .task(id: artworkPaletteRequest) {
                await extractArtworkColor()
            }
            .onDisappear { backgroundImageLoader.cancel() }
            // 字幕消失会移除歌词视图，须同步收束协调器状态，避免停留在空歌词层。
            .onChange(of: hasLyricsSource) { hadLyrics, nowHasLyrics in
                if hadLyrics, !nowHasLyrics, coordinator.isLyricsPresented {
                    coordinator.safeCollapseLyricsToExpanded()
                }
            }
            .onChange(of: coordinator.phase) { _, phase in
                syncScreenIdleTimer(active: phase == .expanded)
                if phase != .expanded {
                    if edgeState != .idle {
                        resetGestureOwners(restoreGeometry: phase == .mini)
                    }
                } else {
                    if player.abLoopActive {
                        syncABLoopUIWithService()
                    }
                    // 待机或后台期间若上次详情拉取失败，展开播放器时主动补发一次拉取，避免首次双击无响应。
                    if resolvedCurrentWork == nil, currentWorkError != nil, !isLoadingCurrentWork {
                        workLoadRetryRevision &+= 1
                    }
                }
            }
            .onChange(of: coordinator.isLyricsPresented) { _, presented in
                if presented { resetGestureOwners() }
            }
            .onChange(of: childPresented) { _, presented in
                if presented {
                    onChildPresentationChange?(true)
                    resetGestureOwners()
                }
            }
            .onChange(of: edgeGestureActive) { wasActive, isActive in
                if wasActive && !isActive { scheduleCancelledGestureRecovery() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { resetGestureOwners(animated: false) }
            }
            // 服务在切轨/stop/媒体重置时会清空 A-B，本地 UI 须同步复位；
            // 但服务清空路径不从此处反向调用 setABLoop，避免重复安装 observer。
            .onChange(of: player.currentTrack?.id) { oldTrackID, newTrackID in
                if ABLoopUIResetPolicy.shouldReset(
                    previousTrackID: oldTrackID,
                    currentTrackID: newTrackID,
                    serviceActive: player.abLoopActive) {
                    resetABLoopUI()
                }
            }
            .onChange(of: player.abLoopActive, initial: true) { _, active in
                if active {
                    syncABLoopUIWithService()
                } else if abLoopUIState != .idle
                            || abLoopSliceRatio != nil
                            || abLoopPendingFirst != nil {
                    resetABLoopUI()
                }
            }
            .onChange(of: player.abLoopStateRevision) { _, _ in
                // revision 还能捕获 active=false 到 false 的清理，不能只观察 active。
                if abLoopUIState != .idle || abLoopSliceRatio != nil || abLoopPendingFirst != nil {
                    resetABLoopUI()
                }
            }
            .onChange(of: player.isPlaying) { _, isPlaying in
                ScreenIdleTimerController.shared.updatePlaybackState(isPlaying: isPlaying)
            }
            .onDisappear {
                syncScreenIdleTimer(active: false)
                resetGestureOwners()
            }
            // PiP 由 Root 持有，播放器或模态收起不会重建会话。
    }

    private var menuPanelSheetContent: some View {
        PlayerHalfSheetPanel(
            snapshot: menuSnapshot,
            work: currentWork,
            track: player.currentTrack,
            subtitle: currentSubtitle,
            onViewDetail: {
                pendingMenuSheetAction = .workDetail
                children.menuPanel = false
            },
            onViewChapters: {
                if let request = SourceAudioChaptersRequest(work: currentWork, track: player.currentTrack) {
                    pendingMenuSheetAction = .audioChapters(request)
                }
                children.menuPanel = false
            },
            onShare: { url in
                pendingMenuSheetAction = .share(url)
                children.menuPanel = false
            },
            onViewDirectory: {
                pendingMenuSheetAction = .viewDirectory
                children.menuPanel = false
            },
            // 无稳定音轨身份时选择页自动降级为提示与手动选择，入口保持可见。
            onManageSubtitles: player.currentTrack == nil
                ? nil : {
                    pendingMenuSheetAction = .subtitles
                    children.menuPanel = false
                },
            onExportPoster: {
                if currentWork != nil {
                    pendingMenuSheetAction = .posterExport
                }
                children.menuPanel = false
            }
        )
    }

    private func handleMenuPanelDismiss() {
        if let action = pendingMenuSheetAction {
            pendingMenuSheetAction = nil
            switch action {
            case .workDetail:
                presentCurrentWorkDetail()
            case .viewDirectory:
                openCurrentWorkDirectory()
            case .audioChapters(let request):
                children.audioChapters = request
            case .share(let url):
                children.shareURL = url
            case .subtitles:
                children.subtitles = true
            case .posterExport:
                if currentWork != nil {
                    children.posterExport = true
                }
            }
        }
        childDidDismiss()
    }

    private func chevronTopOffset(metrics: PlayerLayoutMetrics, canvasHeight: CGFloat) -> CGFloat {
        let baseline = metrics.headerHeight + metrics.sectionSpacing + metrics.artworkMaxHeight
        let delta = (metrics.sectionSpacing - canvasHeight) / 2
        let offset = (baseline + delta) * 2 - 24
        return max(0, offset)
    }

    private func childDidDismiss() {
        // 等系统子模态真正退出后再释放上层播放器，避免两层同时收起。
        onChildPresentationChange?(childPresented)
    }

    private var currentWorkRequest: PlayerWorkRequest? {
        PlayerWorkRequest(track: player.currentTrack, retryRevision: workLoadRetryRevision)
    }

    private var currentWorkError: String? {
        guard let failure = workLoadFailure, failure.request == currentWorkRequest else { return nil }
        return failure.message
    }

    /// 优先使用本视图状态，尚未就绪时同步回退到播放器内存缓存（需匹配当前请求）。
    private var resolvedCurrentWork: Work? {
        guard let request = currentWorkRequest else { return nil }
        if let work = currentWork, request.matches(work) {
            return work
        }
        if let cached = player.cachedWork(for: request.workID), request.matches(cached) {
            return cached
        }
        return nil
    }

    private func seedCurrentWorkFromCacheIfNeeded() {
        guard let request = currentWorkRequest else { return }
        if let work = currentWork, request.matches(work) { return }
        if let cached = player.cachedWork(for: request.workID), request.matches(cached) {
            currentWork = cached
        }
    }

    private func loadCurrentWork() async {
        guard !Task.isCancelled else { return }
        let request = currentWorkRequest
        // 同一作品重新加载期间保留已有信息；若尚未加载则同步从播放器内存缓存播种。
        if let request, let work = currentWork, request.matches(work) {
            // 保留已加载作品信息。
        } else if let request, let cached = player.cachedWork(for: request.workID), request.matches(cached) {
            currentWork = cached
        } else {
            currentWork = nil
        }
        workLoadFailure = nil
        guard let request else {
            isLoadingCurrentWork = false
            return
        }
        isLoadingCurrentWork = true
        defer {
            if currentWorkRequest == request {
                isLoadingCurrentWork = false
            }
        }
        do {
            let loaded = try await request.load(api: api, externalSources: externalSources,
                                                isCurrent: { currentWorkRequest == request })
            guard !Task.isCancelled, currentWorkRequest == request else { return }
            currentWork = loaded
            player.cacheWork(loaded)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, currentWorkRequest == request else { return }
            workLoadFailure = (request, NetworkErrorText.message(for: error))
        }
    }

    @State private var isManagingCapsules: Bool = false

    @ViewBuilder
    private func featurePageView(for descriptor: PlayerPageDescriptor, metrics: PlayerLayoutMetrics) -> some View {
        switch descriptor.page {
        case .marker:
            VStack(spacing: 0) {
                featurePageHeader(metrics: metrics)
                SoundCapsuleBoxView(isEmbeddedInPlayer: true, isManaging: $isManagingCapsules)
            }
        }
    }

    /// 功能页专属页头，提供返回主播放页入口与当前作品信息。
    private func featurePageHeader(metrics: PlayerLayoutMetrics) -> some View {
        HStack(spacing: 10) {
            Button {
                coordinator.selectPage(at: 0, pageCount: activePlayerPages.count + 1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(playerAccent)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(NeiroLocalization.string("返回主播放界面"))

            miniArtworkHeader
                .frame(width: 38, height: 38)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .shadow(color: Color.black.opacity(0.18), radius: 3, x: 0, y: 1)

            VStack(alignment: .leading, spacing: 1) {
                Text(currentWork?.displayId ?? currentTitle)
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(NeiroTheme.accentCrimson)
                    .lineLimit(1)
                if let sub = currentSubtitle {
                    Text(sub)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(playerPrimary)
                        .lineLimit(1)
                } else {
                    Text(currentTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(playerPrimary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 0)

            Button(isManagingCapsules ? NeiroLocalization.string("完成") : NeiroLocalization.string("管理")) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isManagingCapsules.toggle()
                }
            }
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(isManagingCapsules ? NeiroTheme.accentCrimson : playerSecondary)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .frame(height: 44)
            .padding(.trailing, 8)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 4)
        .frame(height: metrics.headerHeight)
    }

    private func playerPageMain(metrics: PlayerLayoutMetrics, pageSize: CGSize) -> some View {
        playerContent(metrics: metrics)
            .frame(width: pageSize.width, height: pageSize.height, alignment: .top)
            .overlay(alignment: .trailing) {
                // 切页入口与第 0 页封面、声优/社团信息绑定同行，展开及返回主画布时同步显现。
                if !activePlayerPages.isEmpty {
                    PlayerEdgeChevronBadge(systemName: "chevron.right",
                                           accessibilityKey: "进入功能页") {
                        coordinator.selectPage(at: 1, pageCount: activePlayerPages.count + 1)
                    }
                    // 放置于封面右缘外侧间隙。
                    .padding(.trailing, -14)
                    .padding(.top, chevronTopOffset(metrics: metrics, canvasHeight: pageSize.height))
                    .offset(y: reservesInlineSubtitleSpace ? 0 : PlayerTrackInfoLayoutPolicy.compactChevronDropOffset)
                    .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.84), value: reservesInlineSubtitleSpace)
                    .allowsHitTesting(coordinator.currentPageIndex == 0 && !coordinator.isPaging)
                    .accessibilityHidden(coordinator.currentPageIndex != 0 || coordinator.phase != .expanded)
                }
            }
    }

    @ViewBuilder
    private func playerContent(metrics: PlayerLayoutMetrics) -> some View {
        if metrics.requiresScrolling {
            ScrollView(.vertical) {
                playerMain(metrics: metrics)
                    .frame(minHeight: metrics.minimumContentHeight)
            }
            .scrollIndicators(.hidden)
        } else {
            playerMain(metrics: metrics)
                .contentShape(Rectangle())
        }
    }


    private func playerMain(metrics: PlayerLayoutMetrics) -> some View {
        VStack(spacing: 0) {
            header(metrics: metrics)

            Spacer(minLength: metrics.sectionSpacing)

            artwork(metrics: metrics)

            Spacer(minLength: metrics.sectionSpacing)

            trackInfo(metrics: metrics)
                .frame(height: metrics.titleHeight)

            Spacer().frame(height: metrics.sectionSpacing)

            VStack(spacing: 0) {
                progressSection(metrics: metrics)
                    .frame(height: metrics.progressHeight)

                Spacer().frame(height: metrics.sectionSpacing)

                controls(metrics: metrics)
                    .frame(height: metrics.controlsHeight)

                Spacer().frame(height: metrics.sectionSpacing)

                volumeSection(metrics: metrics)
                    .frame(height: metrics.volumeHeight)

                Spacer().frame(height: metrics.sectionSpacing)

                footer(metrics: metrics)
                    .frame(height: metrics.footerHeight)

                Spacer().frame(height: metrics.bottomPadding)
            }
            .disabled(coordinator.isPaging)
        }
        .frame(width: metrics.width)
        .allowsHitTesting(coordinator.currentPageIndex == 0)
    }


    private func header(metrics: PlayerLayoutMetrics) -> some View {
        ZStack {
            HStack {
                Button { coordinator.dismissPlayer() } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(playerAccent)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("收起播放器")

                Spacer()

                if let track = player.currentTrack, track.isVideoAudioTrack {
                    Button {
                        videoSwitchSeekSeconds = player.position
                        player.pause()
                        children.videoCoverTrack = track
                    } label: {
                        Image(systemName: "video")
                            .symbolVariant(.none)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(playerControlTint)
                            .frame(width: 40, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("切回视频")
                }

                NativePlayerMenuButton(
                    snapshot: menuSnapshot,
                    tint: playerControlTint,
                    onViewDetail: { presentCurrentWorkDetail() },
                    onViewChapters: {
                        children.audioChapters = SourceAudioChaptersRequest(work: currentWork,
                                                                           track: player.currentTrack)
                    },
                    onShare: { children.shareURL = $0 },
                    onViewDirectory: { openCurrentWorkDirectory() },
                    onManageSubtitles: player.currentTrack == nil
                        ? nil : { children.subtitles = true },
                    onOpenHalfSheet: { children.menuPanel = true },
                    onExportPoster: {
                        guard currentWork != nil else { return }
                        children.posterExport = true
                    }
                )
                .frame(width: 44, height: 44)
            }
            .frame(height: 44)

            Text("正在播放")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(playerSecondary)
                .allowsHitTesting(false)
        }
        .frame(height: metrics.headerHeight)
        .padding(.horizontal, 4)
    }

    /// 迷你头栏缩略图：优先复用大封面已解码实例，回退时依次使用背景图或远程加载。
    @ViewBuilder
    private var miniArtworkHeader: some View {
        if let image = heroArtworkImage ?? currentArtworkImage {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
        } else {
            let track = player.currentTrack
            let isExternalTrack = (track?.mediaRoute.isExternal == true) || (track?.sourceMount != nil)
            WorkArtworkImage(url: coverURL,
                             isExternal: isExternalTrack,
                             fallbackSourceMount: track?.sourceMount,
                             fallbackImage: track.flatMap { ExternalFallbackArtwork.image(for: $0) })
                .environment(\.sourceRequestContext, currentImageContext)
        }
    }


    // 打开歌词时仅复位手势归属，由调用方无动画归位；其他取消路径允许回弹。
    private func resetGestureOwners(restoreGeometry: Bool = true, animated: Bool = true) {
        gestureGeneration &+= 1
        edgeState = .idle
        edgeHorizontalVelocityTracker.reset()
        edgeVerticalVelocityTracker.reset()
        guard restoreGeometry else { return }
        coordinator.cancelInteractiveGestureAndRestoreExpanded(animated: animated)
    }

    private func scheduleCancelledGestureRecovery() {
        // GestureState 在成功结束和取消时都会复位；延后恢复，让 onEnded 先消费有效位移。
        let generation = gestureGeneration
        DispatchQueue.main.async {
            guard gestureGeneration == generation,
                  !edgeGestureActive,
                  edgeState != .idle else { return }
            resetGestureOwners()
        }
    }

    // MARK: - 左缘手势

    private func leftEdgePan(screenWidth: CGFloat,
                             topInset: CGFloat, headerH: CGFloat) -> some View {
        Color.clear
            .frame(width: 24)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .padding(.top, topInset + headerH)
            .contentShape(Rectangle())
            .gesture(
                // coordinateSpace .global：祖先卡片随 horizontalProgress 移动时，手势位移仍稳定。
                DragGesture(minimumDistance: 8, coordinateSpace: .global)
                    .updating($edgeGestureActive) { _, active, _ in active = true }
                    .onChanged { value in
                        guard coordinator.isAnimating == false,
                              scenePhase == .active,
                              childPresented == false,
                              coordinator.phase == .expanded else { return }
                        gestureGeneration &+= 1
                        let w = value.translation.width
                        let h = value.translation.height
                        if edgeState == .idle {
                            edgeState = PlayerEdgeDragDirectionLock.resolve(
                                owner: edgeState,
                                translationWidth: w,
                                translationHeight: h,
                                horizontalDeadZone: Self.edgeActivationThreshold,
                                verticalDeadZone: PlayerVerticalDragMetrics.deadZone)
                        }

                        switch edgeState {
                        case .horizontalActive:
                            edgeHorizontalVelocityTracker.record(w, time: value.time.timeIntervalSinceReferenceDate)
                            let effectiveX = max(0, w - Self.edgeActivationThreshold)
                            var transaction = Transaction()
                            transaction.animation = nil
                            withTransaction(transaction) {
                                coordinator.updateHorizontalDrag(
                                    dragWidth: effectiveX, screenWidth: screenWidth)
                            }
                        case .verticalActive:
                            edgeVerticalVelocityTracker.record(h, time: value.time.timeIntervalSinceReferenceDate)
                            let effectiveY = PlayerVerticalDragMetrics.effectiveDisplacement(h)
                            var transaction = Transaction()
                            transaction.animation = nil
                            withTransaction(transaction) {
                                coordinator.updateVerticalDrag(
                                    effectiveY: effectiveY, screenHeight: verticalDismissDistance)
                            }
                        case .idle, .blocked:
                            break
                        }
                    }
                    .onEnded { value in
                        gestureGeneration &+= 1
                        defer {
                            edgeState = .idle
                            edgeHorizontalVelocityTracker.reset()
                            edgeVerticalVelocityTracker.reset()
                        }
                        switch edgeState {
                        case .horizontalActive:
                            let effectiveX = max(
                                0, value.translation.width - Self.edgeActivationThreshold)
                            let effectivePredictedX = max(
                                0, value.predictedEndTranslation.width - Self.edgeActivationThreshold)
                            let releaseVX = max(max(0, value.velocity.width), edgeHorizontalVelocityTracker.velocity())
                            coordinator.endHorizontalDrag(
                                dragWidth: effectiveX,
                                screenWidth: screenWidth,
                                predictedWidth: effectivePredictedX,
                                velocityX: releaseVX)
                        case .verticalActive:
                            let effectiveY = PlayerVerticalDragMetrics.effectiveDisplacement(
                                value.translation.height)
                            let effectivePredictedY = PlayerVerticalDragMetrics.effectiveDisplacement(
                                value.predictedEndTranslation.height)
                            let releaseVY = max(max(0, value.velocity.height), edgeVerticalVelocityTracker.velocity())
                            // 已认领的手势即使未达关闭阈值也须结束，让协调器完成回弹。
                            coordinator.endVerticalDrag(
                                effectiveY: effectiveY,
                                screenHeight: verticalDismissDistance,
                                effectivePredictedY: effectivePredictedY,
                                velocityY: releaseVY)
                        case .idle, .blocked:
                            break
                        }
                    }
            )
    }

    private func artwork(metrics: PlayerLayoutMetrics) -> some View {
        let seededImage: RemoteImageSeed? = {
            guard let url = coverURL else { return nil }
            if detailArtworkSource.url == url, let img = detailArtworkSource.image {
                return RemoteImageSeed(url: url, image: img)
            }
            if backgroundImageLoader.imageURL == url, let img = backgroundImageLoader.image {
                return RemoteImageSeed(url: url, image: img)
            }
            return nil
        }()
        let roundedTarget = CGSize(
            width: metrics.artworkMaxWidth.rounded(),
            height: metrics.artworkMaxHeight.rounded()
        )
        let track = player.currentTrack
        let isExternalTrack = (track?.mediaRoute.isExternal == true) || (track?.sourceMount != nil)
        let trackFallbackImage = track.flatMap { ExternalFallbackArtwork.image(for: $0) }
        let artworkRenderIdentity = "\(track?.id ?? "")|\(isExternalTrack)|\(track?.sourceMount?.identityKey ?? "")"
        let isArtworkExpanded = player.showsPauseControl || !playerArtworkZoomEnabled
        let artworkScale: CGFloat = isArtworkExpanded ? 1.0 : 0.88
        return PlayerDetailArtworkHost(endpoint: detailArtworkSource, workID: currentWorkId, url: coverURL,
                                       cornerRadius: 12,
                                       renderIdentity: artworkRenderIdentity,
                                       backgroundColor: UIColor(Color.black.opacity(0.22))) {
            WorkArtworkImage(url: coverURL,
                             isExternal: isExternalTrack,
                             fallbackSourceMount: track?.sourceMount,
                             fallbackImage: trackFallbackImage,
                             targetPointSize: roundedTarget,
                             initialImage: seededImage,
                             onLoadedImage: { url, image in
                // 同一实例交给迷你头栏复用，避免同图二次解码、发糊与外源 Referer 缺失。
                detailArtworkSource.receive(image, from: url)
                if heroArtworkImage !== image {
                    heroArtworkImage = image
                }
            })
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                guard player.currentTrack?.canOpenWorkDetail == true else { return }
                presentCurrentWorkDetail()
            }
        }
            .environment(\.sourceRequestContext, currentImageContext)
            .frame(width: metrics.artworkMaxWidth, height: metrics.artworkMaxHeight)
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8)
                    .allowsHitTesting(false)
            }
            .scaleEffect(artworkScale)
            .shadow(
                color: Color(currentArtworkPalette?.jewelFlow.artworkGlow ?? UIColor.black)
                    .opacity(isArtworkExpanded ? 0.38 : 0.20),
                radius: isArtworkExpanded ? 20 : 12,
                y: isArtworkExpanded ? 8 : 4
            )
            .shadow(
                color: .black.opacity(isArtworkExpanded ? 0.42 : 0.24),
                radius: isArtworkExpanded ? 12 : 6,
                y: isArtworkExpanded ? 6 : 3
            )
            .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.78), value: isArtworkExpanded)
    }


    private func trackInfo(metrics: PlayerLayoutMetrics) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(currentTitle)
                .font(.system(size: 21, weight: .bold))
                .foregroundStyle(playerPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let subtitle = currentSubtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(playerSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: metrics.width, alignment: .leading)
        .offset(y: reservesInlineSubtitleSpace ? 0 : PlayerTrackInfoLayoutPolicy.compactTitleDropOffset)
        .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.84), value: reservesInlineSubtitleSpace)
    }

    private var reservesInlineSubtitleSpace: Bool {
        let request = subtitleRequest
        return PlayerTrackInfoLayoutPolicy.reservesInlineSubtitleSpace(
            showInlineSubtitle: showInlineSubtitle,
            request: request,
            state: lyricsStore.state(for: request.key)
        )
    }


    private static let abLoopScissorsWidth: CGFloat = 44
    /// 剪刀按钮与行内字幕共用的固定行高。
    fileprivate static let abLoopScissorsSlotHeight: CGFloat = 36
    /// 仅移动字幕文字绘制位置，不改变所在行或周围控件的布局。
    fileprivate static let inlineSubtitleVerticalOffset: CGFloat = -4

    private var currentInlineSubtitleText: String? {
        guard showInlineSubtitle else { return nil }
        let request = subtitleRequest
        guard let doc = request.document(from: lyricsStore.state(for: request.key)),
              doc.isSynchronized,
              let idx = doc.index(at: player.position),
              doc.entries.indices.contains(idx) else { return nil }
        return doc.entries[idx].text
    }

    private func progressSection(metrics: PlayerLayoutMetrics) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Group {
                    if let text = currentInlineSubtitleText, !text.isEmpty {
                        Text(text)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(playerSecondary)
                            .lineLimit(2)
                            .lineSpacing(2)
                            .truncationMode(.tail)
                            .multilineTextAlignment(.leading)
                            .offset(y: Self.inlineSubtitleVerticalOffset)
                            .transition(.opacity)
                    } else {
                        Color.clear
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: Self.abLoopScissorsSlotHeight)
                .allowsHitTesting(false)
                .padding(.trailing, 10)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: currentInlineSubtitleText)

                abLoopScissorsButton
            }
            .frame(width: metrics.width, height: Self.abLoopScissorsSlotHeight)

            ZStack(alignment: .bottomLeading) {
                ABLoopTimelineView(
                    progress: progressRatio,
                    duration: player.duration,
                    uiState: abLoopUIState,
                    sliceRatio: abLoopSliceRatio,
                    onSeek: { ratio in
                        player.seek(to: ratio * player.duration)
                    },
                    onTapSelect: { ratio in
                        handleTimelineTap(position: ratio)
                    },
                    onDragEndpoint: { endpoint, ratio in
                        updateABLoopEndpoint(endpoint, position: ratio)
                    },
                    onEditingChange: { editing in
                        isScrubbingTimeline = editing
                        player.setABLoopUserScrubbing(editing)
                    },
                    authoritativeSlice: player.abLoopSlice,
                    accentColor: currentArtworkPalette.map { Color($0.jewelFlow.scissorsLoop) } ?? NeiroTheme.mediaPrimary,
                    trackColor: NeiroTheme.mediaPrimary,
                    bufferedProgress: player.bufferedProgress,
                    playedPalette: .empty,
                    gestureResetID: player.abLoopStateRevision,
                    pendingEndpointRatio: abLoopPendingFirst,
                    onEndpointDragEnded: {
                        player.commitABLoopEndpointDrag()
                    },
                    onPreviewProgress: { ratio in
                        scrubbingPreviewRatio = ratio
                    }
                )
                .frame(width: metrics.width, height: 36)
                .offset(y: -8)

                HStack {
                    Text(formatTime(displayedPosition))
                    Spacer()
                    Text("-" + formatTime(displayedRemaining))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(isScrubbingTimeline ? playerPrimary : playerSecondary)
                .frame(width: metrics.width, height: 18, alignment: .bottom)
                .allowsHitTesting(false)
            }
            .frame(width: metrics.width, height: 44, alignment: .bottom)
        }
        .frame(width: metrics.width, height: metrics.progressHeight, alignment: .bottom)
    }

    // MARK: - A-B 循环交互

    /// 无边框三态纯图标剪刀按钮：未激活为中性灰；点击选段显现应用当前主题色；循环锁定时以封面动态取色直接填充图标，不套用边框或底块。
    @ViewBuilder
    private var abLoopScissorsButton: some View {
        Image(systemName: "scissors")
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(abLoopScissorsForegroundStyle)
            .animation(.easeInOut(duration: 0.16), value: abLoopUIState)
            .frame(width: Self.abLoopScissorsWidth, height: Self.abLoopScissorsSlotHeight)
            .contentShape(Rectangle())
            .onTapGesture {
                toggleABLoop()
            }
            .onLongPressGesture(minimumDuration: 0.5) {
                handleScissorsLongPress()
            }
            .accessibilityLabel(abLoopScissorsAccessibilityLabel)
    }

    private var abLoopScissorsForegroundStyle: AnyShapeStyle {
        switch abLoopUIState {
        case .idle:
            return AnyShapeStyle(NeiroTheme.mediaSecondary.opacity(0.68))
        case .selectingFirst, .selectingSecond:
            return AnyShapeStyle(NeiroTheme.mediaPrimary)
        case .looping:
            if let loopColor = currentArtworkPalette?.jewelFlow.scissorsLoop {
                return AnyShapeStyle(Color(loopColor))
            }
            return AnyShapeStyle(NeiroTheme.mediaPrimary)
        }
    }

    private var abLoopScissorsAccessibilityLabel: String {
        switch abLoopUIState {
        case .idle:
            return "选择循环区间"
        case .selectingFirst:
            return "正在选择循环区间，尚未选择端点"
        case .selectingSecond:
            return "正在选择循环区间，已选择一个端点"
        case .looping:
            return "区间循环中，轻点取消"
        }
    }

    private func toggleABLoop() {
        switch abLoopUIState {
        case .idle:
            guard player.canSetABLoop else { return }
            abLoopUIState = .selectingFirst
            abLoopPendingFirst = nil
            abLoopSliceRatio = nil
        case .selectingFirst, .selectingSecond:
            cancelABLoop()
        case .looping:
            cancelABLoop()
        }
    }

    private func cancelABLoop() {
        _ = player.setABLoop(slice: nil)
        resetABLoopUI()
    }

    private func handleScissorsLongPress() {
        // 仅在开启「音频拾忆」功能页时允许长按剪刀保存书签；关闭时仅保留原有切片逻辑，不写入书签。
        guard playerPagingEnabled else { return }

        switch abLoopUIState {
        case .idle:
            // 常态未点击剪刀：防误触不保存
            return
        case .looping:
            // 已激活 A-B 循环：保存选定的心动切片区间
            saveCurrentSliceAsCapsule()
        case .selectingFirst, .selectingSecond:
            // 点击剪刀进入切片模式但未选端点：长按保存整条音轨为胶囊
            saveFullTrackAsCapsule()
        }
    }

    private func saveFullTrackAsCapsule() {
        guard let track = player.currentTrack,
              !track.mediaRoute.isExternal,
              let trackHash = track.hash,
              trackHash.split(separator: "/").count == 2 else { return }
        let trackDuration = track.duration ?? 0
        let totalDuration = (trackDuration.isFinite && trackDuration > 0) ? trackDuration : player.duration
        guard totalDuration.isFinite, totalDuration > 0 else { return }
        let endMsDouble = totalDuration * 1000
        guard endMsDouble.isFinite, endMsDouble <= Double(Int64.max) else { return }

        NeiroHaptics.impact(.medium)

        let bookmark = SoundBookmark(
            workID: track.workId ?? currentWorkId ?? 0,
            sourceID: track.sourceId ?? "",
            workTitle: currentWork?.title ?? track.album ?? "",
            circleName: currentWork?.circleTitle ?? track.artist ?? "",
            trackHash: trackHash,
            trackTitle: track.title,
            trackDuration: totalDuration,
            startMs: 0,
            endMs: Int64(endMsDouble),
            category: .climax,
            note: ""
        )
        SoundBookmarkStore.shared.add(bookmark)
        showToast(NeiroLocalization.string("已将整轨存入音频拾忆"))
    }

    private func saveCurrentSliceAsCapsule() {
        guard abLoopUIState == .looping else { return }
        guard let slice = player.abLoopSlice,
              let track = player.currentTrack,
              !track.mediaRoute.isExternal,
              let trackHash = track.hash,
              trackHash.split(separator: "/").count == 2 else { return }
        let trackDuration = track.duration ?? 0
        let totalDuration = (trackDuration.isFinite && trackDuration > 0) ? trackDuration : player.duration
        guard totalDuration.isFinite, totalDuration > 0 else { return }

        NeiroHaptics.impact(.medium)

        let bookmark = SoundBookmark(
            workID: track.workId ?? currentWorkId ?? 0,
            sourceID: track.sourceId ?? "",
            workTitle: currentWork?.title ?? track.album ?? "",
            circleName: currentWork?.circleTitle ?? track.artist ?? "",
            trackHash: trackHash,
            trackTitle: track.title,
            trackDuration: totalDuration,
            startMs: slice.startMs,
            endMs: slice.endMs,
            category: .climax,
            note: ""
        )
        SoundBookmarkStore.shared.add(bookmark)
        showToast(NeiroLocalization.string("已将片段存入音频拾忆"))
    }

    private func showToast(_ message: String, icon: String? = nil) {
        toastTask?.cancel()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) {
            activeToast = PlayerToastItem(message: message, iconName: icon)
        }
        UIAccessibility.post(notification: .announcement, argument: message)
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                activeToast = nil
            }
        }
    }

    private func handleTimelineTap(position ratio: Double) {
        guard player.canSetABLoop,
              let durMs = SliceLoopTime.milliseconds(from: player.duration) else { return }
        let clampedRatio = min(max(0, ratio), 1)
        let posMs = Int64(clampedRatio * Double(durMs))
        switch abLoopUIState {
        case .selectingFirst:
            abLoopPendingFirst = clampedRatio
            abLoopUIState = .selectingSecond
        case .selectingSecond:
            guard let firstRatio = abLoopPendingFirst else {
                abLoopUIState = .selectingFirst
                return
            }
            let firstMs = Int64(min(max(0, firstRatio), 1) * Double(durMs))
            // 初次两点选择允许自动按时间排序；拖动阶段使用 EndpointPolicy 保持身份。
            guard let slice = Slice.validated(a: firstMs, b: posMs, durationMs: durMs) else {
                abLoopUIState = .selectingFirst
                abLoopPendingFirst = nil
                return
            }
            guard player.setABLoop(slice: slice, restartAtStart: true) else {
                resetABLoopUI()
                return
            }
            abLoopSliceRatio = (Double(slice.startMs) / Double(durMs),
                                Double(slice.endMs) / Double(durMs))
            abLoopPendingFirst = nil
            abLoopUIState = .looping
        default:
            break
        }
    }

    // 拖动端点时同步内存区间状态，松手后提交边界观察器。
    private func updateABLoopEndpoint(_ endpoint: SliceLoopEndpoint, position ratio: Double) {
        guard abLoopUIState == .looping,
              let currentSlice = player.abLoopSlice,
              let durMs = SliceLoopTime.milliseconds(from: player.duration) else { return }
        let requestedRatio = min(max(0, ratio), 1)
        let requestedMs = Int64(requestedRatio * Double(durMs))
        guard let slice = SliceLoopEndpointPolicy.adjustedSlice(
            endpoint: endpoint,
            requestedMs: requestedMs,
            activeSlice: currentSlice,
            durationMs: durMs) else { return }
        player.updateABLoopLive(slice: slice)
        abLoopSliceRatio = (Double(slice.startMs) / Double(durMs),
                            Double(slice.endMs) / Double(durMs))
    }

    // 仅同步本地 UI，不反向调用服务，以免重复安装循环观察者。
    private func resetABLoopUI() {
        abLoopUIState = .idle
        abLoopPendingFirst = nil
        abLoopSliceRatio = nil
    }

    private func syncABLoopUIWithService() {
        guard player.abLoopActive,
              let slice = player.abLoopSlice,
              let durMs = SliceLoopTime.milliseconds(from: player.duration) else {
            resetABLoopUI()
            return
        }
        abLoopUIState = .looping
        abLoopPendingFirst = nil
        abLoopSliceRatio = (Double(slice.startMs) / Double(durMs),
                            Double(slice.endMs) / Double(durMs))
    }

    private var progressRatio: Double {
        guard player.duration > 0 else { return 0 }
        let fullRatio = min(max(0, player.position / player.duration), 1)
        guard player.abLoopActive, let slice = player.abLoopSlice else { return fullRatio }
        let start = min(max(0, slice.startSeconds / player.duration), 1)
        let end = min(max(start, slice.endSeconds / player.duration), 1)
        return min(max(fullRatio, start), end)
    }

    /// 音轨剩余时间（duration - position）。
    private var remaining: Double {
        max(0, player.duration - player.position)
    }

    private var displayedPosition: Double {
        if let scrubbingPreviewRatio, player.duration > 0 {
            return scrubbingPreviewRatio * player.duration
        }
        return player.position
    }

    private var displayedRemaining: Double {
        max(0, player.duration - displayedPosition)
    }


    private var effectiveSeekStep: Int {
        PlayerPreferencesKeys.normalizedSeekStep(storedSeekStepSeconds)
    }

    private func syncScreenIdleTimer(active: Bool) {
        if active, !holdsIdleSurface {
            holdsIdleSurface = true
            ScreenIdleTimerController.shared.surfaceAppeared(isPlaying: player.isPlaying)
        } else if !active, holdsIdleSurface {
            holdsIdleSurface = false
            ScreenIdleTimerController.shared.surfaceDisappeared()
        }
    }

    private func controls(metrics: PlayerLayoutMetrics) -> some View {
        let step = effectiveSeekStep
        return HStack {
            transportButton("backward.fill", symbolSize: 24, touch: 48,
                            accessibilityLabel: "上一首") { player.playPrevious() }
            Spacer()
            transportButton("gobackward.\(step)", symbolSize: 30, touch: 52,
                            accessibilityLabel: "快退") { player.skip(by: -Double(step)) }
            Spacer()
            Button { player.togglePlayPause() } label: {
                Image(systemName: player.showsPauseControl ? "pause.fill" : "play.fill")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 72, height: 72)
                    .background {
                        Circle().fill(NeiroTheme.mediaPrimary)
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.showsPauseControl ? LocalizedStringKey("暂停") : LocalizedStringKey("播放"))
            Spacer()
            transportButton("goforward.\(step)", symbolSize: 30, touch: 52, tint: playerPrimary,
                            accessibilityLabel: "快进") { player.skip(by: Double(step)) }
            Spacer()
            transportButton("forward.fill", symbolSize: 24, touch: 48, tint: playerPrimary,
                            accessibilityLabel: "下一首") { player.playNext() }
        }
        .frame(width: metrics.width)
    }

    private func transportButton(_ systemName: String, symbolSize: CGFloat, touch: CGFloat,
                                 tint: Color? = nil,
                                 accessibilityLabel: LocalizedStringKey,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: symbolSize, weight: .semibold))
                .foregroundStyle(tint ?? playerAccent)
                .frame(width: touch, height: touch)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }

    private func volumeSection(metrics: PlayerLayoutMetrics) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "speaker.fill")
                .font(.system(size: 18))
                .foregroundStyle(playerControlTint)
            Slider(value: volumeBinding, in: 0...1)
                .tint(playerPrimary)
            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 20))
                .foregroundStyle(playerControlTint)
        }
        .frame(width: metrics.width)
    }

    private var volumeBinding: Binding<Float> {
        if systemVolumeEnabled {
            return Binding(
                get: { systemVolumeBridge.systemVolume },
                set: { systemVolumeBridge.setSystemVolume($0) }
            )
        }
        return Binding(
            get: { player.volume },
            set: { player.setVolume($0) }
        )
    }

    private func footer(metrics: PlayerLayoutMetrics) -> some View {
        HStack(spacing: 0) {
            Button { cycleLoopMode() } label: {
                footerItem(
                    systemName: player.loopMode.iconName,
                    label: player.loopMode.label,
                    tint: playerSecondary
                )
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)

            Button { children.audioEffects = true } label: {
                footerItem(systemName: "waveform",
                           label: "音效",
                           isSelected: player.audioEffects.settings.isEnabled)
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)

            // 系统取消拖动可能留下半收起几何；先无动画归位，再在同次点击中打开歌词。
            Button {
                guard hasLyrics else { return }
                resetGestureOwners(restoreGeometry: false)
                coordinator.cancelInteractiveGestureAndRestoreExpanded()
                coordinator.openLyrics()
            } label: {
                footerItem(systemName: "captions.bubble", label: "字幕",
                           tint: hasLyrics ? playerControlTint : playerControlTint.opacity(0.3))
            }
            .buttonStyle(.plain)
            .disabled(!hasLyrics)
            .accessibilityIdentifier("player.subtitles")
            .frame(maxWidth: .infinity)

            Button { toggleFloatingLyrics() } label: {
                footerItem(systemName: pipIconName, label: "悬浮",
                           tint: pipTint, isSelected: lyricsPiPManager.modeEnabled && !pipDisabled)
            }
            .buttonStyle(.plain)
            .disabled(pipDisabled)
            .accessibilityLabel("悬浮歌词")
            .accessibilityValue(pipAccessibilityValue)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: lyricsPiPManager.modeEnabled)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: lyricsPiPManager.state == .stopping)
            .frame(maxWidth: .infinity)

            Button { children.sleepTimer = true } label: {
                footerItem(systemName: sleepTimerIcon, label: "定时",
                           isSelected: sleepTimerActive)
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)

            Button { children.queue = true } label: {
                footerItem(systemName: "list.bullet", label: "队列",
                           tint: playerSecondary)
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
        }
        .frame(width: metrics.width)
    }

    private func footerItem(systemName: String, label: LocalizedStringKey,
                            tint: Color? = nil,
                            isSelected: Bool = false) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 21, weight: .regular))
            .contentTransition(.symbolEffect(.replace))
            .frame(width: 44, height: 38, alignment: .center)
            .foregroundStyle(isSelected ? playerAccent : (tint ?? playerControlTint))
            .contentShape(Rectangle())
            .accessibilityLabel(label)
    }


    private func extractArtworkColor() async {
        let request = artworkPaletteRequest
        guard let image = currentArtworkImage else {
            artworkPalette = nil
            onJewelPaletteChange?(nil)
            return
        }
        let palette = await ArtworkColorExtractor.shared.palette(from: image)
        guard !Task.isCancelled, request == artworkPaletteRequest else { return }
        withAnimation(reduceMotion || coordinator.isAnimating ? nil : .easeInOut(duration: 0.35)) {
            artworkPalette = palette.map { ArtworkPaletteSnapshot(request: request, colors: $0) }
            onJewelPaletteChange?(palette?.jewelFlow)
        }
    }


    private var coverURL: URL? {
        guard let track = player.currentTrack,
              let s = track.artworkUrl, !s.isEmpty else { return nil }
        return URL(string: s)
    }

    private var currentImageContext: SourceRequestContext {
        player.currentTrack?.liveImageRequestContext ?? .asmrOne
    }

    private var artworkRequest: SourceImageRequest {
        SourceImageRequest(url: coverURL, context: currentImageContext)
    }

    private var currentTitle: String {
        // 显示层剥离末尾已知音频/字幕扩展名；持久与匹配路径仍用原始 title。
        guard let title = player.currentTrack?.title else { return "未在播放" }
        return TrackTitleFormatter.displayTitle(from: title)
    }

    /// 格式化副标题（社团 ｜ 声优），按音轨缓存以避免重载时闪烁。
    private var currentSubtitle: String? {
        guard let track = player.currentTrack else { return nil }
        let computed = PlayerTrackSubtitle.text(for: track, work: resolvedCurrentWork)
        // 仅在同一音轨重载期间回退缓存副标题，切轨后不沿用旧缓存。
        if track.id == subtitleTrackID {
            if let computed, !computed.isEmpty { return computed }
            return stickySubtitle ?? computed
        }
        return computed
    }

    /// 记录当前副标题，供同作品重载期间兜底显示。
    private func rememberSubtitle() {
        guard let track = player.currentTrack else { return }
        if subtitleTrackID != track.id {
            subtitleTrackID = track.id
            stickySubtitle = nil
        }
        if let computed = PlayerTrackSubtitle.text(for: track, work: resolvedCurrentWork),
           !computed.isEmpty {
            stickySubtitle = computed
        }
    }

    private var currentWorkId: Int? {
        player.currentTrack?.workId
    }

    private var subtitleRequest: SubtitlePlaybackRequest {
        SubtitlePlaybackRequest(track: player.currentTrack, library: subtitleLibrary)
    }

    private var hasLyricsSource: Bool { subtitleRequest.source != nil }

    private var hasLyrics: Bool {
        let request = subtitleRequest
        return request.readableDocument(from: lyricsStore.state(for: request.key)) != nil
    }

    // MARK: - PiP 接入

    private enum LyricsAvailability { case loading, unavailable, available }

    // 原文可直接查看；悬浮歌词还须具备有效同步时间轴。
    private var lyricsAvailability: LyricsAvailability {
        let request = subtitleRequest
        guard request.source != nil else { return .unavailable }
        let key = request.key
        switch lyricsStore.state(for: key) {
        case .loaded:
            return request.document(from: lyricsStore.state(for: key)) != nil ? .available : .unavailable
        case .loading, .idle: return .loading
        case .failed: return .unavailable
        }
    }

    private var pipIconName: String {
        lyricsPiPManager.modeEnabled ? "pip.exit" : "pip.enter"
    }

    private var pipTint: Color {
        if lyricsAvailability != .available || !LyricsPiPController.isSupported {
            return playerPrimary.opacity(0.3)
        }
        return lyricsPiPManager.modeEnabled ? playerAccent : playerControlTint
    }

    private var pipDisabled: Bool {
        if lyricsPiPManager.state == .stopping {
            return true
        }
        if lyricsAvailability != .available || !LyricsPiPController.isSupported {
            return true
        }
        return false
    }

    private var pipAccessibilityValue: String {
        lyricsPiPManager.modeEnabled
            ? NeiroLocalization.string("悬浮歌词已开启，再次点击关闭")
            : NeiroLocalization.string("开启悬浮歌词")
    }

    // 点击立即在前台切换悬浮歌词；若当前暂停则同步恢复播放以激活系统画中画权限。
    private func toggleFloatingLyrics() {
        if lyricsPiPManager.modeEnabled {
            lyricsPiPManager.disableFloatingLyrics()
        } else {
            guard lyricsAvailability == .available, LyricsPiPController.isSupported else { return }
            let track = player.currentTrack
            let request = subtitleRequest
            guard let doc = request.document(from: lyricsStore.state(for: request.key)),
                  doc.isSynchronized, !doc.entries.isEmpty else { return }
            if !player.isPlaying {
                player.play()
            }
            lyricsPiPManager.configure(document: doc, track: track)
            lyricsPiPManager.enableFloatingLyrics()
        }
    }

    // 菜单快照不含秒进度，避免高频重建；详情字段仅取自当前作品。
    private var menuSnapshot: PlayerMenuSnapshot {
        PlayerMenuSnapshot.current(
            track: player.currentTrack,
            work: resolvedCurrentWork,
            detailLoadError: currentWorkError,
            selfHostedBaseURL: resolvedSelfHostedBaseURL
        )
    }

    private var resolvedSelfHostedBaseURL: URL? {
        guard let track = player.currentTrack,
              !track.mediaRoute.isLocal,
              !track.mediaRoute.isExternal else { return nil }
        let candidateURL = track.streamUrl.flatMap(URL.init(string:))
            ?? track.artworkUrl.flatMap(URL.init(string:))
        if let matched = SelfHostedServerStore.shared.routeOverride(forURL: candidateURL) {
            return matched.baseURL
        }
        return track.mediaRoute.isSelfHosted ? SelfHostedServerStore.shared.activeServer?.baseURL : nil
    }

    private var sleepTimerActive: Bool {
        player.sleepDeadline != nil || player.stopAfterCurrentTrack
    }
    private var sleepTimerIcon: String {
        sleepTimerActive ? "moon.fill" : "moon.zzz"
    }

    private func cycleLoopMode() {
        let all = LoopMode.allCases
        guard let idx = all.firstIndex(of: player.loopMode) else { return }
        player.setLoopMode(all[(idx + 1) % all.count])
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }


    // 门禁与快照赋值之间不能 await，避免切轨后打开旧作品。
    // 已呈现的详情持有独立快照，后续切轨不替换正在浏览的内容。
    private func presentCurrentWorkDetail() {
        guard children.workDetail == nil else { return }
        if let track = player.currentTrack, !track.canOpenWorkDetail { return }
        guard let api else { return }
        if let work = resolvedCurrentWork {
            children.workDetail = PlayerDetailRequest(
                work: work,
                artwork: detailArtworkSource.capture(workID: work.id, url: coverURL),
                originRoute: currentWorkRequest?.resolvedOriginRoute()
            )
            return
        }
        guard currentWorkRequest != nil else { return }
        if !isLoadingCurrentWork {
            workLoadRetryRevision &+= 1
        }
        showToast(NeiroLocalization.string("正在加载作品详情…"), icon: "arrow.triangle.2.circlepath")
    }

    private func openCurrentWorkDirectory() {
        guard let track = player.currentTrack, track.isFromDirectoryTree else { return }
        if let mount = resolvedCurrentWork?.sourceMount ?? track.sourceMount {
            let settings = ExternalSourcesSettings.shared
            guard settings.isEnabled else { return }
            let jump = ExternalDirectoryJumpTarget(
                combinedProviderID: "\(mount.providerID)|\(mount.instanceID)",
                rawWorkKey: mount.rawWorkKey,
                highlightTrackKey: track.sourceTrackRef?.rawTrackKey ?? track.hash,
                savedRecordID: nil
            )
            coordinator.dismissPlayer()
            if settings.entryPlacement == .home {
                NotificationCenter.default.post(name: .jumpToHomeExternalDirectory, object: jump)
            } else {
                NotificationCenter.default.post(name: .jumpToSettingsExternalDirectory, object: jump)
            }
            return
        }
        if track.mediaRoute.isSelfHosted {
            let store = SelfHostedServerStore.shared
            guard store.isEnabled else { return }
            let serverID = track.selfHostedServerID
                ?? (track.streamUrl.flatMap(URL.init(string:)).flatMap {
                    store.routeOverride(forURL: $0)?.serverID
                })
                ?? store.activeServer?.id
            guard let serverID else { return }
            let rawWorkKey = track.selfHostedDirectoryKey
                ?? (track.workId.flatMap { $0 > 0 ? String($0) : nil })
                ?? "root"
            let trimmedArtist = track.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let trimmedAlbum = track.album?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let dirPath = !trimmedArtist.isEmpty
                ? trimmedArtist
                : (!trimmedAlbum.isEmpty ? trimmedAlbum : rawWorkKey)
            let jump = SelfHostedDirectoryJumpTarget(
                serverID: serverID,
                rawWorkKey: rawWorkKey,
                directoryPath: dirPath,
                highlightTrackKey: track.hash ?? track.sourceTrackRef?.rawTrackKey ?? track.streamUrl,
                savedRecordID: nil
            )
            coordinator.dismissPlayer()
            NotificationCenter.default.post(name: .jumpToHomeSelfHostedDirectory, object: jump)
        }
    }
}


/// 分配控件与封面的纵向空间，不足最小高度时启用滚动。
@MainActor
struct PlayerLayoutMetrics {
    let width: CGFloat
    let headerHeight: CGFloat
    let artworkMaxHeight: CGFloat
    let artworkMaxWidth: CGFloat
    let sectionSpacing: CGFloat
    let titleHeight: CGFloat
    let progressHeight: CGFloat
    let controlsHeight: CGFloat
    let volumeHeight: CGFloat
    let footerHeight: CGFloat
    let bottomPadding: CGFloat
    let minimumContentHeight: CGFloat
    let requiresScrolling: Bool

    init(contentHeight: CGFloat, width: CGFloat, bottom: CGFloat) {
        let isCompact = contentHeight < 560
        self.width = width
        headerHeight = 60
        // 为标题与来源行预留固定区域高度，短屏通过滚动避让，不压缩封面比例。
        titleHeight = 84
        progressHeight = FullScreenPlayerView.abLoopScissorsSlotHeight + 44
        sectionSpacing = isCompact ? 8 : 12
        controlsHeight = 72
        volumeHeight = 36
        footerHeight = 44
        bottomPadding = bottom + 8
        let fixedHeight = headerHeight + titleHeight + progressHeight
            + controlsHeight + volumeHeight + footerHeight + bottomPadding
            + sectionSpacing * 6
        let minimumArtworkHeight = min(180, max(0, width) * 0.75)
        minimumContentHeight = fixedHeight + minimumArtworkHeight
        requiresScrolling = contentHeight < minimumContentHeight
        let remainder = contentHeight - fixedHeight
        artworkMaxHeight = min(max(minimumArtworkHeight, remainder), max(0, width) * 0.75)
        artworkMaxWidth = artworkMaxHeight / 0.75
    }
}


/// 将来源请求与已解码图像绑定，防止同地址跨来源或异步取色沿用旧图。
struct ArtworkPaletteRequestID: Equatable {
    let sourceRequest: SourceImageRequest
    let image: ObjectIdentifier?
    let fallbackKey: String
    var url: URL? { sourceRequest.url }

    init(request: SourceImageRequest, loadedRequest: SourceImageRequest?, image: UIImage?, fallbackKey: String = "") {
        sourceRequest = request
        self.image = request.url != nil && loadedRequest == request ? image.map { ObjectIdentifier($0) } : nil
        self.fallbackKey = fallbackKey
    }

    init(url: URL?, loadedURL: URL?, image: UIImage?) {
        self.init(request: SourceImageRequest(url: url, context: .asmrOne),
                  loadedRequest: SourceImageRequest(url: loadedURL, context: .asmrOne), image: image)
    }
}

private struct ArtworkPaletteSnapshot {
    let request: ArtworkPaletteRequestID
    let colors: ArtworkPalette
}

/// 统一深调宝石流光背景：提纯封面色相并避开互补色混浊，呈现缓慢呼吸流动光斑；调用方需忽略安全区。
struct ArtworkBackground: View {
    let image: UIImage?
    let palette: ArtworkPalette?
    var isAnimating: Bool = false

    @State private var anchorDate = Date.now
    @State private var accumulatedElapsed: TimeInterval = 0

    var body: some View {
        let jewel = palette?.jewelFlow ?? .fallback
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isAnimating)) { timeline in
                let elapsed = isAnimating
                    ? accumulatedElapsed + max(0, timeline.date.timeIntervalSince(anchorDate))
                    : accumulatedElapsed
                let phase = elapsed * 0.28
                jewelCanvas(size: geo.size, jewel: jewel, phase: phase)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
        .onChange(of: isAnimating) { wasAnimating, active in
            let now = Date.now
            if wasAnimating && !active {
                accumulatedElapsed += max(0, now.timeIntervalSince(anchorDate))
            } else if !wasAnimating && active {
                anchorDate = now
            }
        }
    }

    private func jewelCanvas(size: CGSize, jewel: JewelFlowPalette, phase: Double) -> some View {
        let width = size.width
        let height = size.height
        let radiusBase = max(width, height) * 0.56

        return ZStack {
            LinearGradient(
                colors: [Color(jewel.baseTop), Color(jewel.baseBottom)],
                startPoint: .top,
                endPoint: .bottom
            )

            Canvas { ctx, canvasSize in
                func drawBlob(_ color: UIColor, center: CGPoint, radius: CGFloat, opacity: Double) {
                    let resolved = Color(color)
                    let shading = GraphicsContext.Shading.radialGradient(
                        Gradient(stops: [
                            .init(color: resolved.opacity(opacity), location: 0),
                            .init(color: resolved.opacity(opacity * 0.45), location: 0.55),
                            .init(color: resolved.opacity(0), location: 1)
                        ]),
                        center: center,
                        startRadius: 0,
                        endRadius: radius
                    )
                    ctx.fill(Path(CGRect(origin: .zero, size: canvasSize)), with: shading)
                }

                let p1 = CGPoint(
                    x: width * (0.30 + 0.14 * sin(phase)),
                    y: height * (0.25 + 0.08 * cos(phase * 0.8))
                )
                let p2 = CGPoint(
                    x: width * (0.74 + 0.14 * cos(phase * 0.7)),
                    y: height * (0.45 + 0.09 * sin(phase * 0.6))
                )
                let p3 = CGPoint(
                    x: width * (0.46 + 0.16 * sin(phase * 0.5 + 2.0)),
                    y: height * (0.80 + 0.07 * cos(phase * 0.9))
                )

                drawBlob(jewel.blobPrimary, center: p1, radius: radiusBase, opacity: 0.88)
                drawBlob(jewel.blobSecondary, center: p2, radius: radiusBase * 0.94, opacity: 0.82)
                drawBlob(jewel.blobAccent, center: p3, radius: radiusBase * 0.88, opacity: 0.68)
            }

            // 顶部与底部极轻柔可读性衬底，保留宝石通透感同时确保白色文字对比度。
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [.black.opacity(0.16), .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: height * 0.22)

                Spacer(minLength: 0)

                LinearGradient(
                    colors: [.clear, .black.opacity(0.34)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: height * 0.50)
            }
        }
    }
}

#Preview {
    PlayerCardTransitionHost(cardProgress: 1, horizontalProgress: 0)
        .environment(PlayerPresentationCoordinator())
        .environment(WindowMiniPlayerOverlay())
        .environment(LyricsPiPManager())
        .environment(LyricsStore())
}

/// 为详情注入服务和外观，保留新托管控制器自己的 dismiss 环境。
struct PlayerWorkDetailPresenter: View {
    @Binding var request: PlayerDetailRequest?
    let api: AsmrAPI
    let externalSources: ExternalSourceRegistry
    let onDismiss: () -> Void
    @Environment(\.self) private var environment
    @Environment(AuthSession.self) private var auth
    @Environment(UserLibraryService.self) private var library
    @Environment(UserReviewService.self) private var review
    @Environment(PlaylistService.self) private var playlists
    @Environment(WorkPlaylistMembershipService.self) private var membership
    @Environment(ResumePromptSettings.self) private var resumeSettings
    @Environment(ResumePromptCoordinator.self) private var resumeCoordinator
    @Environment(SimilarWorksService.self) private var similarWorks
    @Environment(CreatorWorksService.self) private var creatorWorks
    @Environment(RelatedWorksDisplaySettings.self) private var relatedDisplay
    @Environment(BlocklistStore.self) private var blocklist
    @Environment(PlayerPresentationCoordinator.self) private var coordinator
    @Environment(LyricsStore.self) private var lyricsStore
    @Environment(SubtitleLibraryStore.self) private var subtitleLibrary
    @Environment(LyricsPiPManager.self) private var lyricsPiPManager
    @Environment(WindowMiniPlayerOverlay.self) private var miniPlayerOverlay

    var body: some View {
        PlayerDetailPresentation(request: $request, reduceMotion: environment.accessibilityReduceMotion,
                                 onDismiss: onDismiss) { snapshot in
            PlayerWorkDetailCover(work: snapshot, api: api, externalSources: externalSources)
                .environment(externalSources)
                .environment(auth)
                .environment(library)
                .environment(review)
                .environment(playlists)
                .environment(membership)
                .environment(resumeSettings)
                .environment(resumeCoordinator)
                .environment(similarWorks)
                .environment(creatorWorks)
                .environment(relatedDisplay)
                .environment(blocklist)
                .environment(coordinator)
                .environment(lyricsStore)
                .environment(subtitleLibrary)
                .environment(lyricsPiPManager)
                .environment(miniPlayerOverlay)
                .environment(\.asmrAPI, api)
                .environment(\.checkpointStore, environment.checkpointStore)
                .environment(\.playbackPersistenceStore, environment.playbackPersistenceStore)
                .environment(\.locale, environment.locale)
                .environment(\.dynamicTypeSize, environment.dynamicTypeSize)
                .environment(LanguagePreference.shared)
        }
    }
}

/// 详情呈现层内的导航、播放条与浮层宿主，独立保留浏览上下文。
private struct PlayerWorkDetailCover: View {
    let work: Work
    let api: AsmrAPI
    let externalSources: ExternalSourceRegistry
    @Environment(\.playerOriginRoute) private var playerOriginRoute
    @State private var floatingPanel = FloatingPanelCoordinator()

    private var requestContext: SourceRequestContext {
        guard work.sourceMount == nil else { return .external }
        if let playerOriginRoute {
            return playerOriginRoute.sourceRequestContext
        }
        return SelfHostedServerStore.shared.imageRequestContext(
            forURL: api.coverURL(workId: work.id, type: "main"),
            fallbackToActive: true
        )
    }

    var body: some View {
        NavigationStack {
            WorkDetailView(work: work, api: api, externalSources: externalSources, originRoute: playerOriginRoute)
                .environment(\.sourceRequestContext, requestContext)
        }
        .modalMiniPlayer()
        .overlay { FloatingPanelHost() }
        .environment(floatingPanel)
        .environment(\.transparentHeaderContext, .screen)
        .preference(key: PlayerDetailInteractiveDismissAllowedKey.self, value: !floatingPanel.isPresented)
    }
}

private struct PlayerToastItem: Equatable {
    let message: String
    let iconName: String?
}

private struct PlayerErrorToastWatcher: View {
    let player: AudioPlayerService
    let onToast: (String) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: player.error) { _, message in
                guard let message else { return }
                onToast(message)
            }
    }
}
