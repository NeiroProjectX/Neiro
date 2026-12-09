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
    var isPresented: Bool {
        queue || sleepTimer || audioEffects || subtitles || audioChapters != nil || workDetail != nil || shareURL != nil || menuPanel || posterExport
    }
}

/// 播放器详情请求绑定会话作品与来源，异步结果只有仍属于当前作品时才能登记。
struct PlayerWorkRequest: Hashable {
    let workID: Int
    let sourceMount: SourceMountIdentity?
    let isExternalSource: Bool
    let retryRevision: UInt64

    init?(track: AudioTrack?, retryRevision: UInt64 = 0) {
        guard let track, let workID = track.workId else { return nil }
        self.workID = workID
        self.sourceMount = track.sourceMount
        self.isExternalSource = track.mediaRoute.isExternal || track.sourceMount != nil
        self.retryRevision = retryRevision
    }

    func matches(_ work: Work) -> Bool {
        guard work.id == workID else { return false }
        if isExternalSource {
            guard let sourceMount else { return false }
            return work.sourceMount?.identityKey == sourceMount.identityKey
        }
        return work.sourceMount == nil
    }

    @MainActor
    func load(api: AsmrAPI?, externalSources: ExternalSourceRegistry,
              isCurrent: () -> Bool) async throws -> Work {
        try Task.checkCancellation()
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
        let loaded = try await api.getWork(id: workID)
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
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var backgroundImageLoader = ImageLoader()
    @State private var detailArtworkSource = PlayerDetailArtworkEndpoint()
    /// 子层真正退出后才释放宿主，不能只依据呈现绑定已清空。
    @State private var children = PlayerChildPresentations()
    @State private var currentWork: Work?
    @State private var workLoadFailure: (request: PlayerWorkRequest, message: String)?
    @State private var workLoadRetryRevision: UInt64 = 0
    /// 缓存当前副标题（社团 ｜ 声优），用于重载期间展示。
    @State private var stickySubtitle: String?
    @State private var subtitleTrackID: String?
    @State private var artworkPalette: ArtworkPaletteSnapshot?
    @State private var edgeState: PlayerEdgeDragOwner = .idle
    @GestureState private var edgeGestureActive = false
    @State private var gestureGeneration: UInt64 = 0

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
    @AppStorage("neiro.player.showInlineSubtitle") private var showInlineSubtitle = false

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

    private var playerPrimary: Color {
        colorScheme == .dark ? NeiroTheme.mediaPrimary : NeiroTheme.textPrimary
    }

    private var playerSecondary: Color {
        colorScheme == .dark ? NeiroTheme.mediaSecondary : NeiroTheme.textSecondary
    }

    private var playerAccent: Color {
        guard colorScheme == .light else { return playerPrimary }
        return currentArtworkPalette.flatMap(\.lightAccent).map { Color($0) } ?? NeiroTheme.accentText
    }

    private var playerSecondaryAccent: Color {
        guard colorScheme == .light else { return playerPrimary }
        return currentArtworkPalette.flatMap(\.lightSecondaryAccent).map { Color($0) } ?? playerAccent
    }

    private var playerControlTint: Color {
        guard colorScheme == .light else { return playerSecondary }
        return currentArtworkPalette.flatMap(\.lightSecondaryAccent).map { Color($0) } ?? playerSecondary
    }

    private var artworkPaletteRequest: ArtworkPaletteRequestID {
        ArtworkPaletteRequestID(request: artworkRequest, loadedRequest: backgroundImageLoader.imageRequest,
                                image: backgroundImageLoader.image)
    }

    private var currentArtworkImage: UIImage? {
        artworkPaletteRequest.image == nil
            ? ExternalFallbackArtwork.image(for: player.currentTrack?.sourceMount)
            : backgroundImageLoader.image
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
            let bottom = max(bottomSafeArea, 10)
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

                ArtworkBackground(image: currentArtworkImage, palette: currentArtworkPalette)
                    .ignoresSafeArea()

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
                // 左缘 24pt 的右滑收起只装在第 0 页：功能页上的纵向手势应统一交由画布处理。
                if coordinator.phase == .expanded, !coordinator.isLyricsPresented,
                   coordinator.currentPageIndex == 0, coordinator.pagingProgress == 0 {
                    leftEdgePan(screenWidth: size.width,
                                topInset: top, headerH: metrics.headerHeight)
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
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(100)
                }
            }
            .frame(width: size.width, height: size.height)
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
                if phase != .expanded {
                    resetGestureOwners()
                } else if player.abLoopActive {
                    syncABLoopUIWithService()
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
            .onDisappear { resetGestureOwners() }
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
        guard let request else { return }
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

                NativePlayerMenuButton(
                    snapshot: menuSnapshot,
                    tint: playerControlTint,
                    onViewDetail: { presentCurrentWorkDetail() },
                    onViewChapters: {
                        children.audioChapters = SourceAudioChaptersRequest(work: currentWork,
                                                                           track: player.currentTrack)
                    },
                    onShare: { children.shareURL = $0 },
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
            WorkArtworkImage(url: coverURL,
                             isExternal: player.currentTrack?.mediaRoute.isExternal == true,
                             fallbackSourceMount: player.currentTrack?.sourceMount)
                .environment(\.sourceRequestContext, currentImageContext)
        }
    }


    // 打开歌词时仅复位手势归属，由调用方无动画归位；其他取消路径允许回弹。
    private func resetGestureOwners(restoreGeometry: Bool = true, animated: Bool = true) {
        gestureGeneration &+= 1
        edgeState = .idle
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
                            let effectiveX = max(0, w - Self.edgeActivationThreshold)
                            var transaction = Transaction()
                            transaction.animation = nil
                            withTransaction(transaction) {
                                coordinator.updateHorizontalDrag(
                                    dragWidth: effectiveX, screenWidth: screenWidth)
                            }
                        case .verticalActive:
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
                        defer { edgeState = .idle }
                        switch edgeState {
                        case .horizontalActive:
                            let effectiveX = max(
                                0, value.translation.width - Self.edgeActivationThreshold)
                            let effectivePredictedX = max(
                                0, value.predictedEndTranslation.width - Self.edgeActivationThreshold)
                            coordinator.endHorizontalDrag(
                                dragWidth: effectiveX,
                                screenWidth: screenWidth,
                                predictedWidth: effectivePredictedX)
                        case .verticalActive:
                            let effectiveY = PlayerVerticalDragMetrics.effectiveDisplacement(
                                value.translation.height)
                            let effectivePredictedY = PlayerVerticalDragMetrics.effectiveDisplacement(
                                value.predictedEndTranslation.height)
                            // 已认领的手势即使未达关闭阈值也须结束，让协调器完成回弹。
                            coordinator.endVerticalDrag(
                                effectiveY: effectiveY,
                                screenHeight: verticalDismissDistance,
                                effectivePredictedY: effectivePredictedY)
                        case .idle, .blocked:
                            break
                        }
                    }
            )
    }

    private func artwork(metrics: PlayerLayoutMetrics) -> some View {
        PlayerDetailArtworkHost(endpoint: detailArtworkSource, workID: currentWorkId, url: coverURL,
                                cornerRadius: 12,
                                backgroundColor: UIColor(colorScheme == .dark ? Color.black.opacity(0.18) : NeiroTheme.controlFill)) {
            WorkArtworkImage(url: coverURL, isExternal: player.currentTrack?.mediaRoute.isExternal == true,
                             fallbackSourceMount: player.currentTrack?.sourceMount,
                             onLoadedImage: { url, image in
                // 同一实例交给迷你头栏复用，避免同图二次解码、发糊与外源 Referer 缺失。
                detailArtworkSource.receive(image, from: url)
                heroArtworkImage = image
            })
            .environment(\.sourceRequestContext, currentImageContext)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                presentCurrentWorkDetail()
            }
        }
            .frame(width: metrics.artworkMaxWidth, height: metrics.artworkMaxHeight)
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.26),
                    radius: colorScheme == .dark ? 16 : 18, y: colorScheme == .dark ? 8 : 10)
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
                    } else {
                        Color.clear
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: Self.abLoopScissorsSlotHeight)
                .allowsHitTesting(false)
                .padding(.trailing, 10)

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
                        player.setABLoopUserScrubbing(editing)
                    },
                    authoritativeSlice: player.abLoopSlice,
                    accentColor: colorScheme == .light ? playerSecondaryAccent : nil,
                    trackColor: colorScheme == .dark ? NeiroTheme.mediaPrimary : playerAccent,
                    bufferedProgress: player.bufferedProgress,
                    playedPalette: colorScheme == .dark ? .empty : player.playedPalette,
                    gestureResetID: player.abLoopStateRevision,
                    pendingEndpointRatio: abLoopPendingFirst,
                    onEndpointDragEnded: {
                        player.commitABLoopEndpointDrag()
                    }
                )
                .frame(width: metrics.width, height: 36)
                .offset(y: -8)

                HStack {
                    Text(formatTime(player.position))
                    Spacer()
                    Text("-" + formatTime(remaining))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(playerSecondary)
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
        let idleTint = colorScheme == .light
            ? NeiroTheme.textSecondary.opacity(0.75)
            : NeiroTheme.mediaSecondary.opacity(0.78)
        let themeTint: Color = colorScheme == .light
            ? NeiroTheme.accentText
            : NeiroTheme.accentCrimson

        switch abLoopUIState {
        case .idle:
            return AnyShapeStyle(idleTint)
        case .selectingFirst, .selectingSecond:
            return AnyShapeStyle(themeTint)
        case .looping:
            if colorScheme == .light {
                if let palette = currentArtworkPalette, let accent = palette.lightAccent {
                    if let secondary = palette.lightSecondaryAccent {
                        return AnyShapeStyle(LinearGradient(
                            colors: [Color(accent), Color(secondary)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ))
                    }
                    return AnyShapeStyle(Color(accent))
                }
                return AnyShapeStyle(playerAccent)
            } else {
                if let gradient = abLoopScissorsGradient {
                    return gradient
                }
                if let accent = currentArtworkPalette?.lightAccent {
                    return AnyShapeStyle(Color(accent))
                }
                return AnyShapeStyle(playerPrimary)
            }
        }
    }

    /// A-B 循环激活且有封面配色时在深色模式使用的渐变样式。
    private var abLoopScissorsGradient: AnyShapeStyle? {
        guard abLoopUIState != .idle, !player.playedPalette.colors.isEmpty else { return nil }
        let stops = ArtworkColorExtractor.shared.playedGradientStops(player.playedPalette)
        guard !stops.isEmpty else { return nil }
        return AnyShapeStyle(LinearGradient(stops: stops, startPoint: .topLeading,
                                            endPoint: .bottomTrailing))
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

        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.prepare()
        generator.impactOccurred()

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

        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.prepare()
        generator.impactOccurred()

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


    private func controls(metrics: PlayerLayoutMetrics) -> some View {
        HStack {
            transportButton("backward.fill", symbolSize: 24, touch: 48,
                            accessibilityLabel: "上一首") { player.playPrevious() }
            Spacer()
            transportButton("gobackward.5", symbolSize: 30, touch: 52,
                            accessibilityLabel: "快退") { player.skip(by: -5) }
            Spacer()
            Button { player.togglePlayPause() } label: {
                Image(systemName: player.showsPauseControl ? "pause.fill" : "play.fill")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
                    .frame(width: 72, height: 72)
                    .background {
                        Circle().fill(LinearGradient(
                            colors: [playerAccent, playerSecondaryAccent],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        ))
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.showsPauseControl ? LocalizedStringKey("暂停") : LocalizedStringKey("播放"))
            Spacer()
            transportButton("goforward.5", symbolSize: 30, touch: 52, tint: playerSecondaryAccent,
                            accessibilityLabel: "快进") { player.skip(by: 5) }
            Spacer()
            transportButton("forward.fill", symbolSize: 24, touch: 48, tint: playerSecondaryAccent,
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
                .tint(playerSecondaryAccent)
            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 20))
                .foregroundStyle(playerControlTint)
        }
        .frame(width: metrics.width)
    }

    private var volumeBinding: Binding<Float> {
        Binding(
            get: { player.volume },
            set: { player.setVolume($0) }
        )
    }

    private func footer(metrics: PlayerLayoutMetrics) -> some View {
        HStack(spacing: 0) {
            Button { cycleLoopMode() } label: {
                footerItem(systemName: player.loopMode.iconName, label: player.loopMode.label,
                           tint: colorScheme == .light ? playerAccent : playerSecondary)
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
                           tint: colorScheme == .light ? playerAccent : playerSecondary)
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
        }
        .frame(width: metrics.width)
    }

    /// label 为界面文案：用 `LocalizedStringKey` 才会查表；字面量调用点不受影响。
    private func footerItem(systemName: String, label: LocalizedStringKey,
                            tint: Color? = nil,
                            isSelected: Bool = false) -> some View {
        VStack(spacing: 4) {
            Image(systemName: systemName)
                .font(.system(size: 22))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 28, height: 26, alignment: .center)
            Text(label)
                .font(.caption2)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .center)
                .allowsTightening(true)
                .minimumScaleFactor(0.75)
        }
        .foregroundStyle(isSelected ? playerAccent : (tint ?? playerControlTint))
    }


    private func extractArtworkColor() async {
        let request = artworkPaletteRequest
        guard let image = currentArtworkImage else {
            artworkPalette = nil
            return
        }
        let palette = await ArtworkColorExtractor.shared.palette(from: image)
        guard !Task.isCancelled, request == artworkPaletteRequest else { return }
        withAnimation(reduceMotion || coordinator.isAnimating ? nil : .easeInOut(duration: 0.35)) {
            artworkPalette = palette.map { ArtworkPaletteSnapshot(request: request, colors: $0) }
        }
    }


    private var coverURL: URL? {
        guard let track = player.currentTrack,
              let s = track.artworkUrl, !s.isEmpty else { return nil }
        return URL(string: s)
    }

    private var currentImageContext: SourceRequestContext {
        player.currentTrack?.imageRequestContext ?? .asmrOne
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
            return (colorScheme == .light ? playerControlTint : playerPrimary).opacity(0.3)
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
        PlayerMenuSnapshot.current(track: player.currentTrack, work: currentWork,
                                   detailLoadError: currentWorkError)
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
        guard let api else { return }
        if currentWorkRequest?.isExternalSource == true, currentWorkError != nil {
            workLoadRetryRevision &+= 1
            return
        }
        guard let work = currentWork, currentWorkRequest?.matches(work) == true else { return }
        children.workDetail = PlayerDetailRequest(
            work: work, artwork: detailArtworkSource.capture(workID: work.id, url: coverURL))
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
        footerHeight = 48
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
    var url: URL? { sourceRequest.url }

    init(request: SourceImageRequest, loadedRequest: SourceImageRequest?, image: UIImage?) {
        sourceRequest = request
        self.image = request.url != nil && loadedRequest == request ? image.map { ObjectIdentifier($0) } : nil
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

/// 深色保留封面模糊，浅色使用调色板渐变；调用方需忽略安全区。
struct ArtworkBackground: View {
    let image: UIImage?
    let palette: ArtworkPalette?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width + 180
            let h = geo.size.height + 180
            ZStack {
                if colorScheme == .dark {
                    Color(red: 0.16, green: 0.16, blue: 0.17)
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: w, height: h)
                            .clipped()
                            .blur(radius: 60)
                    }
                    NeiroTheme.mediaScrim
                    LinearGradient(colors: [.black.opacity(0.05), .black.opacity(0.35)],
                                   startPoint: .top, endPoint: .bottom)
                } else if let palette {
                    LinearGradient(colors: [Color(palette.lightSurface), Color(palette.lightSecondarySurface)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    RadialGradient(colors: [.white.opacity(0.42), .clear], center: .center,
                                   startRadius: 0, endRadius: max(geo.size.width, geo.size.height) * 0.7)
                } else {
                    NeiroTheme.surface
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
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
    @State private var floatingPanel = FloatingPanelCoordinator()

    var body: some View {
        NavigationStack {
            WorkDetailView(work: work, api: api, externalSources: externalSources)
                .environment(\.sourceRequestContext, work.sourceMount == nil ? .asmrOne : .external)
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
