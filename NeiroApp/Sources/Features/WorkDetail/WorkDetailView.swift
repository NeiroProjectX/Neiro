import SwiftUI
import UIKit

/// 展示作品元数据、文件树与相关作品，协调播放和作品操作。
/// 根据宿主注入的迷你播放器环境安排导航与底部避让。
struct WorkDetailView: View {
    let work: Work
    let api: AsmrAPI
    private let externalSourceRegistry: ExternalSourceRegistry?
    private let originRoute: APIOriginRoute?
    private let onExternalEntitySelected: ((SourceEntityRef) -> Void)?
    private let onExternalKeywordSearch: ((ExternalKeywordFilter) -> Void)?

    @State private var vm: WorkDetailViewModel
    @AppStorage("mergeWorkMultiEditions")
    private var mergeWorkMultiEditions = false
    @State private var fileTreeOpacity: Double = 1.0
    @State private var isSwitchingEdition = false
    @State private var selectedExternalLanguage: ExternalSourceContentLanguage = .chinese
    @State private var listenedTrackHashes: Set<String> = []
    @AppStorage(TrackSelectionPolicy.audioFormatOrderStorageKey)
    private var storedAudioFormatOrder = TrackSelectionPolicy.defaultAudioFormatOrderStorageValue
    @AppStorage(TrackSelectionPolicy.preferNoSoundEffectsStorageKey)
    private var preferNoSoundEffects = false
    @AppStorage(TrackSelectionPolicy.preferLossyFormatsStorageKey)
    private var preferLossyFormats = false
    @AppStorage(TrackSelectionPolicy.preferSleepVersionStorageKey)
    private var preferSleepVersion = false
    @AppStorage(FileBrowserPreferencesKeys.hideSubtitles)
    private var defaultHideSubtitles = false
    @State private var subtitleVisibilityOverride: Bool? = nil
    @State private var showPosterExport = false
    @State private var pendingSharePosterURL: URL? = nil
    @State private var selectedTag: Tag?
    @State private var selectedVa: Va?
    @State private var selectedCircle: Work.Circle?
    /// 本地作品按名称在主站实体索引中解析出的社团、声优与标签，用于点击弹半屏主站作品页与挂载关联作品。
    @State private var localResolvedCircle: Work.Circle?
    @State private var localResolvedVAsByName: [String: Va] = [:]
    @State private var localResolvedTagsByName: [String: Tag] = [:]
    @State private var localEntityLookupTask: Task<Void, Never>?
    @State private var selectedExternalEntity: SourceEntityRef?
    @State private var showsSourceVerification = false
    @State private var reloadAfterSourceVerification = false
    @State private var selectedFile: TrackNode?
    @State private var localWorkUUID: UUID?
    @State private var filePlaybackErrorPresentationID: Int?
    @State private var filePlaybackRequestRevision = 0
    /// 文件树离线缓存选择；由本页持有，切换目录或懒加载重建文件树时不丢失。
    /// workID 由 `init` 按传入作品直接注入，使首帧起选中键即为合法身份。
    @State private var cacheSelection: WorkCacheSelectionState
    @Environment(\.dismiss) private var dismiss
    @Environment(PlayerPresentationCoordinator.self) private var playerCoordinator: PlayerPresentationCoordinator?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.playerDetailArtwork) private var playerDetailArtwork
    @Environment(AuthSession.self) private var auth
    @Environment(UserLibraryService.self) private var library
    @Environment(UserReviewService.self) private var review
    @Environment(WorkPlaylistMembershipService.self) private var playlistMembership
    @Environment(ResumePromptSettings.self) private var resumeSettings
    @Environment(SimilarWorksService.self) private var similarWorks
    @Environment(CreatorWorksService.self) private var creatorWorks
    /// 关闭的关联来源既不显示，也不发起请求。
    @Environment(RelatedWorksDisplaySettings.self) private var relatedDisplay
    @Environment(ExternalSourcesSettings.self) private var externalSourcesSettings: ExternalSourcesSettings?
    @Environment(\.checkpointStore) private var checkpointStore
    @Environment(\.playbackPersistenceStore) private var persistenceStore
    @Environment(ResumePromptCoordinator.self) private var resumeCoordinator
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(\.audioPrefetchCoordinator) private var prefetchCoordinator
    @Environment(\.audioDiskCache) private var audioDiskCache
    /// 跨页面缓存进度快照；文件行据此显示行尾状态，未注入时不渲染。
    @Environment(\.audioCacheProgressStore) private var cacheProgressStore
    @State private var showLoginPrompt = false
    @State private var showLoginFromDetail = false
    @State private var resumePresentationID: Int?
    @State private var tasteMatchScore: TasteMatchScore?
    @State private var isComputingTasteMatch = false
    @State private var showTasteMatchBreakdownSheet = false
    /// 同一详情生命周期不重复弹续播（本地防 .task 重入；全局指纹由 ResumePromptCoordinator 维护）。
    @State private var restoreShownInThisLifecycle = false
    /// 进入作品时若因播放会话活跃跳过续播检查，标记待会话结束时补做。
    @State private var restoreCheckDeferredForActiveSession = false
    /// 跳过续播检查时正在播放的作品 ID，避免为刚停止的当前作品重复提示。
    @State private var restoreDeferredPlayingWorkID: Int?
    /// 补做续播检查的任务；离开页面必须取消，否则它可能在别的页面弹出本作品的续播面板。
    @State private var restoreRetryTask: Task<Void, Never>?
    /// 进入详情页的时间戳。仅对早于此时间写入的断点展示续播提示。
    @State private var restoreCheckEntryDate = Date()
    /// 关联作品共用本地详情目标，避免改写根导航路径。
    @State private var selectedRelatedWork: Work?
    @State private var selectedAge: AgeWorksViewModel.Group?
    @State private var showSimilarList = false
    @State private var showCircleList = false
    @State private var showVoiceActorList = false
    @State private var relatedVoiceActorID: String?
    @State private var coverReloadToken = 0
    @State private var refreshDetailTask: Task<Void, Never>?
    @State private var detachedAccountController: CrossSiteWorkAccountController?
    @State private var detachedSimilarWorks: SimilarWorksService?
    @State private var detachedCreatorWorks: CreatorWorksService?
    private let player = AudioPlayerService.shared

    var body: some View {
        applyLifecycle(
            to: applySheets(
                to: applyNavigation(
                    to: mainScrollView
                )
            )
        )
    }

    private var mainScrollView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // 替代系统导航栏的 44pt 占位，封面初始位置保持在导航行下方。
                Color.clear.frame(height: TransparentHeaderStyle.compact.slotHeight)
                if showsUnindexedEmptyPage {
                    unindexedWorkStateView
                } else if showsStubFullPageError {
                    stubFullPageLoadErrorView
                } else {
                    if !isSelfHostedFileTreeOnlyMode && !(isStubWithoutCatalogMetadata && vm.isLoading) {
                        coverSection
                    }
                    if isRichExternalProvider {
                        NeiroSkeletonCrossfade(isLoading: isRichExternalSkeletonActive) {
                            richExternalContentSkeleton
                        } content: {
                            contentSection
                        }
                    } else {
                        contentSection
                    }
                }
            }
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .neiroSoftTopOverscroll()
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        // 返回按钮、RJ 标题与菜单共用中心行，避免系统工具栏独立布局造成垂直错位。
        .transparentHeader(.compact, detailNavigationTitle, onBack: { dismiss() }) {
            detailTopMenu
        }
    }

    private func applyNavigation(to content: some View) -> some View {
        content
            .navigationDestination(item: $selectedExternalEntity) { entity in
                ExternalSourcesView(initialEntity: entity)
                    .environment(\.sourceRequestContext, .external)
            }
            .navigationDestination(item: $selectedRelatedWork) { work in
                WorkDetailView(work: work, api: api, originRoute: originRoute)
            }
    }

    private func applyEntitySheets(to content: some View) -> some View {
        content
            .sheet(item: $selectedTag) { tag in
                EntityWorksSheetContainer(sourceRequestContext: detailSourceRequestContext) {
                    TagWorksView(tag: tag, api: api, isSheetPresentation: true, originRoute: originRoute)
                }
                .environment(\.isDetachedCrossSiteOrigin, isCrossSiteDetachedSession)
            }
            .sheet(item: $selectedVa) { va in
                EntityWorksSheetContainer(sourceRequestContext: detailSourceRequestContext) {
                    VaWorksView(va: va, api: api, isSheetPresentation: true, originRoute: originRoute)
                }
                .environment(\.isDetachedCrossSiteOrigin, isCrossSiteDetachedSession)
            }
            .sheet(item: $selectedCircle) { circle in
                EntityWorksSheetContainer(sourceRequestContext: detailSourceRequestContext) {
                    CircleWorksView(circle: circle, api: api, isSheetPresentation: true, originRoute: originRoute)
                }
                .environment(\.isDetachedCrossSiteOrigin, isCrossSiteDetachedSession)
            }
            .sheet(item: $selectedAge) { group in
                EntityWorksSheetContainer(sourceRequestContext: detailSourceRequestContext) {
                    AgeWorksView(group: group, api: api, isSheetPresentation: true, originRoute: originRoute)
                }
                .environment(\.isDetachedCrossSiteOrigin, isCrossSiteDetachedSession)
            }
    }

    private func applySheets(to content: some View) -> some View {
        applyEntitySheets(to: content)
            .sheet(item: $selectedFile) { node in
                let siblingGroup = vm.siblingVideoNodes(for: node)
                let queueTracks = vm.videoAudioOnlyPlaybackQueue(for: node)?.tracks ?? []
                let trackByKey = Dictionary(queueTracks.compactMap { tr -> (String, AudioTrack)? in
                    let key = tr.hash ?? tr.title
                    return (key, tr)
                }, uniquingKeysWith: { first, _ in first })
                let episodes = siblingGroup.nodes.map { candidate in
                    let tracking = trackByKey[candidate.hash ?? candidate.title]
                        ?? trackByKey[candidate.sourceTrackMount?.rawTrackKey ?? ""]
                    return NeiroVideoEpisode(
                        node: candidate,
                        sourcePageURL: previewSourcePageURL(for: candidate),
                        resolveMedia: previewMediaResolver(for: candidate),
                        trackingTrack: tracking
                    )
                }
                FilePreviewView(
                    node: node,
                    api: api,
                    resolveMedia: previewMediaResolver(for: node),
                    sourcePageURL: previewSourcePageURL(for: node),
                    videoEpisodes: episodes,
                    initialVideoEpisodeIndex: siblingGroup.startIndex,
                    onSwitchVideoToAudioOnly: { currentTime, epIndex in
                        let targetNode = siblingGroup.nodes.indices.contains(epIndex) ? siblingGroup.nodes[epIndex] : node
                        selectedFile = nil
                        playVideoAudioOnly(node: targetNode, seekTo: currentTime, expandFullScreen: true)
                    }
                )
                .neiroSheetSurface()
            }
            .onChange(of: showLoginPrompt) { _, isOn in
                guard isOn else { return }
                showLoginPrompt = false
                if usesDetachedOriginAccount, let detached = detachedAccountController {
                    if let serverID = detached.selfHostedServerID {
                        floatingPanel.present(LoginPromptFloatingCard(
                            message: "请登录当前自建服务器",
                            onLogin: {
                                floatingPanel.dismiss()
                                SelfHostedLoginPresenter.presentServerEditor(serverID: serverID)
                            },
                            onCancel: { floatingPanel.dismiss() }
                        ))
                    } else {
                        floatingPanel.present(LoginPromptFloatingCard(
                            message: "收藏需要登录 ASMR.ONE 账户",
                            onLogin: { floatingPanel.dismiss(); showLoginFromDetail = true },
                            onCancel: { floatingPanel.dismiss() }
                        ))
                    }
                } else if isSelfHostedEffectiveSession {
                    floatingPanel.present(LoginPromptFloatingCard(
                        message: "请登录当前自建服务器",
                        onLogin: {
                            floatingPanel.dismiss()
                            SelfHostedLoginPresenter.presentActiveServerEditor()
                        },
                        onCancel: { floatingPanel.dismiss() }
                    ))
                } else {
                    floatingPanel.present(LoginPromptFloatingCard(
                        message: "收藏需要登录 ASMR.ONE 账户",
                        onLogin: { floatingPanel.dismiss(); showLoginFromDetail = true },
                        onCancel: { floatingPanel.dismiss() }
                    ))
                }
            }
            .sheet(isPresented: $showLoginFromDetail) {
                LoginView()
            }
            .sheet(isPresented: $showsSourceVerification, onDismiss: {
                guard reloadAfterSourceVerification else { return }
                reloadAfterSourceVerification = false
                Task { await vm.load(refreshSource: true) }
            }) {
                if let url = vm.browserVerificationURL {
                    if HentaiAsmrVerificationSession.isSourceURL(url) {
                        HentaiAsmrVerificationView(url: url) {
                            reloadAfterSourceVerification = true
                        }
                    } else {
                        JapaneseAsmrVerificationView(url: url) {
                            reloadAfterSourceVerification = true
                        }
                    }
                }
            }
            // 关联作品在弹窗内部导航；操作路由使用弹窗本地悬浮层，避免被根窗口遮挡。
            .sheet(isPresented: $showSimilarList) { similarRelatedSheet }
            .sheet(isPresented: $showCircleList) { circleRelatedSheet }
            .sheet(isPresented: $showVoiceActorList) { voiceActorRelatedSheet }
            .sheet(isPresented: $showPosterExport, onDismiss: {
                if let url = pendingSharePosterURL {
                    pendingSharePosterURL = nil
                    ShareSheetPresenter.present(url: url)
                }
            }) {
                WorkPolaroidExportSheet(work: displayWork) { url in
                    pendingSharePosterURL = url
                    showPosterExport = false
                }
            }
            .sheet(isPresented: $showTasteMatchBreakdownSheet) {
                if !displayWork.isLocalImported, let match = tasteMatchScore {
                    TasteMatchBreakdownSheet(work: displayWork, match: match)
                }
            }
    }

    private func applyLifecycle(to content: some View) -> some View {
        applyRelatedLifecycle(
            to: applyWorkTaskLifecycle(
                to: applyNotificationAndPlayerObservers(to: content)
            )
        )
    }

    private func applyNotificationAndPlayerObservers(to content: some View) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .workTagsChanged)) { _ in
                refreshDetail()
            }
            .onReceive(NotificationCenter.default.publisher(for: .localAudioLibraryDidChange)) { _ in
                guard displayWork.isLocalImported else { return }
                let updated = localWorkUUID.flatMap { LocalAudioLibraryStore.shared.record(forLocalUUID: $0) }
                    ?? LocalAudioLibraryStore.shared.record(forWorkID: displayWork.id)
                if let updated {
                    vm.applyRematchedLocalRecord(updated)
                }
            }
            .onChange(of: player.isPlaying) { _, isPlaying in
                if isPlaying { dismissResumePrompt() }
                Task { await reloadListenedTrackHashes() }
            }
            .onChange(of: player.currentTrack) { _, _ in
                Task { await reloadListenedTrackHashes() }
            }
            .onChange(of: player.completedTrackRevision) { _, _ in
                Task { await reloadListenedTrackHashes() }
            }
            // 播放会话结束时触发延迟的续播检查。
            .onChange(of: player.isPlaybackSessionActive) { _, isActive in
                guard !isActive else { return }
                retryRestoreCheckpointIfIdle()
            }
            // 悬浮面板关闭后重试未完成的续播检查。
            .onChange(of: floatingPanel.isPresented) { _, isPresented in
                guard !isPresented else { return }
                retryRestoreCheckpointIfIdle()
            }
            .onChange(of: player.error) { _, message in
                guard player.currentTrack?.workId == displayWork.id,
                      let message else { return }
                presentFilePlaybackError(message)
            }
            .onChange(of: resumeSettings.askOnEnterWork) { _, enabled in
                if !enabled { dismissResumePrompt() }
            }
    }

    private func applyWorkTaskLifecycle(to content: some View) -> some View {
        content
            .task(id: vm.activeWorkID) {
                let entryWork = displayWork
                if entryWork.isLocalImported,
                   let record = LocalAudioLibraryStore.shared.record(forWorkID: entryWork.id) {
                    localWorkUUID = record.localUUID
                }
                let deferredStubCheck = isStubWithoutCatalogMetadata
                if deferredStubCheck {
                    if !vm.didAttemptLoad { await vm.load() }
                    guard !Task.isCancelled else { return }
                    guard !vm.isWorkNotFound, !vm.hasEmptyTreeLoadError else {
                        tasteMatchScore = nil
                        isComputingTasteMatch = false
                        return
                    }
                }
                let accountReadsAllowed = allowsAsmrAccountReads
                let detachedController = usesDetachedOriginAccount ? detachedAccountController : nil
                if let detachedController {
                    detachedController.hydrate(from: entryWork, auth: auth)
                } else if accountReadsAllowed {
                    review.hydrate(from: entryWork)
                }
                async let completeReviewTask: Void = ensureCompleteReviewOnEntry(
                    for: entryWork.id,
                    allowed: accountReadsAllowed,
                    detached: detachedController
                )
                async let initialTasteTask: Void = computeRealTasteMatchScore()
                if !deferredStubCheck && !vm.didAttemptLoad { await vm.load() }
                guard !Task.isCancelled else { return }
                if vm.isWorkNotFound {
                    tasteMatchScore = nil
                    isComputingTasteMatch = false
                    return
                }
                let targetWork = displayWork
                recordOriginWorkMetadata(targetWork, postRefreshNotification: false)
                dismissResumePrompt()
                restoreRetryTask?.cancel()
                restoreRetryTask = nil
                restoreShownInThisLifecycle = false
                restoreCheckDeferredForActiveSession = false
                restoreDeferredPlayingWorkID = nil
                restoreCheckEntryDate = Date()
                if let detachedController {
                    detachedController.hydrate(from: targetWork, auth: auth)
                } else if accountReadsAllowed {
                    review.hydrate(from: targetWork)
                }
                await checkRestoreCheckpoint()
                guard !Task.isCancelled else { return }
                // 元数据补全后复算一次契合度，同时收尾首轮并发任务。
                _ = await (completeReviewTask, initialTasteTask)
                if !Task.isCancelled,
                   targetWork.tags != entryWork.tags
                    || targetWork.vas != entryWork.vas
                    || targetWork.circle?.id != entryWork.circle?.id
                    || tasteMatchScore == nil {
                    await computeRealTasteMatchScore()
                }
            }
    }

    private func applyRelatedLifecycle(to content: some View) -> some View {
        content
            .onChange(of: vm.activeWorkID) { oldID, newID in
                guard oldID != newID else { return }
                selectedExternalLanguage = .chinese
                localResolvedCircle = nil
                localResolvedVAsByName = [:]
                localResolvedTagsByName = [:]
                localEntityLookupTask?.cancel()
                localEntityLookupTask = nil
                resetLocalCacheBannerState()
                refreshDetailTask?.cancel()
                refreshDetailTask = nil
                coverReloadToken = 0
                tasteMatchScore = nil
                isComputingTasteMatch = false
                effectiveCreatorWorks.cancel(workID: oldID)
                effectiveSimilarWorks.cancel(workID: oldID)
            }
            .task(id: localMainSiteResolutionKey) {
                guard displayWork.isLocalImported else { return }
                localResolvedCircle = nil
                localResolvedVAsByName = [:]
                localResolvedTagsByName = [:]
                await LocalAudioLibraryStore.shared.backfillMissingDurationsIfNeeded(workID: displayWork.id)
                await LocalAudioLibraryStore.shared.backfillMissingDLsiteMetadataIfNeeded(workID: displayWork.id)
                guard !APIClient.isPureOfflineMode else { return }
                let resolved = await LocalMainSiteDirectoryCache.shared.resolve(
                    circleName: displayCircle,
                    vaNames: (displayWork.vas ?? []).map(\.name),
                    tagNames: displayWork.visibleTags.map(\.name),
                    api: api
                )
                guard !Task.isCancelled else { return }
                localResolvedCircle = resolved.circle
                localResolvedVAsByName = resolved.vasByName
                localResolvedTagsByName = resolved.tagsByName
            }
            .task(id: "\(displayWork.id)|listened") {
                await reloadListenedTrackHashes()
            }
            .task(id: favouriteTaskKey) {
                if usesDetachedOriginAccount, let detached = detachedAccountController {
                    await detached.loadFavouriteAndMembership(workID: displayWork.id, api: api, auth: auth)
                    return
                }
                guard allowsAsmrAccountReads else { return }
                if auth.isCloudAuthenticated {
                    await library.loadFavouriteStatus(workID: displayWork.id)
                }
            }
            .task(id: "\(displayWork.id)|similar|\(relatedDisplay.showSimilarWorks)|\(allowsRelatedWorks)|\(isCrossSiteDetachedSession)|\(SelfHostedServerStore.shared.switchRevision)") {
                guard allowsRelatedWorks else { return }
                let workID = displayWork.id
                guard relatedDisplay.showSimilarWorks else { return }
                let st = effectiveSimilarWorks.state(for: workID)
                if st.state == .idle { await effectiveSimilarWorks.loadFirst(workID: workID, excludeWorkID: workID) }
            }
            // 加载键包含规范化的社团与声优标识，使详情补全元数据或本地作品解析出主站实体后能重新请求关联作品。
            // 关闭的来源不参与请求或加载键变化。
            .task(id: "\(RelatedWorksPresenter.creatorTaskKey(workID: displayWork.id, showCircle: relatedDisplay.showCircleWorks, showVA: relatedDisplay.showVoiceActorWorks, circleId: effectiveCreatorCircleID, vas: effectiveCreatorVAs))|\(isCrossSiteDetachedSession)|\(SelfHostedServerStore.shared.switchRevision)") {
                guard allowsCreatorWorks else { return }
                let workID = displayWork.id
                let showCircle = relatedDisplay.showCircleWorks
                let showVA = relatedDisplay.showVoiceActorWorks
                // 加载键变化先使旧请求失效，避免已关闭来源回写。
                effectiveCreatorWorks.cancel(workID: workID)
                guard showCircle || showVA else { return }
                let st = effectiveCreatorWorks.state(for: workID)
                let circleId = showCircle ? effectiveCreatorCircleID : nil
                let vas = showVA ? effectiveCreatorVAs : []
                guard RelatedWorksPresenter.creatorNeedsLoad(
                    st, circleId: circleId, vas: vas, showCircle: showCircle, showVA: showVA
                ) else { return }
                await effectiveCreatorWorks.load(workID: workID, circleId: circleId, vas: vas, excludeWorkID: workID)
            }
            .task(id: seriesTimelineExtractionKey) {
                await vm.refreshSeriesTimeline(
                    currentWork: displayWork,
                    circleWorks: seriesCandidateWorks,
                    enabled: allowsRelatedWorks && relatedDisplay.showSeriesTimeline
                )
            }
            .task(id: seriesCatalogLoadKey) {
                guard allowsRelatedWorks, relatedDisplay.showSeriesTimeline,
                      let circleID = displayWork.circleId, circleID > 0 else { return }
                guard vm.hasSeriesTitleSignal || vm.seriesTimelineGroup != nil else { return }
                guard !effectiveCreatorWorks.circleCatalog(for: circleID).isComplete else { return }
                await effectiveCreatorWorks.loadCompleteCircleCatalog(circleID: circleID)
            }
            .onChange(of: relatedDisplay.showSeriesTimeline) { _, isEnabled in
                guard !isEnabled, let circleID = displayWork.circleId else { return }
                effectiveCreatorWorks.cancelCircleCatalogLoading(circleID: circleID)
            }
            // 离页使关联请求代次失效，迟到响应不能覆盖返回时保留的分页状态。
            .onDisappear {
                filePlaybackRequestRevision += 1
                editionSwitchTask?.cancel()
                editionSwitchTask = nil
                isSwitchingEdition = false
                fileTreeOpacity = 1.0
                resetLocalCacheBannerState()
                refreshDetailTask?.cancel()
                refreshDetailTask = nil
                restoreRetryTask?.cancel()
                restoreRetryTask = nil
                localEntityLookupTask?.cancel()
                localEntityLookupTask = nil
                dismissResumePrompt()
                dismissFilePlaybackError()
                effectiveCreatorWorks.cancel(workID: displayWork.id)
                effectiveSimilarWorks.cancel(workID: displayWork.id)
                if let circleID = displayWork.circleId { effectiveCreatorWorks.cancelCircleCatalogLoading(circleID: circleID) }
                vm.cancelBackgroundEnrichment()
            }
    }

    init(work: Work, api: AsmrAPI, externalSources: ExternalSourceRegistry? = nil,
         originRoute: APIOriginRoute? = nil,
         onExternalEntitySelected: ((SourceEntityRef) -> Void)? = nil,
         onExternalKeywordSearch: ((ExternalKeywordFilter) -> Void)? = nil) {
        self.work = work
        self.api = api
        self.externalSourceRegistry = externalSources
        self.originRoute = originRoute
        self.onExternalEntitySelected = onExternalEntitySelected
        self.onExternalKeywordSearch = onExternalKeywordSearch
        _vm = State(initialValue: WorkDetailViewModel(work: work, api: api,
                                                      externalSources: externalSources,
                                                      originRoute: originRoute))
        _detachedAccountController = State(initialValue: originRoute.map {
            CrossSiteWorkAccountController(originRoute: $0)
        })
        _detachedSimilarWorks = State(initialValue: originRoute.map {
            SimilarWorksService(api: api, originRoute: $0)
        })
        _detachedCreatorWorks = State(initialValue: originRoute.map {
            CreatorWorksService(api: api, originRoute: $0)
        })
        // 主站作品按传入 id 直接绑定选择状态；外源作品不接入离线缓存，保持 workID 0 的占位。
        _cacheSelection = State(initialValue: WorkCacheSelectionState(
            workID: work.sourceMount == nil ? work.id : 0))
    }
    private var displayWork: Work { vm.work ?? work }

    /// 外源详情若含多语言文本视图（如 JASMR 的中/日/英），按当前选中语言实时映射，不改变本地 ID 或音轨。
    private var presentedExternalWork: Work {
        let base = displayWork
        guard let metadata = base.externalMetadata,
              let variant = metadata.resolvedVariant(for: selectedExternalLanguage) else {
            return base
        }
        return base.applyingExternalVariant(variant)
    }

    /// 离线预取进行中：用于禁用管理栏「开始」按钮并在面包屑栏显示「取消缓存」。
    @State private var isCachingTracks = false
    /// 缓存结束后的紧凑数据提示；nil 表示不显示。
    @State private var cacheResultText: String?
    @State private var cacheResultIsError = false
    /// 提示条自动消除任务；再次缓存、切作品或离页时取消旧任务。
    @State private var cacheResultDismissTask: Task<Void, Never>?
    /// 当前离线缓存批次任务；仅在显式取消或重启同页面批次时取消，离页后继续在后台完成。
    @State private var cacheTask: Task<Void, Never>?
    @State private var cacheTaskGeneration: UInt64 = 0
    /// 版本或系列作品切换任务；离页时取消以防迟到回写。
    @State private var editionSwitchTask: Task<Void, Never>?

    /// 重置当前详情页的本地缓存提示与忙碌视图态，不中止已在后台运行的下载批次。
    private func resetLocalCacheBannerState() {
        cacheTaskGeneration &+= 1
        isCachingTracks = false
        cacheResultDismissTask?.cancel()
        cacheResultDismissTask = nil
        cacheResultText = nil
        cacheResultIsError = false
    }

    /// 缓存对账任务标识：作品 ID 与文件树规模共同决定，切作品或树补齐都重新对账。
    /// 对账扫描是 detached 任务且不抛取消，`.task` 被取消时其 `await` 仍收敛并完成发布。
    private var cacheReconcileTaskKey: String { "\(displayWork.id)|\(vm.tracks.count)" }

    private var effectivePersistenceScopeKey: String? {
        if isSelfHostedEffectiveSession, let serverID = activeSelfHostedServerForMarking?.id {
            return AccountStorageScope.selfHostedAccountKey(serverID: serverID)
        }
        return player.hasBoundMountedStorageScope
            ? player.mountedOfficialAccountKeyForPersistence
            : auth.storageAccountKey
    }

    @MainActor
    private func reloadListenedTrackHashes() async {
        guard displayWork.sourceMount == nil else {
            listenedTrackHashes = []
            return
        }
        await player.waitForPendingPersistence()
        guard displayWork.sourceMount == nil else {
            listenedTrackHashes = []
            return
        }
        let targetScopeKey = effectivePersistenceScopeKey
        var merged: Set<String>
        if player.hasBoundMountedStorageScope,
           AudioPlayerService.normalizedScopeToken(targetScopeKey) != player.mountedStorageScopeToken {
            merged = await player.fetchListenedTrackHashes(workID: displayWork.id, forScopeKey: targetScopeKey)
        } else {
            merged = await persistenceStore?.fetchListenedTrackHashes(workID: displayWork.id) ?? []
        }
        // 自建目录播放把完播标记写入了独立目录账本；合并回作品详情页以双向一致展示「已听完」。
        if isSelfHostedEffectiveSession, let serverID = activeSelfHostedServerForMarking?.id {
            let serverTracks = ExternalPersonalLibraryStore.shared.allFileTreeTracks(scope: .selfHosted(serverID))
            for track in serverTracks where track.selfHostedWorkID == displayWork.id && track.hasCompletedPlayback {
                if !track.rawTrackKey.isEmpty {
                    merged.insert(track.rawTrackKey)
                }
                if let explicitHash = track.selfHostedTrackHash, !explicitHash.isEmpty {
                    merged.insert(explicitHash)
                }
            }
        }
        listenedTrackHashes = merged
    }

    /// 后台批量对账本作品全部音轨的清单状态，发布行尾进度快照。
    /// 逐行查盘会与播放读取争抢同一把缓存锁，故整批放入 detached 任务，只回传标识集合。
    @MainActor
    private func reconcileCacheProgress() async {
        guard allowsOfflineAudioCaching,
              let store = cacheProgressStore,
              let cache = audioDiskCache else { return }
        let workID = displayWork.id
        let keys = vm.tracks.flatMap { $0.flattenAudio() }.compactMap { node -> AudioCacheKey? in
            guard let rawHash = node.hash else { return nil }
            let hash = rawHash.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hash.isEmpty else { return nil }
            return AudioCacheKey(workId: workID, hash: hash)
        }
        guard !keys.isEmpty else { return }
        let (ready, anyPinned) = await cache.reconcileWorkTrackStatus(keys: keys)
        if anyPinned && !cacheSelection.pinned {
            cacheSelection.pinned = true
        }
        // 只替换本作品范围的键，避免窄范围对账抹掉其他作品已发布的就绪标记。
        store.publish(ready: ready, active: store.activeWorkIDs, scopedWorkIDs: [workID])
    }

    /// 提交离线缓存：把已选音轨组织成预取请求交给协调器，并同步锁定保留标记。
    /// 缺少前置条件或批次提前中止时经提示条给出可见原因，不做静默返回。
    @MainActor
    private func startCaching(keys: [AudioCacheKey], pinned: Bool, generation: UInt64) async {
        let targetWork = displayWork
        guard targetWork.sourceMount == nil, !targetWork.isLocalImported, !keys.isEmpty else {
            showCacheResult(message: NeiroLocalization.string("无法开始缓存"))
            return
        }
        guard let coordinator = prefetchCoordinator else {
            showCacheResult(message: NeiroLocalization.string("无法开始缓存"))
            return
        }
        // hash -> 节点：已选音轨的标题、时长与体积都取自文件树节点。
        let nodesByHash = Dictionary(vm.tracks
            .flatMap { $0.flattenAudio() }
            .compactMap { node -> (String, TrackNode)? in
                guard let rawHash = node.hash else { return nil }
                let hash = rawHash.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !hash.isEmpty else { return nil }
                return (hash, node)
            }, uniquingKeysWith: { first, _ in first })

        let snapshot = CachedWorkMetadataStore.shared.snapshot(for: targetWork.id)
        let trackMetadata = keys.compactMap { key -> CachedTrackMetadata? in
            guard let node = nodesByHash[key.hash] else { return nil }
            let existingProgress: Double?
            if let stored = snapshot?.tracks[key.hash] {
                existingProgress = stored.progress
            } else {
                existingProgress = 0
            }
            return CachedTrackMetadata(hash: key.hash,
                                       title: node.title,
                                       duration: node.duration,
                                       size: node.size.map { Int64($0) },
                                       progress: existingProgress)
        }
        guard !trackMetadata.isEmpty else {
            showCacheResult(message: NeiroLocalization.string("无法开始缓存"))
            return
        }

        let coverURLString = snapshot?.coverURLString
            ?? coverURL(type: "main")?.absoluteString ?? ""

        var requests: [AudioPrefetchRequest] = []
        for key in keys {
            // hash 形如 "workId/fileId"，主站流地址按两段拼装。
            let parts = key.hash.split(separator: "/")
            guard parts.count == 2,
                  let request = AudioPrefetchRequest(
                      key: key,
                      sourceURL: api.client.streamURL(workId: targetWork.id,
                                                      fileId: String(parts[1]),
                                                      baseURL: api.client.effectiveBaseURL(for: originRoute)),
                      workID: targetWork.id,
                      sourceID: targetWork.sourceId ?? "",
                      title: targetWork.title,
                      circleName: targetWork.circleTitle,
                      coverURLString: coverURLString,
                      tracks: trackMetadata,
                      pinRetained: pinned) else { continue }
            requests.append(request)
        }
        guard !requests.isEmpty else {
            showCacheResult(message: NeiroLocalization.string("无法开始缓存"))
            return
        }
        let validKeys = requests.map(\.key)
        if let cache = audioDiskCache {
            await cache.setUserRetained(keys: validKeys, retained: pinned)
        }
        let isSameActiveView = generation == cacheTaskGeneration && displayWork.id == targetWork.id
        guard !Task.isCancelled else { return }

        if isSameActiveView {
            isCachingTracks = true
        }
        defer {
            if generation == cacheTaskGeneration {
                isCachingTracks = false
            }
        }
        let priorHashes: Set<String> = snapshot.map { Set($0.tracks.keys) } ?? []
        let newlyAddedHashes = validKeys.map(\.hash).filter { !priorHashes.contains($0) }
        CachedWorkMetadataStore.shared.recordTracks(
            workID: targetWork.id,
            sourceID: targetWork.sourceId ?? "",
            title: targetWork.title,
            circleName: targetWork.circleTitle,
            coverURLString: coverURLString,
            tracks: trackMetadata
        )
        await AudioCacheProgressStore.shared.enqueue(keys: validKeys, workID: targetWork.id)
        if Task.isCancelled {
            AudioCacheProgressStore.shared.cleanupUnfinished(keys: validKeys, workID: targetWork.id)
            if !newlyAddedHashes.isEmpty {
                CachedWorkMetadataStore.shared.removeTracks(workID: targetWork.id, hashes: newlyAddedHashes)
            }
            return
        }
        let outcome = await coordinator.prefetch(workID: targetWork.id, requests: requests)

        // 以磁盘清单为准统计结果，不信任批次聚合终态。
        let cache = audioDiskCache
        let readyCount = await Task.detached(priority: .utility) { () -> Int in
            guard let cache else { return 0 }
            var count = 0
            for key in validKeys {
                if let manifest = try? cache.manifest(for: key), manifest.isFullyCached {
                    count += 1
                }
            }
            return count
        }.value

        // 批次被取消或 0 轨写入即中止时，清理尚未落盘字节的新增空条目，避免在展柜留下 0 字节无效条目。
        if (outcome == .workAborted && readyCount == 0) || outcome == .cancelled {
            if !newlyAddedHashes.isEmpty {
                let emptyHashes: [String]
                if let cache {
                    emptyHashes = await Task.detached(priority: .utility) {
                        newlyAddedHashes.filter { hash in
                            guard let key = AudioCacheKey(workId: targetWork.id, hash: hash),
                                  let manifest = try? cache.manifest(for: key) else {
                                return true
                            }
                            return manifest.cachedBytes <= 0 && !manifest.isFullyCached
                        }
                    }.value
                } else {
                    emptyHashes = newlyAddedHashes
                }
                if !emptyHashes.isEmpty {
                    CachedWorkMetadataStore.shared.removeTracks(workID: targetWork.id, hashes: emptyHashes)
                }
            }
        }

        if generation == cacheTaskGeneration, displayWork.id == targetWork.id {
            isCachingTracks = false
            await reconcileCacheProgress()
        }
        guard generation == cacheTaskGeneration, !Task.isCancelled, displayWork.id == targetWork.id else { return }
        if outcome == .cancelled { return }
        // 批次提前中止且 0 轨完成时给出原因；.workAborted 也来自非主站端点，故按低盘条件区分。
        if outcome == .workAborted, readyCount == 0 {
            let blockedMessage = await cacheStartBlockedMessage()
            guard generation == cacheTaskGeneration, !Task.isCancelled, displayWork.id == targetWork.id else { return }
            showCacheResult(message: blockedMessage)
            return
        }
        showCacheResult(ready: readyCount, total: validKeys.count)
    }

    /// `.workAborted` 的成因包含低盘熔断与非主站端点：仅空间未知或低于阈值时归因可用空间。
    @MainActor
    private func cacheStartBlockedMessage() async -> String {
        let cache = audioDiskCache
        let lowDisk = await Task.detached(priority: .utility) { () -> Bool in
            guard let cache else { return false }
            return cache.availableDiskBytes() == nil || cache.isLowDiskMode
        }.value
        return lowDisk
            ? NeiroLocalization.string("可用空间不足，未开始缓存")
            : NeiroLocalization.string("无法开始缓存")
    }

    /// 显示单条结果文案：未开始缓存的失败原因，无完成/未完成统计。
    private func showCacheResult(message: String) {
        presentCacheResult(message, isError: true)
    }

    /// 缓存结束后按完成与未完成轨数生成结果文案。
    private func showCacheResult(ready: Int, total: Int) {
        let text: String
        let isError: Bool
        if ready >= total {
            text = String(format: NeiroLocalization.string("%lld 轨 • 已缓存"), Int64(ready))
            isError = false
        } else {
            text = String(format: NeiroLocalization.string("%lld 轨 • 已缓存 · %lld 轨 • 未完成"),
                          Int64(ready), Int64(total - ready))
            isError = ready == 0
        }
        presentCacheResult(text, isError: isError)
    }

    /// 浮现紧凑数据提示条，并在数秒后自动消除。
    private func presentCacheResult(_ text: String, isError: Bool = false) {
        cacheResultDismissTask?.cancel()
        withAnimation(.easeInOut(duration: 0.18)) {
            cacheResultText = text
            cacheResultIsError = isError
        }
        cacheResultDismissTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.18)) {
                cacheResultText = nil
                cacheResultIsError = false
            }
        }
    }

    /// 自建服务器下仅对具备正式编目身份（DLsite/DMM 或带真实编目元数据的编号/经典 Kikoeru）开放完整详情页，其余纯目录与无元数据导入统一走纯文件树形态。
    nonisolated static func resolvesSelfHostedFileTreeOnlyMode(isSelfHosted: Bool, work: Work) -> Bool {
        isSelfHosted
            && work.sourceMount == nil
            && !work.isLocalImported
            && !work.hasFormalCatalogIdentity
    }

    /// 当前详情页的有效自建会话判定：若由播放器跨站带入了显式来源路由，则以其原始来源为准。
    private var isSelfHostedEffectiveSession: Bool {
        switch originRoute {
        case .official: return false
        case .selfHosted: return true
        case nil: return auth.isSelfHostedCloudSession
        }
    }

    private var isSelfHostedFileTreeOnlyMode: Bool {
        Self.resolvesSelfHostedFileTreeOnlyMode(isSelfHosted: isSelfHostedEffectiveSession, work: displayWork)
    }

    private var detailNavigationTitle: String {
        if let mount = displayWork.sourceMount,
           mount.providerID == ExternalSourceID.alistProvider,
           mount.instanceID == ExternalSourceID.alistGayInstance {
            return ExternalSourceID.displayName(for: ExternalSourceID.alistGay)
        }
        if isSelfHostedFileTreeOnlyMode {
            let sid = displayWork.sourceId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !sid.isEmpty { return sid }
            let trimmedTitle = displayWork.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedTitle.isEmpty { return trimmedTitle }
            if case .selfHosted(let routeOverride) = originRoute {
                return routeOverride.displayName
            }
            return SelfHostedServerStore.shared.activeServer?.displayName ?? NeiroLocalization.string("目录")
        }
        return displayWork.displayId
    }

    /// Moon 的无番号目录已经在导航中显示名称，正文保留真正不同的作品标题。
    private var showsBodyTitle: Bool {
        guard let mount = displayWork.sourceMount,
              mount.providerID == ExternalSourceID.alistProvider,
              mount.instanceID == ExternalSourceID.alistMoonInstance,
              (mount.catalogRJ ?? "").isEmpty,
              (displayWork.sourceId ?? "").isEmpty else { return true }
        return mount.presentedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            != displayWork.title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasVisibleMetadata: Bool {
        showsBodyTitle || showsCatalogMetadata || displayWork.externalMetadata?.hasContent == true
    }

    private var isStubWithoutCatalogMetadata: Bool {
        displayWork.sourceMount == nil
            && !displayWork.isLocalImported
            && !isSelfHostedFileTreeOnlyMode
            && !vm.hasLoadedDetailPayload
            && displayWork.circleId == nil
            && (displayWork.circleName ?? "").isEmpty
            && displayWork.circle == nil
            && (displayWork.vas ?? []).isEmpty
            && displayWork.visibleTags.isEmpty
            && displayWork.rateAverage2dp == nil
            && displayWork.rateCount == nil
            && displayWork.reviewCount == nil
            && displayWork.duration == nil
            && displayWork.dlCount == nil
            && displayWork.price == nil
            && displayWork.release == nil
            && displayWork.age == nil
            && displayWork.description == nil
            && displayWork.images == nil
    }

    private var showsUnindexedEmptyPage: Bool {
        vm.isWorkNotFound && displayWork.sourceMount == nil && !displayWork.isLocalImported
    }

    private var showsStubFullPageError: Bool {
        vm.hasEmptyTreeLoadError && !vm.isWorkNotFound && isStubWithoutCatalogMetadata
    }

    private var suppressesCatalogDecorations: Bool {
        showsUnindexedEmptyPage || showsStubFullPageError || (isStubWithoutCatalogMetadata && vm.isLoading)
    }

    /// 跨站切源后全局账户与推荐服务指向当前已选站点：此时隔离读写与相似/社团列表，避免跨站误读他服接口。
    private var isCrossSiteDetachedSession: Bool {
        originRoute?.isDetachedFromActiveSite(auth: auth) ?? false
    }

    /// 派生与当前详情页来源匹配的请求头上下文，覆盖主站、指定自建服与外部音源。
    private var detailSourceRequestContext: SourceRequestContext {
        if displayWork.sourceMount != nil { return .external }
        return originRoute?.sourceRequestContext ?? SelfHostedServerStore.shared.activeImageRequestContext
    }

    private var supportsOriginCloudAccountBar: Bool {
        displayWork.sourceMount == nil
            && !displayWork.isLocalImported
            && !isSelfHostedFileTreeOnlyMode
            && !suppressesCatalogDecorations
    }

    private var usesDetachedOriginAccount: Bool {
        supportsOriginCloudAccountBar && isCrossSiteDetachedSession && detachedAccountController != nil
    }

    private var showsOriginCloudAccountSection: Bool {
        allowsAsmrAccountReads || usesDetachedOriginAccount
    }

    private var isEffectiveOriginAuthenticated: Bool {
        if usesDetachedOriginAccount, let detached = detachedAccountController {
            return detached.isOriginAuthenticated(auth: auth)
        }
        return auth.isCloudAuthenticated
    }

    private var isEffectiveOriginVerifying: Bool {
        if usesDetachedOriginAccount, let detached = detachedAccountController {
            return detached.isVerifyingOrigin(auth: auth)
        }
        return auth.isVerifyingCloudSession
    }

    private var originStorageAccountKey: String? {
        switch originRoute {
        case .official:
            return auth.storageAccountKey
        case .selfHosted(let routeOverride):
            return AccountStorageScope.selfHostedAccountKey(serverID: routeOverride.serverID)
        case nil:
            return SelfHostedServerStore.shared.activeServer?.storageAccountKey ?? auth.storageAccountKey
        }
    }

    /// 外部音源、本地导入作品以及自建无番号目录作品均不读账户收藏/进度/评价接口；空壳或未收录作品同样跳过。
    private var allowsAsmrAccountReads: Bool {
        supportsOriginCloudAccountBar && !isCrossSiteDetachedSession
    }

    private var effectiveSimilarWorks: SimilarWorksService {
        isCrossSiteDetachedSession ? (detachedSimilarWorks ?? similarWorks) : similarWorks
    }

    private var effectiveCreatorWorks: CreatorWorksService {
        isCrossSiteDetachedSession ? (detachedCreatorWorks ?? creatorWorks) : creatorWorks
    }

    /// 外部音源、本地导入及自建服务器不请求主站语义相似推荐；空壳或未收录作品同样跳过，跨站回看仍沿用原始来源。
    private var allowsRelatedWorks: Bool {
        displayWork.sourceMount == nil
            && !displayWork.isLocalImported
            && !isSelfHostedEffectiveSession
            && !suppressesCatalogDecorations
    }
    /// 主站作品、自建编目作品与非纯离线态本地作品加载社团及声优关联作品，跨站回看沿用 `originRoute` 请求原站。
    private var allowsCreatorWorks: Bool {
        displayWork.sourceMount == nil
            && !isSelfHostedFileTreeOnlyMode
            && !suppressesCatalogDecorations
            && (!displayWork.isLocalImported || !APIClient.isPureOfflineMode)
    }

    private var effectiveCreatorCircleID: Int? {
        displayWork.circleId ?? (displayWork.isLocalImported ? localResolvedCircle?.id : nil)
    }

    private var effectiveCreatorVAs: [Va] {
        if displayWork.isLocalImported {
            return (displayWork.vas ?? []).compactMap { localResolvedVAsByName[$0.name] }
        }
        return displayWork.vas ?? []
    }

    private var localMainSiteResolutionKey: String {
        guard displayWork.isLocalImported else { return "none" }
        let vaKey = (displayWork.vas ?? []).map(\.name).joined(separator: ",")
        let tagKey = displayWork.visibleTags.map(\.name).joined(separator: ",")
        return "\(displayWork.id)|\(displayCircle)|\(vaKey)|\(tagKey)|\(APIClient.isPureOfflineMode)|\(SelfHostedServerStore.shared.switchRevision)"
    }

    /// 试听离线缓存仅对主站作品开放；本地导入作品与自建服务器不参与主站分块下载缓存。
    private var allowsOfflineAudioCaching: Bool {
        displayWork.sourceMount == nil && !displayWork.isLocalImported && !isSelfHostedEffectiveSession
    }

    private var isExternalWorkRemoved: Bool {
        guard let mount = displayWork.sourceMount else { return false }
        return ExternalPersonalLibraryStore.shared.webWorkRecord(for: mount.identityKey)?.isSourceRemoved == true
    }

    private var allowsLocalExternalActionBar: Bool {
        guard let mount = displayWork.sourceMount else { return false }
        return !ExternalSourceID.isDirectoryProvider(providerID: mount.providerID)
    }

    private var fileTreeMarkingContext: FileTreeTrackMarkingContext? {
        if let mount = displayWork.sourceMount,
           ExternalSourceID.isDirectoryProvider(providerID: mount.providerID) {
            return FileTreeTrackMarkingContext(
                scope: .external,
                providerID: mount.providerID,
                instanceID: mount.instanceID,
                twoLetterCode: ExternalSourceID.twoLetterCode(providerID: mount.providerID, instanceID: mount.instanceID),
                directoryPath: mount.rawWorkKey,
                rawWorkKey: mount.rawWorkKey,
                selfHostedWorkID: nil
            )
        }
        if isSelfHostedFileTreeOnlyMode,
           let server = activeSelfHostedServerForMarking {
            return FileTreeTrackMarkingContext(
                scope: .selfHosted(server.id),
                providerID: "selfhosted",
                instanceID: server.storageAccountKey,
                twoLetterCode: "自建",
                directoryPath: displayWork.title,
                rawWorkKey: displayWork.id > 0 ? String(displayWork.id) : displayWork.title,
                selfHostedWorkID: displayWork.id,
                artworkURLString: displayWork.id > 0 ? api.coverURL(workId: displayWork.id, type: "main", originRoute: originRoute).absoluteString : nil
            )
        }
        return nil
    }

    private var activeSelfHostedServerForMarking: SelfHostedServerProfile? {
        if case .selfHosted(let routeOverride) = originRoute {
            return SelfHostedServerStore.shared.servers.first { $0.id == routeOverride.serverID }
        }
        return SelfHostedServerStore.shared.activeServer
    }

    /// 主站与本地作品使用标准目录元数据区块；外部音源与自建无番号纯文件树不展示主站评分/价格等冗余区块。
    private var showsCatalogMetadata: Bool { displayWork.sourceMount == nil && !isSelfHostedFileTreeOnlyMode }

    private var audioFormatOrder: [String] {
        let useLossy = displayWork.sourceMount == nil && preferLossyFormats
        return TrackSelectionPolicy.effectiveAudioFormatOrder(
            storedValue: storedAudioFormatOrder,
            preferLossyFormats: useLossy
        )
    }

    /// 计算文件树的首选目录路径；目录型外部来源采用保守路径策略。
    private var preferredDirectoryPath: [Int] {
        guard !vm.loadsDirectoriesOnDemand else { return vm.conservativePreferredDirectoryPath() }
        return TrackSelectionPolicy.preferredDirectoryPath(
            in: vm.tracks, formatOrder: audioFormatOrder,
            preferNoSoundEffects: preferNoSoundEffects,
            preferSleepVersion: preferSleepVersion
        )
    }

    /// 为详情中的作品卡片路由菜单操作，登录在当前详情呈现。
    private var similarContextRouter: WorkContextActionRouter {
        WorkContextActionRouter(
            auth: auth,
            library: library,
            floatingPanel: floatingPanel,
            isDetachedOrigin: isCrossSiteDetachedSession,
            onLogin: { showLoginFromDetail = true }
        )
    }

    /// 未登录仍允许点击收藏以提示登录，恢复账户与写入期间禁用。
    private func similarFavouriteLabel(_ work: Work) -> (title: String, image: String, disabled: Bool) {
        let disabled = isCrossSiteDetachedSession || similarContextRouter.favouriteInProgress(for: work.id) || auth.isVerifyingCloudSession
        return (similarContextRouter.favouriteTitle(for: work.id),
                similarContextRouter.favouriteImage(for: work.id),
                disabled)
    }

    /// 使用弹窗传入的协调器与登录桥，避免操作面板被弹窗窗口遮挡。
    private func relatedRouter(panel: FloatingPanelCoordinator, onLogin: @escaping () -> Void) -> WorkContextActionRouter {
        WorkContextActionRouter(
            auth: auth,
            library: library,
            floatingPanel: panel,
            isDetachedOrigin: isCrossSiteDetachedSession,
            onLogin: onLogin
        )
    }

    private var favouriteTaskKey: String {
        let detachedIdentity = usesDetachedOriginAccount
            ? (detachedAccountController?.sessionIdentity(auth: auth) ?? "detached")
            : "active"
        return "\(displayWork.id)|\(showsOriginCloudAccountSection)|\(detachedIdentity)|\(auth.isCloudAuthenticated)|\(auth.effectiveCloudSessionRevision)|\(library.likedPlaylistId ?? "")"
    }

    private func progressAccessibilityValue(current: ReviewProgress?, completeness: ReviewSnapshot.Completeness?) -> String {
        if !isEffectiveOriginAuthenticated {
            return isEffectiveOriginVerifying ? "验证中" : "未登录"
        }
        if let current { return current.displayName }
        if completeness == .complete { return "未标记" }
        return "加载中"
    }

    /// 进度操作要求已登录且草稿完整，避免覆盖未加载的评价字段。
    private func progressMenu(workID: Int, current: ReviewProgress?) -> some View {
        NeiroCompactMenu {
            ForEach(ReviewProgress.allCases) { p in
                NeiroMenuButton(p.localizedKey, systemImage: p.iconName, isSelected: current == p) {
                    if usesDetachedOriginAccount, let detached = detachedAccountController {
                        Task { await detached.updateProgress(workID: workID, to: p, api: api, auth: auth) }
                    } else {
                        Task { await review.updateProgress(work: displayWork, to: p) }
                    }
                }
            }
            if current != nil {
                NeiroMenuButton("清除", systemImage: "xmark.circle", role: .destructive) {
                    if usesDetachedOriginAccount, let detached = detachedAccountController {
                        Task { await detached.updateProgress(workID: workID, to: nil, api: api, auth: auth) }
                    } else {
                        Task { await review.clearProgress(for: displayWork) }
                    }
                }
            }
        } label: {
            actionButtonLabel(
                icon: current?.iconName ?? "circle.dashed",
                text: current.map(\.localizedKey) ?? "标记",
                tinted: current != nil)
        }
    }

    @ViewBuilder
    private func actionButtonLabel(icon: String, text: LocalizedStringKey, tinted: Bool, progress: Bool = false) -> some View {
        VStack(spacing: 4) {
            NeiroSkeletonCrossfade(isLoading: progress) {
                NeiroSkeletonBlock(cornerRadius: 5)
                    .frame(width: 18, height: 18)
                    .frame(height: 20)
            } content: {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .frame(height: 20)
            }
            Text(text)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 44)
        .foregroundStyle(tinted ? NeiroTheme.accentText : NeiroTheme.textPrimary)
        .contentShape(Rectangle())
    }

    /// 无障碍评价状态遵循相同加载门禁，未验证的草稿不能读作“未评价”。
    private func reviewAccessibilityValue(snap: ReviewSnapshot?, loading: Bool, writing: Bool) -> String {
        if !isEffectiveOriginAuthenticated {
            return isEffectiveOriginVerifying ? "验证中" : "未登录"
        }
        if writing { return "保存中" }
        if loading { return "加载中" }
        if snap?.completeness != .complete { return "加载中" }
        if let r = snap?.rating, r > 0 { return "\(r) 星" }
        if let text = snap?.reviewText, !text.isEmpty { return "有评论" }
        return "未评价"
    }

    @ViewBuilder
    private func reviewStarsView(workID: Int, snap: ReviewSnapshot?, canRate: Bool, loading: Bool) -> some View {
        let showsStarsSkeleton = isEffectiveOriginAuthenticated && loading && (snap?.rating ?? 0) == 0
        NeiroSkeletonCrossfade(isLoading: showsStarsSkeleton) {
            NeiroSkeletonBlock(cornerRadius: 4)
                .frame(width: 86, height: 15)
                .frame(height: 20, alignment: .leading)
        } content: {
            if let r = snap?.rating, r > 0 {
                RatingStars(rating: Double(r), size: 15, interactive: canRate) { newRating in
                    quickRate(workID: workID, snap: snap, newRating: newRating)
                }
                .frame(height: 20, alignment: .leading)
                .allowsHitTesting(canRate)
                .opacity(canRate ? 1 : 0.6)
                .accessibilityHint("点击修改评分")
            } else if isEffectiveOriginAuthenticated {
                RatingStars(rating: 0, size: 15, interactive: canRate) { newRating in
                    quickRate(workID: workID, snap: snap, newRating: newRating)
                }
                .frame(height: 20, alignment: .leading)
                .allowsHitTesting(canRate)
                .opacity(canRate ? 1 : 0.6)
                .accessibilityHint("点击评分")
            }
        }
    }

    // MARK: - 本地断点恢复

    /// 判定是否允许呈现续播提示。要求处于非播放状态、未在当前生命周期呈现、已启用偏好且当前无悬浮面板。
    private var canPresentResumePrompt: Bool {
        !player.isPlaying && !player.wantsToPlay && resumeSettings.askOnEnterWork
            && !restoreShownInThisLifecycle && !vm.audioTracks.isEmpty
            && !floatingPanel.isPresented
    }

    /// 当播放会话转为空闲且先前检查被跳过时，执行延迟的续播检查。
    private func retryRestoreCheckpointIfIdle() {
        guard restoreCheckDeferredForActiveSession,
              !restoreShownInThisLifecycle, resumeSettings.askOnEnterWork,
              canPresentResumePrompt else { return }
        // 若先前播放的即为当前作品，不触发断点提示。
        guard restoreDeferredPlayingWorkID != displayWork.id else {
            restoreCheckDeferredForActiveSession = false
            restoreDeferredPlayingWorkID = nil
            return
        }
        restoreCheckDeferredForActiveSession = false
        restoreDeferredPlayingWorkID = nil
        restoreRetryTask?.cancel()
        restoreRetryTask = Task { await checkRestoreCheckpoint() }
    }

    private func checkRestoreCheckpoint() async {
        if let mount = displayWork.sourceMount {
            guard !ExternalSourceID.isDirectoryProvider(providerID: mount.providerID) else { return }
            guard canPresentResumePrompt else {
                if player.isPlaybackSessionActive {
                    restoreCheckDeferredForActiveSession = true
                    restoreDeferredPlayingWorkID = player.currentTrack?.workId
                }
                return
            }
            restoreCheckDeferredForActiveSession = false
            restoreDeferredPlayingWorkID = nil
            let workID = displayWork.id
            let mountIdentity = mount.identityKey
            let promptScopeKey = "external:\(mount.providerID):\(mount.instanceID)"
            await resumeCoordinator.requestPrompt(
                scopeKey: promptScopeKey,
                workID: workID,
                isEligible: { canPresentResumePrompt && displayWork.id == workID },
                fetchCheckpoint: {
                    guard let web = ExternalPersonalLibraryStore.shared.webWorkRecord(for: mountIdentity),
                          let playedAt = web.lastPlayedAt,
                          let pos = web.lastPosition else {
                        return nil
                    }
                    let dur = web.lastDuration ?? 0
                    let targetHash: String? = {
                        if let key = web.lastTrackKey,
                           let idx = vm.audioTracks.firstIndex(where: {
                               $0.sourceTrackRef?.rawTrackKey == key || $0.hash == key
                           }) {
                            return vm.audioTracks[idx].hash
                        }
                        if let key = web.lastTrackKey,
                           mount.providerID == ExternalSourceID.asmr18FansProvider {
                            let compatMatches = vm.audioTracks.filter {
                                Asmr18FansPageParser.isCompatibleTrackKey(
                                    $0.sourceTrackRef?.rawTrackKey ?? $0.hash ?? "",
                                    withRequestedKey: key
                                )
                            }
                            if compatMatches.count == 1 {
                                return compatMatches[0].hash
                            }
                        }
                        if let title = web.lastTrackTitle, !title.isEmpty {
                            let titleMatches = vm.audioTracks.enumerated().filter { $0.element.title == title }
                            if titleMatches.count == 1 {
                                return titleMatches[0].element.hash
                            }
                        }
                        return web.lastTrackKey
                    }()
                    guard let resolvedHash = targetHash, !resolvedHash.isEmpty else { return nil }
                    return PlaybackCheckpointRecord(
                        workID: workID,
                        trackHash: resolvedHash,
                        trackTitle: web.lastTrackTitle ?? "",
                        position: pos,
                        duration: dur,
                        queueIndex: 0,
                        updatedAt: playedAt
                    )
                },
                present: { checkpoint in
                    guard checkpoint.updatedAt < restoreCheckEntryDate else { return false }
                    guard let index = vm.audioTracks.firstIndex(where: { $0.hash == checkpoint.trackHash }),
                          passRestoreGates(checkpoint: checkpoint, index: index) else { return false }
                    return presentResumeFloatingPanel(checkpoint: checkpoint, scopeKey: promptScopeKey)
                }
            )
            return
        }
        guard canPresentResumePrompt else {
            // 记录因会话活跃跳过的检查及关联作品 ID。
            if player.isPlaybackSessionActive {
                restoreCheckDeferredForActiveSession = true
                restoreDeferredPlayingWorkID = player.currentTrack?.workId
            }
            return
        }
        let targetScopeKey = effectivePersistenceScopeKey
        let usesCrossSiteLookup = player.hasBoundMountedStorageScope
            && AudioPlayerService.normalizedScopeToken(targetScopeKey) != player.mountedStorageScopeToken
        guard usesCrossSiteLookup || checkpointStore != nil else { return }
        let store = checkpointStore
        restoreCheckDeferredForActiveSession = false
        restoreDeferredPlayingWorkID = nil
        let workID = displayWork.id
        let promptScopeKey = AudioPlayerService.normalizedScopeToken(targetScopeKey)
        await resumeCoordinator.requestPrompt(
            scopeKey: promptScopeKey,
            workID: workID,
            isEligible: { canPresentResumePrompt && displayWork.id == workID },
            fetchCheckpoint: {
                if usesCrossSiteLookup {
                    return await player.fetchLatestCheckpoint(workID: workID, forScopeKey: targetScopeKey)
                }
                return await store?.fetchLatest(workID: workID)
            },
            present: { checkpoint in
                // 仅对进入页面前的历史断点展示提示。
                guard checkpoint.updatedAt < restoreCheckEntryDate else { return false }
                guard let index = vm.audioTracks.firstIndex(where: { $0.hash == checkpoint.trackHash }),
                      passRestoreGates(checkpoint: checkpoint, index: index) else { return false }
                return presentResumeFloatingPanel(checkpoint: checkpoint, scopeKey: promptScopeKey)
            }
        )
    }

    /// 排除刚开始、接近结尾或时长显著变化的断点。
    private func passRestoreGates(checkpoint: PlaybackCheckpointRecord, index: Int) -> Bool {
        guard checkpoint.position >= 5 else { return false }
        guard checkpoint.duration <= 0 || checkpoint.duration - checkpoint.position > 10 else { return false }
        let track = vm.audioTracks[index]
        if let dur = track.duration, dur > 0, checkpoint.duration > 0 {
            let diff = abs(dur - checkpoint.duration)
            let threshold = max(10, checkpoint.duration * 0.05)
            if diff > threshold { return false }
        }
        return true
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    /// 回调只操作自己的呈现代次，不能关闭后来打开的其他面板。
    private func dismissResumePrompt() {
        guard let id = resumePresentationID else { return }
        floatingPanel.dismiss(ifCurrent: id)
        resumePresentationID = nil
    }

    private func presentResumeFloatingPanel(checkpoint: PlaybackCheckpointRecord, scopeKey: String = "") -> Bool {
        guard canPresentResumePrompt, !Task.isCancelled,
              let resumeQueue = vm.resumePlaybackQueue(trackHash: checkpoint.trackHash,
                                                       formatOrder: audioFormatOrder) else { return false }
        let restartTracks = vm.automaticPlaybackTracks(formatOrder: audioFormatOrder,
                                                      preferNoSoundEffects: preferNoSoundEffects,
                                                      preferSleepVersion: preferSleepVersion)
        let position = checkpoint.position
        let workID = checkpoint.workID
        let trackHash = checkpoint.trackHash
        let panel = floatingPanel
        let player = self.player
        panel.present(
            ResumeFloatingPanel(
                trackName: resumeQueue.tracks[resumeQueue.startIndex].title,
                position: position,
                duration: checkpoint.duration,
                formatTime: formatTime,
                onResume: {
                    guard !player.isPlaying, !Task.isCancelled, resumeSettings.askOnEnterWork,
                          let id = resumePresentationID, panel.currentPresentationID == id else { return }
                    dismissResumePrompt()
                    player.cacheWork(displayWork)
                    player.playQueue(resumeQueue.tracks, from: resumeQueue.startIndex, seekTo: position)
                },
                onRestart: {
                    guard !player.isPlaying, !Task.isCancelled, resumeSettings.askOnEnterWork,
                          let id = resumePresentationID, panel.currentPresentationID == id else { return }
                    dismissResumePrompt()
                    guard !restartTracks.isEmpty else {
                        presentFilePlaybackError()
                        return
                    }
                    resumeCoordinator.markHandled(scopeKey: scopeKey, workID: workID, trackHash: trackHash, position: 0)
                    player.cacheWork(displayWork)
                    player.playQueue(restartTracks, from: 0)
                },
                onCancel: { dismissResumePrompt() }
            )
        )
        resumePresentationID = panel.currentPresentationID
        restoreShownInThisLifecycle = resumePresentationID != nil
        return restoreShownInThisLifecycle
    }


/// 展示继续播放或从头播放的选择。
/// 遮罩由 `FloatingPanelHost` 统一提供，避免重复模糊底层详情。
struct ResumeFloatingPanel: View {
    let trackName: String
    let position: Double
    let duration: Double
    let formatTime: (Double) -> String
    let onResume: () -> Void
    let onRestart: () -> Void
    let onCancel: () -> Void

    private var progressFraction: Double {
        guard duration > 0 else { return 0 }
        return min(max(position / duration, 0), 1)
    }

    var body: some View {
        CompactFormPanel(title: NeiroLocalization.string("继续播放？"), onClose: onCancel) {
            VStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    if !trackName.isEmpty {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(FloatingPanelTheme.accent)
                                .padding(.top, 1)
                            Text(trackName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(FloatingPanelTheme.primaryText)
                                .multilineTextAlignment(.leading)
                                .lineLimit(2)
                        }
                    }

                    VStack(spacing: 6) {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(NeiroTheme.bufferNeutral)
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(NeiroTheme.accentCrimson)
                                    .frame(width: geo.size.width * progressFraction)
                            }
                        }
                        .frame(height: 4)
                        HStack {
                            Text(formatTime(position))
                            Spacer()
                            Text(duration > 0 ? formatTime(duration) : "--:--")
                        }
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(FloatingPanelTheme.tertiaryText)
                    }
                    .accessibilityLabel(String(
                        format: NeiroLocalization.string("已保存播放位置 %@，共 %@"),
                        formatTime(position),
                        duration > 0 ? formatTime(duration) : NeiroLocalization.string("未知")))
                }
                .padding(12)
                .background(
                    FloatingPanelTheme.fieldFill,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(FloatingPanelTheme.separator, lineWidth: 0.6)
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        restartButton
                        resumeButton
                    }
                    .frame(maxWidth: .infinity)
                    VStack(spacing: 8) {
                        resumeButton
                        restartButton
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private var resumeButton: some View {
        Button(action: onResume) {
            Text("继续播放")
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(CompactPrimaryActionStyle())
        .accessibilityLabel("继续播放，从上次位置 \(formatTime(position))")
    }

    private var restartButton: some View {
        Button(action: onRestart) {
            Text("从头播放")
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(CompactSecondaryActionStyle())
        .accessibilityLabel("从头播放")
    }
}


    /// 作品封面展示区；无封面时展示标准尺寸默认封面卡片，保持结构对称。
    @ViewBuilder
    private var coverSection: some View {
        let mainCover = coverURL(type: "main")
        let isTransitioningArtwork = coverReloadToken == 0 && (playerDetailArtwork.map {
            $0.workID == displayWork.id && $0.url == mainCover
        } ?? false)
        Group {
            if let artwork = playerDetailArtwork, isTransitioningArtwork {
                PlayerDetailArtworkHost(endpoint: artwork.destination, workID: displayWork.id,
                                        url: artwork.url, cornerRadius: 16,
                                        backgroundColor: .secondarySystemBackground) {
                    WorkArtworkImage(url: artwork.url, isExternal: displayWork.sourceMount != nil,
                                fallbackSourceMount: displayWork.sourceMount,
                                isSourceRemoved: isExternalWorkRemoved,
                                initialImage: RemoteImageSeed(url: artwork.url, image: artwork.image),
                                reloadToken: coverReloadToken)
                }
                .aspectRatio(4.0 / 3.0, contentMode: .fit)
            } else if isRichExternalProvider {
                NeiroSkeletonCrossfade(isLoading: isRichExternalSkeletonActive && mainCover == nil) {
                    NeiroSkeletonBlock(cornerRadius: 16)
                        .aspectRatio(4.0 / 3.0, contentMode: .fit)
                } content: {
                    Color(.secondarySystemBackground)
                        .aspectRatio(4.0 / 3.0, contentMode: .fit)
                        .overlay {
                            WorkArtworkImage(url: mainCover, isExternal: displayWork.sourceMount != nil,
                                             fallbackSourceMount: displayWork.sourceMount,
                                             isSourceRemoved: isExternalWorkRemoved,
                                             reloadToken: coverReloadToken)
                        }
                }
            } else if displayWork.isLocalImported {
                NeiroSkeletonCrossfade(isLoading: vm.isLoading && mainCover == nil) {
                    NeiroSkeletonBlock(cornerRadius: 16)
                        .aspectRatio(4.0 / 3.0, contentMode: .fit)
                } content: {
                    Color(.secondarySystemBackground)
                        .aspectRatio(4.0 / 3.0, contentMode: .fit)
                        .overlay {
                            WorkArtworkImage(url: mainCover, isExternal: false,
                                             fallbackSourceMount: nil,
                                             fallbackImage: ExternalFallbackArtwork.image(for: displayWork),
                                             reloadToken: coverReloadToken)
                        }
                }
            } else {
                Color(.secondarySystemBackground)
                    .aspectRatio(4.0 / 3.0, contentMode: .fit)
                    .overlay {
                        WorkArtworkImage(url: mainCover, isExternal: displayWork.sourceMount != nil,
                                         fallbackSourceMount: displayWork.sourceMount,
                                         isSourceRemoved: isExternalWorkRemoved,
                                         reloadToken: coverReloadToken)
                    }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }


    private var contentSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !suppressesCatalogDecorations, hasVisibleMetadata {
                metadataSection
                    .padding(.bottom, 12)
            }
            if !suppressesCatalogDecorations {
                tagsSection
                externalGenresSection
            }
            if (displayWork.sourceMount != nil || isSelfHostedFileTreeOnlyMode) && !vm.tracks.isEmpty {
                Divider()
                    .opacity(0.45)
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .padding(.bottom, 4)
            }
            fileBrowserSection
                .padding(.top, (displayWork.sourceMount == nil && !isSelfHostedFileTreeOnlyMode) ? 24 : 8)
            sourceAudioChaptersSection
            seriesTimelineSection
                .environment(\.isDetachedCrossSiteOrigin, isCrossSiteDetachedSession)
            relatedWorksSection
                .environment(\.isDetachedCrossSiteOrigin, isCrossSiteDetachedSession)
                .padding(.top, 4)
        }
        .padding(.top, 14)
    }


    private var metadataSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsBodyTitle {
                let shownTitle = displayWork.sourceMount == nil ? displayWork.title : presentedExternalWork.title
                if shownTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && vm.isLoading {
                    VStack(alignment: .leading, spacing: 8) {
                        NeiroSkeletonBlock(cornerRadius: 6)
                            .frame(maxWidth: .infinity)
                            .frame(height: 20)
                        NeiroSkeletonBlock(cornerRadius: 5)
                            .frame(width: 190, height: 16)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(shownTitle)
                        .font(.system(size: 17).weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .multilineTextAlignment(.leading)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .neiroMenuSourceAnchor()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .neiroWorkTitleContextMenu(title: shownTitle, sourceID: displayWork.sourceId)
                }
            }

            if showsCatalogMetadata {
                ratingRow

                if hasMetaRegionContent || vm.isLoading {
                    metaRegion
                }

                if hasPriceRegionItems || shouldShowEditionSwitcher || vm.isLoading {
                    priceRegion
                }
            } else if isRichExternalDetail, let metadata = presentedExternalWork.externalMetadata {
                externalRichRatingRow(metadata)
                externalRichCreatorsRow(metadata)
                externalRichPriceRow(metadata)
            } else if let metadata = presentedExternalWork.externalMetadata, metadata.hasContent {
                externalMetadataRow(metadata)
                externalCreatorsSection(metadata)
            }

            // 收藏、进度、评价：主站与编目自建按来源路由走对应站点的账户服务，外源网页作品直落本机外源账本。
            if showsOriginCloudAccountSection {
                personalActionBar

                if let err = effectiveFavouriteError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.dangerText)
                }

                reviewCompactCard
            } else if allowsLocalExternalActionBar {
                externalPersonalActionBar
            }
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var effectiveFavouriteError: String? {
        if usesDetachedOriginAccount { return detachedAccountController?.favouriteError }
        return library.toggleErrors[displayWork.id]
    }

    private func handleFavouriteTap(workID: Int) {
        if usesDetachedOriginAccount, let detached = detachedAccountController {
            if detached.isOriginAuthenticated(auth: auth) {
                Task { await detached.toggleFavourite(workID: workID, api: api, auth: auth) }
            } else if !detached.isVerifyingOrigin(auth: auth) {
                showLoginPrompt = true
            }
            return
        }
        if auth.isCloudAuthenticated {
            Task { await library.toggleFavourite(workID: workID) }
            return
        }
        if isSelfHostedEffectiveSession {
            showLoginPrompt = true
            return
        }
        switch auth.state {
        case .authenticating:
            return
        case .restoring:
            // 验证在途时忽略点击；离线保留凭据的终态引导重新验证，避免按钮可点却无响应。
            guard !auth.isVerifyingAccount else { return }
            showLoginPrompt = true
        case .loggedOut, .expired:
            showLoginPrompt = true
        case .authenticated:
            Task { await library.toggleFavourite(workID: workID) }
        }
    }

    /// VoiceOver 收藏状态，与加载/写入/错误状态保持一致。
    private func favouriteAccessibilityValue(isFav: Bool) -> String {
        let workID = displayWork.id
        if !isEffectiveOriginAuthenticated {
            return isEffectiveOriginVerifying ? "验证中" : "未登录"
        }
        if usesDetachedOriginAccount, let detached = detachedAccountController {
            if detached.favouriteLoading { return "加载中" }
            if detached.favouriteInFlight { return "更新中" }
            if detached.favouriteError != nil { return "操作失败，可重试" }
            return isFav ? "已收藏" : "未收藏"
        }
        if library.membershipLoading.contains(workID) { return "加载中" }
        if library.toggleInFlight.contains(workID) { return "更新中" }
        if library.toggleErrors[workID] != nil { return "操作失败，可重试" }
        return isFav ? "已收藏" : "未收藏"
    }

    private var personalActionBar: some View {
        HStack(spacing: 0) {
            favouriteActionButton
            Divider().frame(height: 28)
            statusActionButton
            Divider().frame(height: 28)
            playlistActionButton
        }
        .frame(minHeight: 44)
    }

    private var favouriteActionButton: some View {
        let workID = displayWork.id
        let isFav: Bool = if usesDetachedOriginAccount, let detached = detachedAccountController {
            detached.isFavourite ?? false
        } else {
            library.isFavourite(workID: workID) ?? false
        }
        let inFlight: Bool = usesDetachedOriginAccount
            ? (detachedAccountController?.favouriteInFlight ?? false)
            : library.toggleInFlight.contains(workID)
        let loading: Bool = usesDetachedOriginAccount
            ? (detachedAccountController?.favouriteLoading ?? false)
            : library.membershipLoading.contains(workID)
        let canTap = !isEffectiveOriginVerifying
        let disabled = !canTap || (isEffectiveOriginAuthenticated && (inFlight || loading))
        return Button {
            handleFavouriteTap(workID: workID)
        } label: {
            actionButtonLabel(
                icon: isFav ? "heart.fill" : "heart",
                text: isFav ? "已收藏" : "收藏",
                tinted: isFav,
                progress: (loading && isEffectiveOriginAuthenticated))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(isFav ? "取消收藏" : "收藏")
        .accessibilityValue(favouriteAccessibilityValue(isFav: isFav))
    }

    /// 只有完整草稿允许修改进度；未知状态可重试加载，不能当作默认进度写回。
    @ViewBuilder
    private var statusActionButton: some View {
        let workID = displayWork.id
        let snap: ReviewSnapshot? = usesDetachedOriginAccount
            ? detachedAccountController?.reviewSnapshot
            : review.snapshot(for: workID)
        let current = snap?.progress
        let completeness = snap?.completeness
        // 仅关注进度自身写入，避免编辑评语或打分时误触「更新中」。
        let writing: Bool = usesDetachedOriginAccount
            ? (detachedAccountController?.progressWriting ?? false)
            : review.progressWritingWorks.contains(workID)
        // 加载指示仅依赖在途请求；加载失败后草稿可能仍不完整，不能据此持续显示加载状态。
        let loading: Bool = usesDetachedOriginAccount
            ? (detachedAccountController?.reviewLoading ?? false)
            : review.loadingWorks.contains(workID)
        let hasError: Bool = usesDetachedOriginAccount
            ? (detachedAccountController?.reviewError != nil)
            : (review.errors[workID] != nil)
        if !isEffectiveOriginAuthenticated {
            if isEffectiveOriginVerifying {
                actionButtonLabel(icon: "circle.dashed", text: "验证中", tinted: false)
                    .accessibilityLabel("作品状态")
                    .accessibilityValue("验证中")
            } else {
                Button { showLoginPrompt = true } label: {
                    actionButtonLabel(icon: "person.crop.circle.badge.questionmark", text: "登录", tinted: false)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("作品状态")
                .accessibilityValue("未登录")
            }
        } else if writing {
            actionButtonLabel(icon: "arrow.clockwise", text: "更新中", tinted: false, progress: true)
                .accessibilityLabel("作品状态")
                .accessibilityValue("更新中")
        } else if loading {
            if let current {
                actionButtonLabel(icon: current.iconName, text: current.localizedKey, tinted: true)
                    .opacity(0.65)
                    .accessibilityLabel("作品状态")
                    .accessibilityValue("加载中")
            } else {
                actionButtonLabel(icon: "arrow.clockwise", text: "加载中", tinted: false, progress: true)
                    .accessibilityLabel("作品状态")
                    .accessibilityValue("加载中")
            }
        } else if completeness == .complete {
            progressMenu(workID: workID, current: current)
                .accessibilityLabel("作品状态")
                .accessibilityValue(progressAccessibilityValue(current: current, completeness: completeness))
        } else if hasError {
            // 失败反馈收口在状态按钮本身，不在评价区下方额外堆叠错误提示。
            Button {
                if usesDetachedOriginAccount, let detached = detachedAccountController {
                    Task { await detached.retryCompleteReview(workID: workID, api: api, auth: auth) }
                } else {
                    Task { await review.retryCompleteReview(for: workID) }
                }
            } label: {
                actionButtonLabel(icon: "arrow.clockwise", text: "状态失败", tinted: false)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("作品状态")
            .accessibilityValue("状态失败，点击重试")
        } else {
            // 草稿不完整时只允许重试加载，不能写入进度。
            Button {
                if usesDetachedOriginAccount, let detached = detachedAccountController {
                    Task { await detached.ensureCompleteReview(workID: workID, api: api, auth: auth) }
                } else {
                    Task { await review.ensureCompleteReview(for: workID) }
                }
            } label: {
                actionButtonLabel(icon: "arrow.clockwise", text: "加载状态", tinted: false)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("作品状态")
            .accessibilityValue("加载中，点击重试")
        }
    }

    /// 展示作品是否已加入非系统播放列表，避免把收藏与进度列表计入加入状态。
    private var playlistActionButton: some View {
        let workID = displayWork.id
        let canTap = !isEffectiveOriginVerifying
        let joinedCount: Int = usesDetachedOriginAccount
            ? (detachedAccountController?.nonSystemPlaylistCount ?? 0)
            : playlistMembership.nonSystemMembershipCount(workID: workID)
        let labelText: LocalizedStringKey = joinedCount > 0 ? "已加入" : "列表"
        return Button {
            if isEffectiveOriginAuthenticated {
                if usesDetachedOriginAccount, let detached = detachedAccountController {
                    floatingPanel.presentSheet(
                        AddToPlaylistSheet(
                            workID: displayWork.id,
                            originRoute: detached.liveOriginRoute,
                            onDetachedMembershipChanged: { count in
                                detached.updatePlaylistMembershipCount(count)
                            }
                        ),
                        detents: [.medium, .large]
                    )
                } else {
                    floatingPanel.presentSheet(AddToPlaylistSheet(workID: displayWork.id), detents: [.medium, .large])
                }
            } else if canTap {
                showLoginPrompt = true
            }
        } label: {
            actionButtonLabel(
                icon: joinedCount > 0 ? "rectangle.stack.fill" : "rectangle.stack",
                text: labelText,
                tinted: joinedCount > 0)
        }
        .buttonStyle(.plain)
        .disabled(!canTap)
        .accessibilityLabel("加入播放列表")
        .accessibilityValue(isEffectiveOriginAuthenticated ? (joinedCount > 0 ? "已加入 \(joinedCount) 个列表" : "可添加") : "未登录")
    }

    @ViewBuilder
    private var externalPersonalActionBar: some View {
        if let mount = displayWork.sourceMount {
            let store = ExternalPersonalLibraryStore.shared
            let isFav = store.isWebWorkFavourite(displayWork)
            let progress = store.webWorkProgress(displayWork)
            let entryKey = LocalPersonalPlaylistEntry(
                kind: .webWork(identityKey: mount.identityKey),
                addedAt: Date()
            ).stableKey
            let joinedCount = store.playlistMembershipCount(for: entryKey, scope: .external)
            HStack(spacing: 0) {
                Button {
                    store.toggleWebWorkFavourite(displayWork)
                    NeiroHaptics.impact(.light)
                } label: {
                    actionButtonLabel(
                        icon: isFav ? "heart.fill" : "heart",
                        text: isFav ? "已收藏" : "收藏",
                        tinted: isFav
                    )
                }
                .buttonStyle(.plain)

                Divider().frame(height: 28)

                NeiroCompactMenu {
                    ForEach(ReviewProgress.allCases) { p in
                        NeiroMenuButton(p.localizedKey, systemImage: p.iconName, isSelected: progress == p) {
                            store.setWebWorkProgress(p, for: displayWork)
                            NeiroHaptics.notification(.success)
                        }
                    }
                    if progress != nil {
                        NeiroMenuButton("清除", systemImage: "xmark.circle", role: .destructive) {
                            store.setWebWorkProgress(nil, for: displayWork)
                            NeiroHaptics.impact(.light)
                        }
                    }
                } label: {
                    actionButtonLabel(
                        icon: progress?.iconName ?? "circle.dashed",
                        text: progress?.localizedKey ?? "标记",
                        tinted: progress != nil
                    )
                }

                Divider().frame(height: 28)

                Button {
                    floatingPanel.presentSheet(
                        LocalPersonalAddToPlaylistSheet(
                            scope: .external,
                            entryKind: .webWork(identityKey: mount.identityKey),
                            ensurePersistedRecord: {
                                store.ensureWebWorkPersisted(displayWork)
                            }
                        ),
                        detents: [.medium, .large]
                    )
                } label: {
                    actionButtonLabel(
                        icon: joinedCount > 0 ? "rectangle.stack.fill" : "rectangle.stack",
                        text: joinedCount > 0 ? "已加入" : "列表",
                        tinted: joinedCount > 0
                    )
                }
                .buttonStyle(.plain)
            }
            .frame(minHeight: 44)
        }
    }

    // MARK: - 个人评价

    /// 展示可编辑评分与评论，评分写入保留快照中的评论和进度。
    private var reviewCompactCard: some View {
        let workID = displayWork.id
        let snap = usesDetachedOriginAccount
            ? detachedAccountController?.reviewSnapshot
            : review.snapshot(for: workID)
        let writingReview = usesDetachedOriginAccount
            ? (detachedAccountController?.reviewWriting ?? false)
            : review.reviewWritingWorks.contains(workID)
        let writingAny = usesDetachedOriginAccount
            ? (detachedAccountController?.isWritingAnyReview ?? false)
            : review.writingWorks.contains(workID)
        let loading = usesDetachedOriginAccount
            ? (detachedAccountController?.reviewLoading ?? false)
            : review.loadingWorks.contains(workID)
        let canRate = isEffectiveOriginAuthenticated && snap?.completeness == .complete && !writingAny && !loading
        return VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 6) {
                    Text("我的评价")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                    reviewStarsView(workID: workID, snap: snap, canRate: canRate, loading: loading)
                    reviewEditButton(workID: workID, snap: snap, writing: writingReview, loading: loading)
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .center, spacing: 6) {
                        Text("我的评价")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textPrimary)
                        Spacer(minLength: 0)
                        reviewEditButton(workID: workID, snap: snap, writing: writingReview, loading: loading)
                    }
                    reviewStarsView(workID: workID, snap: snap, canRate: canRate, loading: loading)
                }
            }
            if let text = snap?.reviewText,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 6)
        .accessibilityLabel("我的评价")
        .accessibilityValue(reviewAccessibilityValue(snap: snap, loading: loading, writing: writingReview))
    }

    /// 保存评分时保留完整草稿的评论与进度，失败回滚由服务处理。
    private func quickRate(workID: Int, snap: ReviewSnapshot?, newRating: Int) {
        guard isEffectiveOriginAuthenticated, snap?.completeness == .complete else { return }
        if usesDetachedOriginAccount, let detached = detachedAccountController {
            Task {
                _ = await detached.saveReview(
                    workID: workID,
                    rating: newRating,
                    reviewText: snap?.reviewText ?? "",
                    progress: snap?.progress,
                    api: api,
                    auth: auth
                )
            }
            return
        }
        Task {
            _ = await review.saveReview(
                workID: workID,
                rating: newRating,
                reviewText: snap?.reviewText ?? "",
                progress: snap?.progress
            )
        }
    }

    @ViewBuilder
    private func reviewEditButton(workID: Int, snap: ReviewSnapshot?, writing: Bool, loading: Bool) -> some View {
        if !isEffectiveOriginAuthenticated {
            if isEffectiveOriginVerifying {
                EmptyView()
            } else {
                Button {
                    showLoginPrompt = true
                } label: {
                    Text("登录")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                .foregroundStyle(NeiroTheme.accentText)
            }
        } else {
            // 仅初次完整草稿确认期间展示与编辑按钮同高（44pt）的骨架，避免「标记」更新进度时联动闪烁或垂直跳动。
            NeiroSkeletonCrossfade(isLoading: loading) {
                NeiroSkeletonBlock(cornerRadius: 5)
                    .frame(width: 44, height: 16)
                    .frame(minWidth: 44, minHeight: 44)
            } content: {
                Button {
                    floatingPanel.presentSheet(
                        ReviewEditView(
                            workID: displayWork.id,
                            workTitle: displayWork.title,
                            detachedController: usesDetachedOriginAccount ? detachedAccountController : nil
                        ),
                        detents: [.height(215)]
                    )
                } label: {
                    HStack(alignment: .center, spacing: 4) {
                        Image(systemName: "square.and.pencil")
                        Text("编辑")
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(writing)
                .opacity(writing ? 0.55 : 1)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.accentText)
            }
        }
    }

    private func computeRealTasteMatchScore() async {
        guard showsCatalogMetadata, !displayWork.isLocalImported else {
            tasteMatchScore = nil
            isComputingTasteMatch = false
            return
        }
        isComputingTasteMatch = true
        defer { isComputingTasteMatch = false }
        let targetWork = displayWork
        let store = persistenceStore
        let isDetached = isCrossSiteDetachedSession
        let detachedScopeKey = originStorageAccountKey
        // 参照时刻取一次并在本次计算内复用，避免衰减系数在多次调用间漂移。
        let reference = Date()
        let computeTask = Task.detached(priority: .utility) { () -> TasteMatchScore? in
            let sessions: [ListeningSessionRecord]
            let preloadedMetadataByID: [Int: WorkTasteMetadata]?
            if isDetached {
                let loaded = await OriginScopedTasteDataLoader.load(scopeKey: detachedScopeKey, limit: 1000)
                sessions = loaded.sessions
                preloadedMetadataByID = loaded.metadataByID
            } else {
                sessions = await store?.fetchRecentSessions(limit: 1000) ?? []
                preloadedMetadataByID = nil
            }
            guard !Task.isCancelled else { return nil }
            let weights = TasteProfileScore.weightedSecondsByWork(
                sessions: sessions,
                referenceDate: reference
            )
            // activeDaysByWork / circleScores 与雷达页同源，保证两处契合度一致。
            let activeDays = TasteProfileScore.activeDaysByWork(sessions: sessions)
            guard !Task.isCancelled else { return nil }
            let workIDs = Set(weights.keys)
            let metadata: [WorkTasteMetadata]
            if let preloadedMetadataByID {
                metadata = workIDs.compactMap { preloadedMetadataByID[$0] }
            } else {
                metadata = await MainActor.run {
                    WorkMetadataSnapshotStore.shared.metadata(forWorkIDs: workIDs)
                }
            }
            guard !Task.isCancelled else { return nil }
            let circleScores = TasteProfileScore.circleScores(
                weightedSeconds: weights,
                metadata: metadata,
                activeDaysByWork: activeDays
            )
            return TasteProfileScore.matchScore(
                for: targetWork,
                metadata: metadata,
                weightedSeconds: weights,
                activeDaysByWork: activeDays,
                circleScores: circleScores
            )
        }
        let score = await withTaskCancellationHandler {
            await computeTask.value
        } onCancel: {
            computeTask.cancel()
        }
        guard !Task.isCancelled, displayWork.id == targetWork.id else { return }
        self.tasteMatchScore = score
    }

    private var ratingRow: some View {
        HStack(alignment: .center, spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ratingRowItems
                }
                .padding(.vertical, 2)
            }
            if showsCatalogMetadata && !displayWork.isLocalImported {
                if let match = tasteMatchScore {
                    Spacer(minLength: 8)
                    tasteMatchBadge(match: match)
                } else if isComputingTasteMatch || vm.isLoading {
                    Spacer(minLength: 8)
                    NeiroSkeletonBlock(cornerRadius: 5)
                        .frame(width: 68, height: 22)
                }
            }
        }
        .font(.subheadline)
        .foregroundStyle(NeiroTheme.textSecondary)
    }

    @ViewBuilder
    private var ratingRowItems: some View {
        if let rate = displayWork.rateAverage2dp, rate > 0 {
            HStack(spacing: 4) {
                Image(systemName: "star.fill")
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.starColor)
                Text(String(format: "%.1f", rate))
                if let count = displayWork.rateCount, count > 0 {
                    Text("(\(count))")
                        .foregroundStyle(NeiroTheme.textSecondary)
                }
            }
        } else if vm.isLoading {
            NeiroSkeletonBlock(cornerRadius: 4)
                .frame(width: 54, height: 15)
        }
        if let reviewCount = displayWork.reviewCount, reviewCount > 0 {
            Label("\(reviewCount)", systemImage: "text.bubble")
        }
        if let duration = displayWork.duration, duration > 0 {
            Label(formatDuration(duration), systemImage: "clock")
        } else if vm.isLoading {
            NeiroSkeletonBlock(cornerRadius: 4)
                .frame(width: 58, height: 15)
        }
        if let dl = displayWork.dlCount, dl > 0 {
            Label("\(dl)", systemImage: "arrow.down.circle")
                .accessibilityLabel("销量 \(dl)")
        } else if vm.isLoading {
            NeiroSkeletonBlock(cornerRadius: 4)
                .frame(width: 44, height: 15)
        }
        if displayWork.isLocalImported,
           let localRecord = LocalAudioLibraryStore.shared.record(forWorkID: displayWork.id),
           localRecord.totalBytes > 0 {
            Label(ByteCountFormatter.string(fromByteCount: localRecord.totalBytes, countStyle: .file),
                  systemImage: "internaldrive")
        }
    }

    private func tasteMatchBadge(match: TasteMatchScore) -> some View {
        Button {
            showTasteMatchBreakdownSheet = true
        } label: {
            // 契合度徽章，使用档位色描边与适配前景色，锁定于右边缘。
            let tierColor = TasteMatchTierColor.color(for: match.percent)
            let tierTextColor = NeiroTheme.readableTextColor(
                tierColor,
                on: [NeiroTheme.background, NeiroTheme.surface],
                isDark: colorScheme == .dark
            )
            HStack(spacing: 4) {
                Image(systemName: "sparkles")
                    .font(.caption2.weight(.semibold))
                Text(String(format: NeiroLocalization.string("契合 %lld%%"), match.percent))
                    .font(.caption.weight(.semibold).monospacedDigit())
            }
            .foregroundStyle(tierTextColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(tierColor.opacity(0.9), lineWidth: 0.9)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(format: NeiroLocalization.string("契合度：%lld%%"), match.percent))
        .accessibilityHint(NeiroLocalization.string("查看契合度详细分解"))
    }

    // MARK: - 创作者信息

    private var hasMetaRegionContent: Bool {
        displayCircleObj != nil || !displayCircle.isEmpty || !(displayWork.vas ?? []).isEmpty
    }

    @ViewBuilder
    private var metaRegion: some View {
        if hasMetaRegionContent {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    let vas = displayWork.vas ?? []
                    let effectiveCircle = displayCircleObj ?? (displayWork.isLocalImported ? localResolvedCircle : nil)
                    if let circle = effectiveCircle {
                        Text(circle.title)
                            .foregroundStyle(NeiroTheme.accentText)
                            .blockContextMenu(target: .circle(id: circle.id, name: circle.title),
                                              onOpen: { selectedCircle = circle })
                        if !vas.isEmpty { vaCircleSeparator }
                    } else if !displayCircle.isEmpty {
                        if displayWork.isLocalImported {
                            Text(displayCircle)
                                .foregroundStyle(NeiroTheme.accentText)
                                .blockContextMenu(target: .circle(id: nil, name: displayCircle),
                                                  onOpen: { openLocalCircle(named: displayCircle) })
                        } else {
                            Text(displayCircle)
                                .foregroundStyle(NeiroTheme.textSecondary)
                                .blockContextMenu(target: .circle(id: nil, name: displayCircle))
                        }
                        if !vas.isEmpty { vaCircleSeparator }
                    }
                    ForEach(Array(vas.enumerated()), id: \.element.id) { idx, va in
                        if idx > 0 { vaDotSeparator }
                        if displayWork.isLocalImported {
                            if let resolvedVA = localResolvedVAsByName[va.name] {
                                Text(va.name)
                                    .foregroundStyle(NeiroTheme.accentText)
                                    .blockContextMenu(target: .voiceActor(id: resolvedVA.blockingID, name: resolvedVA.name),
                                                      onOpen: { selectedVa = resolvedVA })
                            } else {
                                Text(va.name)
                                    .foregroundStyle(NeiroTheme.accentText)
                                    .blockContextMenu(target: .voiceActor(id: nil, name: va.name),
                                                      onOpen: { openLocalVA(named: va.name) })
                            }
                        } else {
                            Text(va.name)
                                .foregroundStyle(NeiroTheme.accentText)
                                .blockContextMenu(target: .voiceActor(id: va.blockingID, name: va.name),
                                                  onOpen: { selectedVa = va })
                        }
                    }
                }
                .font(.subheadline)
            }
        } else if vm.isLoading {
            HStack(spacing: 8) {
                NeiroSkeletonBlock(cornerRadius: 4).frame(width: 78, height: 15)
                NeiroSkeletonBlock(cornerRadius: 4).frame(width: 66, height: 15)
                Spacer(minLength: 0)
            }
        }
    }

    private var vaCircleSeparator: some View {
        Text(" ｜ ")
            .foregroundStyle(NeiroTheme.textTertiary)
            .padding(.horizontal, 2)
    }

    private var vaDotSeparator: some View {
        Text(" ∙ ")
            .foregroundStyle(NeiroTheme.textTertiary)
            .padding(.horizontal, 2)
    }

    private var metaSeparator: some View {
        Text(" · ")
            .foregroundStyle(NeiroTheme.textTertiary)
            .padding(.horizontal, 2)
    }

    // MARK: - 价格与分级

    private var priceRegion: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .center, spacing: 0) {
                if hasPriceRegionItems {
                    priceRegionItems
                    if shouldShowEditionSwitcher {
                        vaCircleSeparator
                    }
                } else if vm.isLoading {
                    HStack(spacing: 8) {
                        NeiroSkeletonBlock(cornerRadius: 4).frame(width: 66, height: 15)
                        NeiroSkeletonBlock(cornerRadius: 4).frame(width: 46, height: 15)
                        NeiroSkeletonBlock(cornerRadius: 4).frame(width: 34, height: 15)
                    }
                }
                if shouldShowEditionSwitcher {
                    editionSwitcherView
                }
                Spacer(minLength: 0)
            }
            .font(.subheadline)
        }
    }

    private var effectiveCatalogSourceURL: URL? {
        sourceURL ?? (displayWork.isLocalImported ? detailDLSiteURL : nil)
    }

    private var hasPriceRegionItems: Bool {
        (displayWork.price != nil && (displayWork.price ?? 0) > 0)
            || effectiveCatalogSourceURL != nil
            || ageGroup != nil
    }

    private var shouldShowEditionSwitcher: Bool {
        mergeWorkMultiEditions && displayWork.sourceMount == nil && !displayWork.isLocalImported && vm.editionsState != nil
    }

    @ViewBuilder
    private var editionSwitcherView: some View {
        if let editions = vm.editionsState {
            HStack(spacing: 0) {
                ForEach(Array(editions.items.enumerated()), id: \.element.id) { index, item in
                    if index > 0 {
                        Text(" • ")
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .padding(.horizontal, 2)
                    }
                    let isSelected = editions.activeKind == item.kind
                    Button {
                        guard !isSelected else { return }
                        handleEditionSwitch(to: item.workID)
                    } label: {
                        Text(NeiroLocalization.string(item.kind.localizationKey))
                            .font(.subheadline.weight(isSelected ? .bold : .regular))
                            .foregroundStyle(isSelected ? NeiroTheme.accentText : NeiroTheme.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func handleEditionSwitch(to targetID: Int) {
        performWorkSwitch(to: targetID, isSeriesSwitch: false, fadeDuration: 0.15)
    }

    private func performWorkSwitch(to targetID: Int, isSeriesSwitch: Bool, fadeDuration: Double) {
        guard !isSwitchingEdition, targetID != displayWork.id else { return }
        isSwitchingEdition = true
        editionSwitchTask?.cancel()
        let sleepNanos = UInt64(fadeDuration * 1_000_000_000)
        editionSwitchTask = Task {
            defer {
                isSwitchingEdition = false
                if fileTreeOpacity < 1.0 {
                    withAnimation(.easeInOut(duration: fadeDuration)) {
                        fileTreeOpacity = 1.0
                    }
                }
            }
            withAnimation(.easeInOut(duration: fadeDuration)) {
                fileTreeOpacity = 0.0
            }
            try? await Task.sleep(nanoseconds: sleepNanos)
            guard !Task.isCancelled else { return }
            if isSeriesSwitch {
                _ = await vm.loadSeriesWork(id: targetID)
            } else {
                _ = await vm.loadEdition(id: targetID)
            }
        }
    }

    /// 仅为存在的后续项目添加分隔符，避免缺少价格或链接时留下尾部分隔。
    @ViewBuilder
    private var priceRegionItems: some View {
        let dlURL = effectiveCatalogSourceURL
        if let price = displayWork.price, price > 0 {
            Text("\(price) JPY")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.accentText)
                .fixedSize(horizontal: true, vertical: false)
            if dlURL != nil || ageGroup != nil { metaSeparator }
        }
        if let url = dlURL {
            Link(destination: url) {
                Text(url.host?.contains("dmm.co.jp") == true ? "DMM" : "DLsite")
                    .foregroundStyle(NeiroTheme.accentText)
            }
            if ageGroup != nil { metaSeparator }
        }
        if let group = ageGroup {
            if displayWork.isLocalImported && APIClient.isPureOfflineMode {
                Text(group.displayLabel)
                    .foregroundStyle(NeiroTheme.accentText)
            } else {
                Button {
                    selectedAge = group
                } label: {
                    Text(group.displayLabel)
                        .foregroundStyle(NeiroTheme.accentText)
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// 分级映射由 AgeWorksViewModel.Group 维护；未知分级不显示，也不推断默认值。
    private var ageGroup: AgeWorksViewModel.Group? {
        AgeWorksViewModel.Group(from: displayWork.age)
    }

    // MARK: - 标签

    private var isRichExternalProvider: Bool {
        guard let providerID = displayWork.sourceMount?.providerID else { return false }
        return ExternalSourceID.usesRichCatalogPresentation(providerID: providerID)
    }

    private var isRichExternalSkeletonActive: Bool {
        isRichExternalProvider && vm.isLoading && vm.error == nil
    }

    private var isRichExternalDetail: Bool {
        guard isRichExternalProvider,
              let metadata = displayWork.externalMetadata else {
            return false
        }
        return metadata.hasRichCatalogFields || metadata.updatedDate == nil
    }

    @ViewBuilder
    private var richExternalContentSkeleton: some View {
        let providerID = displayWork.sourceMount?.providerID
        let titleLines = RichExternalMetadataSkeleton.estimatedTitleLineCount(for: presentedExternalWork.title)
        VStack(alignment: .leading, spacing: 0) {
            RichExternalMetadataSkeleton(
                showsLanguageSlots: providerID == ExternalSourceID.jasmrProvider,
                showsPersonalActionBar: allowsLocalExternalActionBar,
                titleLineCount: titleLines
            )

            Divider()
                .opacity(0.45)
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, 4)

            switch providerID {
            case ExternalSourceID.asmrHentaiProvider:
                WorkFileTreeSkeleton(
                    showsCacheButton: false,
                    breadcrumbSegmentCount: 1,
                    folderCount: 1,
                    fileCount: 5,
                    horizontalPadding: 16
                )
                .padding(.horizontal, 20)
                .padding(.vertical, 4)
                .padding(.top, 8)
            case ExternalSourceID.hentaiAsmrProvider:
                FlatTracksSkeleton(count: 5, horizontalPadding: 16)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 4)
                    .padding(.top, 8)
            default:
                SingleTrackChaptersSkeleton(
                    chapterCount: 5,
                    trackHorizontalPadding: 36,
                    chapterHorizontalPadding: 20
                )
                .padding(.top, 12)
            }
        }
        .padding(.top, 14)
    }

    private func externalAgeLabel(from raw: String?) -> String? {
        guard let age = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !age.isEmpty else {
            return nil
        }
        let lower = age.lowercased()
        if lower.contains("adult") || lower.contains("r18") || lower.contains("extreme") || age.contains("18") || age.contains("成年") {
            return "R18"
        }
        if lower.contains("r15") || lower.contains("r-15") || age.contains("15") { return "R15" }
        if lower.contains("general") || lower.contains("all") || age.contains("全") {
            return "全年龄"
        }
        return nil
    }

    @ViewBuilder
    private func externalRichRatingRow(_ metadata: ExternalWorkMetadata) -> some View {
        let totalDur = metadata.totalDurationSeconds ?? displayWork.duration
        if (metadata.rating ?? 0) > 0 || (metadata.reviewCount ?? 0) > 0 || (totalDur ?? 0) > 0 || (metadata.salesCount ?? 0) > 0 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    if let rating = metadata.rating, rating > 0 {
                        HStack(spacing: 4) {
                            Image(systemName: "star.fill")
                                .font(.subheadline)
                                .foregroundStyle(NeiroTheme.starColor)
                            Text(String(format: "%.1f", rating))
                            if let count = metadata.ratingCount, count > 0 {
                                Text("(\(count))")
                                    .foregroundStyle(NeiroTheme.textSecondary)
                            }
                        }
                    }
                    if let reviewCount = metadata.reviewCount, reviewCount > 0 {
                        Label("\(reviewCount)", systemImage: "text.bubble")
                    }
                    if let totalDur, totalDur > 0 {
                        Label(formatDuration(totalDur), systemImage: "clock")
                    }
                    if let sales = metadata.salesCount, sales > 0 {
                        Label("\(sales)", systemImage: "arrow.down.circle")
                            .accessibilityLabel("销量 \(sales)")
                    }
                }
                .padding(.vertical, 2)
            }
            .font(.subheadline)
            .foregroundStyle(NeiroTheme.textSecondary)
        }
    }

    private func externalCreatorAction(for name: String, taxonomy: ExternalSourceTaxonomy,
                                       metadata: ExternalWorkMetadata) -> (() -> Void)? {
        let matched = metadata.creators.first { $0.taxonomy == taxonomy && $0.name == name }
        if let matched, displayWork.sourceMount?.belongs(to: matched.descriptor) == true {
            return { openExternalEntity(matched) }
        }
        let kind: ExternalKeywordFilter.Kind = taxonomy == .cv ? .voiceActor : .circle
        return onExternalKeywordSearch.map { search in { search(ExternalKeywordFilter(term: name, kind: kind)) } }
    }

    @ViewBuilder
    private func externalRichCreatorsRow(_ metadata: ExternalWorkMetadata) -> some View {
        let fallbackCircles = metadata.creators.filter { $0.taxonomy == .circle }.map(\.name)
        let fallbackVAs = metadata.creators.filter { $0.taxonomy == .cv }.map(\.name)
        let activeCircleTitle = presentedExternalWork.circleTitle
        let circle = activeCircleTitle.isEmpty
            ? (metadata.circleName ?? (fallbackCircles.isEmpty ? "" : fallbackCircles.joined(separator: " / ")))
            : activeCircleTitle
        let vas = metadata.voiceActors.isEmpty ? fallbackVAs : metadata.voiceActors
        if !circle.isEmpty || !vas.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    if !circle.isEmpty {
                        Text(circle)
                            .foregroundStyle(NeiroTheme.accentText)
                            .padding(.vertical, 2)
                            .neiroMenuSourceAnchor()
                            .blockContextMenu(
                                target: .circle(id: nil, name: circle),
                                onOpen: externalCreatorAction(for: circle, taxonomy: .circle, metadata: metadata)
                            )
                        if !vas.isEmpty { vaCircleSeparator }
                    }
                    ForEach(Array(vas.enumerated()), id: \.offset) { idx, va in
                        if idx > 0 { vaDotSeparator }
                        Text(va)
                            .foregroundStyle(NeiroTheme.accentText)
                            .padding(.vertical, 2)
                            .neiroMenuSourceAnchor()
                            .blockContextMenu(
                                target: .voiceActor(id: nil, name: va),
                                onOpen: externalCreatorAction(for: va, taxonomy: .cv, metadata: metadata)
                            )
                    }
                }
                .font(.subheadline)
            }
        } else {
            externalCreatorsSection(metadata)
        }
    }

    @ViewBuilder
    private func externalRichPriceRow(_ metadata: ExternalWorkMetadata) -> some View {
        let dlsite = detailDLSiteURL ?? sourceURL
        let ageLabel = externalAgeLabel(from: metadata.ageRating)
        let hasPrice = (metadata.price ?? -1) >= 0
        let languages = metadata.availableContentLanguages
        let showsLanguageSwitcher = languages.count > 1
        let hasLeftItems = hasPrice || dlsite != nil || ageLabel != nil
        if hasLeftItems || showsLanguageSwitcher {
            HStack(alignment: .center, spacing: 0) {
                if let price = metadata.price, price >= 0 {
                    Group {
                        if price == 0 { Text("免费") } else { Text("\(price) JPY") }
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.accentText)
                    .fixedSize(horizontal: true, vertical: false)
                    if dlsite != nil || ageLabel != nil { metaSeparator }
                }
                if let dlsite {
                    Link(destination: dlsite) {
                        Text("DLsite")
                            .foregroundStyle(NeiroTheme.accentText)
                    }
                    if ageLabel != nil { metaSeparator }
                }
                if let ageLabel {
                    Text(ageLabel.neiroLocalized)
                        .foregroundStyle(NeiroTheme.accentText)
                }
                if hasLeftItems && showsLanguageSwitcher {
                    vaCircleSeparator
                }
                if showsLanguageSwitcher {
                    externalLanguageSwitcherView(languages: languages)
                }
                Spacer(minLength: 0)
            }
            .font(.subheadline)
        }
    }

    private func externalLanguageSwitcherView(languages: [ExternalSourceContentLanguage]) -> some View {
        let effectiveLanguage = languages.contains(selectedExternalLanguage)
            ? selectedExternalLanguage
            : (languages.first ?? selectedExternalLanguage)
        return HStack(spacing: 0) {
            ForEach(Array(languages.enumerated()), id: \.element) { index, language in
                if index > 0 {
                    Text(" • ")
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .padding(.horizontal, 2)
                }
                let isSelected = effectiveLanguage == language
                Button {
                    guard selectedExternalLanguage != language else { return }
                    withAnimation(.easeInOut(duration: 0.15)) {
                        selectedExternalLanguage = language
                    }
                } label: {
                    Text(NeiroLocalization.string(language.displayName))
                        .font(.subheadline.weight(isSelected ? .bold : .regular))
                        .foregroundStyle(isSelected ? NeiroTheme.accentText : NeiroTheme.textTertiary)
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private func externalMetadataRow(_ metadata: ExternalWorkMetadata) -> some View {
        FlowLayout(spacing: 12) {
            if let rating = metadata.rating, rating > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "star.fill")
                        .font(.subheadline)
                        .foregroundStyle(NeiroTheme.starColor)
                    Text(String(format: "%.1f", rating))
                    if let count = metadata.ratingCount, count > 0 {
                        Text("(\(count))").foregroundStyle(NeiroTheme.textSecondary)
                    }
                }
            }
            if let price = metadata.price, price > 0 {
                Text("\(price) JPY")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.accentText)
                    .fixedSize(horizontal: true, vertical: false)
            }
            if let sales = metadata.salesCount, sales > 0 {
                Text("售出 \(sales)")
            }
            if let date = metadata.updatedDate, !date.isEmpty {
                Text("更新于 \(date)")
            } else if let date = metadata.releaseDate, !date.isEmpty {
                Text(date).foregroundStyle(NeiroTheme.textSecondary)
            } else if let date = metadata.publishedDate, !date.isEmpty {
                Text("发布于 \(String(date.prefix(10)))")
            }
            ForEach(metadata.categories) { category in
                Text(category.name)
            }
        }
        .font(.subheadline)
        .foregroundStyle(NeiroTheme.textSecondary)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("外部来源元数据")
    }

    @ViewBuilder
    private func externalCreatorsSection(_ metadata: ExternalWorkMetadata) -> some View {
        let creators = metadata.creators.filter { $0.taxonomy == .circle }
            + metadata.creators.filter { $0.taxonomy == .cv }
        if !creators.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(Array(creators.enumerated()), id: \.element.id) { index, creator in
                        if index > 0 {
                            Text(creators[index - 1].taxonomy == creator.taxonomy ? " • " : " | ")
                                .foregroundStyle(NeiroTheme.textTertiary)
                        }
                        Button { openExternalEntity(creator) } label: {
                            Text(creator.name)
                                .foregroundStyle(NeiroTheme.accentText)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(
                            format: "%@：%@",
                            NeiroLocalization.string(creator.taxonomy == .cv ? "声优" : "社团"),
                            creator.name))
                        .accessibilityHint("查看此来源的相关作品")
                    }
                }
                .font(.subheadline)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private func openExternalEntity(_ entity: SourceEntityRef) {
        guard let mount = displayWork.sourceMount, mount.belongs(to: entity.descriptor),
              entity.termID > 0, entity.taxonomy != .category,
              let provider = externalSourceRegistry?.provider(forProviderID: entity.descriptor.identityKey),
              provider.descriptor == entity.descriptor,
              provider.descriptor.capabilities.canNavigateEntities else {
            presentFilePlaybackError("来源词条暂不可用，请重新加载作品后重试。")
            return
        }
        if let onExternalEntitySelected {
            onExternalEntitySelected(entity)
        } else {
            selectedExternalEntity = entity
        }
    }

    /// 外源标签：rich 模式保持与主站一致的尺寸、圆角与长按菜单；其余来源维持只读展示。
    @ViewBuilder
    private var externalGenresSection: some View {
        let genres = presentedExternalWork.externalMetadata?.genres ?? []
        if !allowsAsmrAccountReads, !displayWork.isLocalImported, !genres.isEmpty {
            if isRichExternalDetail {
                FlowLayout(spacing: 8) {
                    ForEach(Array(genres.enumerated()), id: \.offset) { _, genre in
                        Text(genre)
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .lineLimit(1)
                            .neiroMenuSourceAnchor()
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(NeiroTheme.surface)
                            )
                            .blockContextMenu(
                                target: .tag(Tag(id: 0, name: genre, upvote: nil,
                                                 downvote: nil, myVote: nil, voteStatus: nil)),
                                onOpen: onExternalKeywordSearch.map { search in { search(ExternalKeywordFilter(term: genre, kind: .tag)) } }
                            )
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 6)
            } else {
                ExternalWorkTags(genres: genres, presentation: .full)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("来源标签")
            }
        }
    }

    @ViewBuilder
    private var tagsSection: some View {
        let visible = displayWork.visibleTags
        Group {
            if displayWork.isLocalImported {
                if vm.isLoading && visible.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            NeiroSkeletonBlock(cornerRadius: 8).frame(width: 58, height: 26)
                            NeiroSkeletonBlock(cornerRadius: 8).frame(width: 74, height: 26)
                            NeiroSkeletonBlock(cornerRadius: 8).frame(width: 50, height: 26)
                            NeiroSkeletonBlock(cornerRadius: 8).frame(width: 64, height: 26)
                            Spacer(minLength: 0)
                        }
                        HStack(spacing: 8) {
                            NeiroSkeletonBlock(cornerRadius: 8).frame(width: 52, height: 26)
                            NeiroSkeletonBlock(cornerRadius: 8).frame(width: 78, height: 26)
                            Spacer(minLength: 0)
                        }
                    }
                    .padding(.horizontal, 20)
                } else if !visible.isEmpty {
                    FlowLayout(spacing: 8) {
                        ForEach(visible) { tag in
                            localDetailTagChip(tag)
                        }
                    }
                    .padding(.horizontal, 20)
                } else {
                    EmptyView()
                }
            } else if !supportsOriginCloudAccountBar {
                // 外部音源与自建无编号纯目录没有 asmr.one 标签体系，整体不展示。
                EmptyView()
            } else if !visible.isEmpty {
                FlowLayout(spacing: 8) {
                    ForEach(visible) { tag in
                        detailTagChip(tag)
                    }
                    if !isSelfHostedEffectiveSession && !isCrossSiteDetachedSession {
                        addTagButton
                    }
                }
                .padding(.horizontal, 20)
            } else if vm.isLoading {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        NeiroSkeletonBlock(cornerRadius: 8).frame(width: 58, height: 26)
                        NeiroSkeletonBlock(cornerRadius: 8).frame(width: 74, height: 26)
                        NeiroSkeletonBlock(cornerRadius: 8).frame(width: 50, height: 26)
                        NeiroSkeletonBlock(cornerRadius: 8).frame(width: 64, height: 26)
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 8) {
                        NeiroSkeletonBlock(cornerRadius: 8).frame(width: 52, height: 26)
                        NeiroSkeletonBlock(cornerRadius: 8).frame(width: 78, height: 26)
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, 20)
            } else if !isSelfHostedEffectiveSession && !isCrossSiteDetachedSession {
                HStack {
                    addTagButton
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 20)
            }
        }
    }

    @ViewBuilder
    private func localDetailTagChip(_ tag: Tag) -> some View {
        let resolvedTag = localResolvedTagsByName[tag.name]
        let base = Text(tag.name)
            .font(.caption)
            .foregroundStyle(NeiroTheme.textPrimary)
            .lineLimit(1)
            .neiroMenuSourceAnchor()
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(NeiroTheme.surface)
            )
        if let resolvedTag {
            base.blockContextMenu(target: .tag(resolvedTag), onOpen: { selectedTag = resolvedTag })
        } else {
            base.blockContextMenu(
                target: .tag(Tag(id: 0, name: tag.name, upvote: nil, downvote: nil, myVote: nil, voteStatus: nil)),
                onOpen: { openLocalTag(named: tag.name) }
            )
        }
    }

    private func openLocalCircle(named rawName: String) {
        if let cached = localResolvedCircle {
            selectedCircle = cached
            return
        }
        guard !APIClient.isPureOfflineMode else {
            ClipboardFeedback.showToast(message: "纯离线模式下无法联网查询")
            return
        }
        localEntityLookupTask?.cancel()
        localEntityLookupTask = Task { @MainActor in
            if let hit = await LocalMainSiteDirectoryCache.shared.resolveCircle(name: rawName, api: api) {
                guard !Task.isCancelled else { return }
                localResolvedCircle = hit
                selectedCircle = hit
            } else if !Task.isCancelled {
                ClipboardFeedback.showToast(message: "主站暂无该社团收录")
            }
        }
    }

    private func openLocalVA(named rawName: String) {
        if let cached = localResolvedVAsByName[rawName] {
            selectedVa = cached
            return
        }
        guard !APIClient.isPureOfflineMode else {
            ClipboardFeedback.showToast(message: "纯离线模式下无法联网查询")
            return
        }
        localEntityLookupTask?.cancel()
        localEntityLookupTask = Task { @MainActor in
            if let hit = await LocalMainSiteDirectoryCache.shared.resolveVA(name: rawName, api: api) {
                guard !Task.isCancelled else { return }
                localResolvedVAsByName[rawName] = hit
                selectedVa = hit
            } else if !Task.isCancelled {
                ClipboardFeedback.showToast(message: "主站暂无该声优收录")
            }
        }
    }

    private func openLocalTag(named rawName: String) {
        if let cached = localResolvedTagsByName[rawName] {
            selectedTag = cached
            return
        }
        guard !APIClient.isPureOfflineMode else {
            ClipboardFeedback.showToast(message: "纯离线模式下无法联网查询")
            return
        }
        localEntityLookupTask?.cancel()
        localEntityLookupTask = Task { @MainActor in
            if let hit = await LocalMainSiteDirectoryCache.shared.resolveTag(name: rawName, api: api) {
                guard !Task.isCancelled else { return }
                localResolvedTagsByName[rawName] = hit
                selectedTag = hit
            } else if !Task.isCancelled {
                ClipboardFeedback.showToast(message: "主站暂无该标签收录")
            }
        }
    }

    @ViewBuilder
    private func detailTagChip(_ tag: Tag) -> some View {
        Text(tag.name)
            .font(.caption)
            .foregroundStyle(tag.visibility == .weak ? NeiroTheme.textTertiary : NeiroTheme.textPrimary)
            .lineLimit(1)
            .neiroMenuSourceAnchor()
            .weakDottedUnderline(
                isActive: tag.visibility == .weak,
                color: NeiroTheme.textTertiary,
                horizontalPadding: 2
            )
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(tag.visibility == .weak ? Color.clear : NeiroTheme.surface)
            )
        .blockContextMenu(target: .tag(tag), onOpen: { selectedTag = tag })
    }

    /// 添加标签入口与标签行共享尺寸，避免扩大命中区挤高流式布局。
    private var addTagButton: some View {
        Button {
            if isSelfHostedEffectiveSession {
                guard auth.isCloudAuthenticated else {
                    showLoginPrompt = true
                    return
                }
                floatingPanel.presentSheet(
                    AddTagsToWorkView(
                        workID: displayWork.id,
                        workSnapshot: displayWork,
                        accountKey: originStorageAccountKey ?? auth.effectiveCloudSessionKey ?? "selfhosted",
                        api: api
                    ),
                    detents: [.medium, .large]
                )
                return
            }
            switch auth.state {
            case .restoring, .authenticating: return
            case .loggedOut, .expired: showLoginPrompt = true
            case .authenticated:
                floatingPanel.presentSheet(
                    AddTagsToWorkView(
                        workID: displayWork.id,
                        workSnapshot: displayWork,
                        accountKey: "\(auth.state)|\(auth.user?.name ?? "")|\(auth.user?.recommenderUuid ?? "")",
                        api: api
                    ),
                    detents: [.medium, .large]
                )
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(NeiroTheme.accentText)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("添加标签")
        .accessibilityHint("从 asmr.one 标签库选择已有标签添加")
    }

    // MARK: - 文件浏览器

    private func previewSourcePageURL(for node: TrackNode) -> URL? {
        guard let mount = displayWork.sourceMount else { return nil }
        guard mount.providerID == ExternalSourceID.alistProvider,
              let key = node.sourceTrackMount?.rawTrackKey,
              let provider = externalSourceRegistry?.provider(for: mount) else { return mount.sourcePageURL }
        let activeHostOrigin: URL? = {
            guard let sourcePageURL = mount.sourcePageURL,
                  var components = URLComponents(url: sourcePageURL, resolvingAgainstBaseURL: false),
                  components.scheme != nil, components.host != nil else { return nil }
            components.path = ""
            components.query = nil
            components.fragment = nil
            return components.url
        }()
        return (activeHostOrigin ?? provider.descriptor.baseURL).appendingPathComponent(key)
    }

    private func previewMediaResolver(for node: TrackNode) -> (@MainActor () async throws -> ResolvedExternalMedia)? {
        guard let mount = displayWork.sourceMount else { return nil }
        return {
            guard let registry = externalSourceRegistry,
                  let provider = registry.provider(for: mount) else {
                throw ExternalSourceError.providerUnavailable
            }
            guard let key = node.sourceTrackMount?.rawTrackKey, !key.isEmpty else {
                throw ExternalSourceError.mediaNotFound
            }
            let ref = SourceTrackRef(
                work: SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: mount.rawWorkKey),
                rawTrackKey: key)
            return try await registry.resolveMedia(for: ref)
        }
    }

    private var crossSiteSearchRJCode: String? {
        let settings = externalSourcesSettings ?? .shared
        guard HomeRJSearchCoordinator.shouldAggregateOfficialHome(
            settings: settings,
            isSelfHosted: isSelfHostedEffectiveSession
        ) else { return nil }
        return HomeRJSearchCoordinator.strictRJQuery(displayWork.displayId)
            ?? HomeRJSearchCoordinator.strictRJQuery(displayWork.sourceId ?? "")
    }

    private var unindexedWorkStateView: some View {
        let crossSiteRJ = crossSiteSearchRJCode
        let dlsiteURL = detailDLSiteURL
        let messageKey: LocalizedStringKey = if crossSiteRJ != nil {
            "当前音源暂未收录该作品，可跨站检索或前往 DLsite 查看"
        } else if dlsiteURL != nil {
            "当前音源暂未收录该作品，可重新检查或前往 DLsite 查看"
        } else {
            "当前音源暂未收录该作品，可重新检查"
        }
        return VStack(spacing: 16) {
            Image(systemName: "doc.text.magnifyingglass")
                .symbolVariant(.none)
                .font(.system(size: 46, weight: .light))
                .foregroundStyle(NeiroTheme.textTertiary)

            VStack(spacing: 8) {
                Text("暂未收录")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)

                Text(messageKey)
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 28)
            }

            VStack(spacing: 10) {
                if let crossSiteRJ {
                    Button {
                        showSimilarList = false
                        showCircleList = false
                        showVoiceActorList = false
                        selectedTag = nil
                        selectedVa = nil
                        selectedCircle = nil
                        selectedAge = nil
                        NotificationCenter.default.post(name: .searchRJCode, object: crossSiteRJ)
                    } label: {
                        Label("跨站检索", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(CompactPrimaryActionStyle())
                }

                HStack(spacing: 24) {
                    Button {
                        refreshDetail()
                    } label: {
                        Label("重新检查", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(NeiroTextActionStyle())

                    if let dlsiteURL {
                        Button {
                            UIApplication.shared.open(dlsiteURL)
                        } label: {
                            Label("在 DLsite 查看", systemImage: "safari")
                        }
                        .buttonStyle(NeiroTextActionStyle())
                    }
                }
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.top, 72)
        .padding(.bottom, 48)
    }

    private var stubFullPageLoadErrorView: some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .symbolVariant(.none)
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(NeiroTheme.textTertiary)

            Text("加载失败")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(NeiroTheme.textPrimary)

            if let error = vm.error {
                Text(error)
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 28)
            }

            Button("重试") {
                refreshDetail()
            }
            .buttonStyle(NeiroTextActionStyle())
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.top, 72)
        .padding(.bottom, 48)
    }

    private var fileBrowserSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = vm.error, vm.tracks.isEmpty || displayWork.sourceMount != nil {
                if vm.browserVerificationURL != nil {
                    HStack(spacing: 12) {
                        Text("需要验证后加载音频文件")
                            .font(.subheadline)
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("验证") { showsSourceVerification = true }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(NeiroTheme.accentCrimson, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .neiroCardSurface(cornerRadius: 12)
                } else if isExternalWorkRemoved, let mount = displayWork.sourceMount {
                    HStack(spacing: 12) {
                        Text("原站点已移除此作品")
                            .font(.subheadline)
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("移除记录") {
                            ExternalPersonalLibraryStore.shared.removeWebWork(identityKey: mount.identityKey)
                            dismiss()
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(NeiroTheme.destructiveAccent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .neiroCardSurface(cornerRadius: 12)
                } else {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 40, weight: .regular))
                            .foregroundStyle(NeiroTheme.dangerText)
                        Text(error)
                            .font(.headline)
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 300)
                        Button("重试") { Task { await vm.load(refreshSource: true) } }
                            .buttonStyle(NeiroTextActionStyle())
                            .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 36)
                }
            }
            NeiroSkeletonCrossfade(isLoading: !isRichExternalProvider && vm.isLoading && vm.tracks.isEmpty) {
                WorkFileTreeSkeleton(showsCacheButton: allowsOfflineAudioCaching)
                    .padding(.vertical, 4)
            } content: {
                if vm.tracks.isEmpty {
                    if vm.error == nil {
                        InlineEmptyState(title: "无文件", systemImage: "folder")
                            .padding(.vertical, 12)
                    }
                } else {
                    FileBrowserView(
                        nodes: vm.tracks,
                        preferredPath: preferredDirectoryPath,
                        isExternalSource: displayWork.sourceMount != nil,
                        sourceMount: displayWork.sourceMount,
                        isSourceLoading: vm.isLoading,
                        directoryLoadState: { path in
                            displayWork.sourceMount == nil ? .loaded : vm.directoryLoadState(at: path)
                        },
                        onPlay: { node, path in playFromTreeNode(node, at: path) },
                        onPlayVideoAudioOnly: { node, _ in
                            let resumePos = fileTreeMarkingContext?.statusSummary(for: node).resumePosition
                            playVideoAudioOnly(node: node, seekTo: resumePos, expandFullScreen: false)
                        },
                        onOpenFile: { node in selectedFile = node },
                        // 目录型来源的子目录按需展开，避免一次拉取整棵树。
                        onLoadFolder: { path in
                            Task { await vm.fillDirectory(at: path) }
                        },
                        hidesSubtitles: effectiveHidesSubtitles,
                        // 外源与本地作品不接入试听离线缓存，隐藏选轨绑定与缓存状态提示。
                        selection: allowsOfflineAudioCaching ? $cacheSelection : nil,
                        onStartCaching: { keys, pinned in
                            cacheTaskGeneration &+= 1
                            let generation = cacheTaskGeneration
                            cacheTask?.cancel()
                            cacheTask = Task {
                                await startCaching(keys: keys, pinned: pinned, generation: generation)
                            }
                        },
                        onCancelCaching: {
                            let workID = displayWork.id
                            cacheTaskGeneration &+= 1
                            cacheTask?.cancel()
                            cacheTask = nil
                            isCachingTracks = false
                            AudioCacheProgressStore.cancelCaching(
                                workID: workID,
                                coordinator: prefetchCoordinator,
                                diskCache: audioDiskCache
                            )
                        },
                        cachingBusy: isCachingTracks || (cacheProgressStore?.isActive(workID: displayWork.id) ?? false),
                        // 结果提示条只对主站展示，渲染在管理栏下方；消除与自动消失逻辑仍由本页持有。
                        cacheStatusText: allowsOfflineAudioCaching ? cacheResultText : nil,
                        cacheStatusIsError: allowsOfflineAudioCaching && cacheResultIsError,
                        onDismissCacheStatus: {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                self.cacheResultText = nil
                                self.cacheResultIsError = false
                            }
                        },
                        listenedTrackHashes: listenedTrackHashes,
                        trackMarkingContext: fileTreeMarkingContext
                    )
                    .padding(.vertical, 4)
                    .task(id: cacheReconcileTaskKey) {
                        // 选择状态按作品 ID 绑定；同一详情页重复出现时保留既有选择。
                        if allowsOfflineAudioCaching, cacheSelection.workID != displayWork.id {
                            cacheSelection = WorkCacheSelectionState(workID: displayWork.id)
                        }
                        await reconcileCacheProgress()
                    }
                }
            }
        }
        .opacity(fileTreeOpacity)
        .padding(.horizontal, 20)
        .padding(.top, displayWork.sourceMount == nil ? 8 : 0)
    }

    @ViewBuilder
    private var sourceAudioChaptersSection: some View {
        let activeWork = presentedExternalWork
        if activeWork.sourceMount != nil, activeWork.externalMetadata?.audioChapters.isEmpty == false {
            SourceAudioChaptersView(
                work: activeWork,
                tracks: vm.audioTracks,
                isLoading: vm.isLoading,
                onSelect: { chapter in
                    // 章节点击取代尚未完成的文件树播放意图，并提前写入作品缓存供队列页首帧识别章节目录。
                    filePlaybackRequestRevision += 1
                    player.cacheWork(activeWork)
                    guard !vm.isLoading,
                          SourceAudioChapterPlayback.select(chapter, work: activeWork, tracks: vm.audioTracks,
                                                            player: player) else {
                        presentFilePlaybackError("章节音频暂不可用，请重新加载作品后重试。")
                        return
                    }
                }
            )
            .padding(.horizontal, 20)
            .padding(.top, 16)
        }
    }

    // MARK: - 关联作品

    /// 按显示设置独立加载与展示相关作品，关闭的来源不发请求。
    @ViewBuilder
    private var relatedWorksSection: some View {
        let workID = displayWork.id
        let sst = effectiveSimilarWorks.state(for: workID)
        let cst = effectiveCreatorWorks.state(for: workID)
        let circlePreviewWorks = cst.circle.firstPageWorks
        let circleURLs = RelatedWorksPresenter.coverURLs(
            for: circlePreviewWorks,
            coverOf: { coverURL(forWorkID: $0) }
        )
        let vaURLs = RelatedWorksPresenter.coverURLs(
            for: cst.vaMerged,
            coverOf: { coverURL(forWorkID: $0) }
        )

        if allowsRelatedWorks && relatedDisplay.showSimilarWorks {
            RelatedWorksSection(
                title: "相似作品",
                works: sst.works,
                coverURLs: sst.coverURLs,
                state: RelatedWorksPresenter.similarSectionState(sst.state),
                totalCount: sst.totalCount,
                hasMore: nil,
                onTap: { selectedRelatedWork = $0 },
                onContextAction: similarContextRouter.handle,
                favouriteLabel: similarFavouriteLabel,
                onMore: { showSimilarList = true },
                onRetry: {
                    Task { await effectiveSimilarWorks.loadFirst(workID: workID, excludeWorkID: workID) }
                }
            )
        }

        if allowsCreatorWorks && relatedDisplay.showCircleWorks && (!displayWork.isLocalImported || effectiveCreatorCircleID != nil) {
            RelatedWorksSection(
                title: "社团作品",
                works: circlePreviewWorks,
                coverURLs: circleURLs,
                state: RelatedWorksPresenter.circleSectionState(
                    overall: cst.state, circle: cst.circle
                ),
                totalCount: cst.circle.totalCount,
                hasMore: nil,
                onTap: { selectedRelatedWork = $0 },
                onContextAction: similarContextRouter.handle,
                favouriteLabel: similarFavouriteLabel,
                onMore: { showCircleList = true },
                onRetry: { Task { await reloadCreator() } }
            )
        }

        if allowsCreatorWorks && relatedDisplay.showVoiceActorWorks && (!displayWork.isLocalImported || !effectiveCreatorVAs.isEmpty) {
            RelatedWorksSection(
                title: "声优作品",
                works: cst.vaMerged,
                coverURLs: vaURLs,
                state: RelatedWorksPresenter.voiceActorSectionState(
                    overall: cst.state, vaOrder: cst.vaOrder, voiceActors: cst.voiceActors
                ),
                totalCount: RelatedWorksPresenter.voiceActorTotalCount(in: cst),
                hasMore: RelatedWorksPresenter.vaHasMore(
                    mergedCount: cst.vaMerged.count, canLoadMore: effectiveCreatorWorks.hasMoreVoiceActorWorks(workID)
                ),
                onTap: { selectedRelatedWork = $0 },
                onContextAction: similarContextRouter.handle,
                favouriteLabel: similarFavouriteLabel,
                onMore: { showVoiceActorList = true },
                onRetry: { Task { await reloadCreator() } }
            )
        }
    }

    // MARK: - 系列作品

    private struct SeriesTimelineExtractionKey: Equatable {
        let enabled: Bool
        let workID: Int
        let workTitle: String
        let circleID: Int
        let isCatalogComplete: Bool
        let candidateIDs: [Int]
    }

    private struct SeriesCatalogLoadKey: Equatable {
        let enabled: Bool
        let workID: Int
        let circleID: Int
        let shouldLoad: Bool
    }

    private var seriesCandidateWorks: [Work] {
        guard allowsRelatedWorks, relatedDisplay.showSeriesTimeline,
              let circleID = displayWork.circleId, circleID > 0 else { return [] }
        let catalog = effectiveCreatorWorks.circleCatalog(for: circleID)
        return catalog.isComplete ? catalog.works : effectiveCreatorWorks.state(for: displayWork.id).circle.works
    }

    private var seriesTimelineExtractionKey: SeriesTimelineExtractionKey {
        guard allowsRelatedWorks, relatedDisplay.showSeriesTimeline,
              let circleID = displayWork.circleId, circleID > 0 else {
            return SeriesTimelineExtractionKey(
                enabled: false, workID: displayWork.id, workTitle: "",
                circleID: 0, isCatalogComplete: false, candidateIDs: []
            )
        }
        let catalog = effectiveCreatorWorks.circleCatalog(for: circleID)
        let works = catalog.isComplete ? catalog.works : effectiveCreatorWorks.state(for: displayWork.id).circle.works
        return SeriesTimelineExtractionKey(
            enabled: true,
            workID: displayWork.id,
            workTitle: displayWork.title,
            circleID: circleID,
            isCatalogComplete: catalog.isComplete,
            candidateIDs: works.map(\.id)
        )
    }

    private var seriesCatalogLoadKey: SeriesCatalogLoadKey {
        guard allowsRelatedWorks, relatedDisplay.showSeriesTimeline,
              let circleID = displayWork.circleId, circleID > 0 else {
            return SeriesCatalogLoadKey(enabled: false, workID: displayWork.id, circleID: 0, shouldLoad: false)
        }
        let shouldLoad = vm.hasSeriesTitleSignal || vm.seriesTimelineGroup != nil
        return SeriesCatalogLoadKey(
            enabled: true,
            workID: displayWork.id,
            circleID: circleID,
            shouldLoad: shouldLoad
        )
    }

    @ViewBuilder
    private var seriesTimelineSection: some View {
        if allowsRelatedWorks, relatedDisplay.showSeriesTimeline,
           let circleID = displayWork.circleId, circleID > 0,
           let group = vm.seriesTimelineGroup {
            SeriesTimelineSection(
                group: group,
                coverURL: { coverURL(forWorkID: $0) },
                onSelectWork: { target in
                    handleSeriesWorkSwitch(to: target)
                },
                onContextAction: similarContextRouter.handle,
                favouriteLabel: similarFavouriteLabel
            )
        }
    }

    private func handleSeriesWorkSwitch(to targetWork: Work) {
        performWorkSwitch(to: targetWork.id, isSeriesSwitch: true, fadeDuration: 0.18)
    }

    private func reloadCreator() async {
        let workID = displayWork.id
        let showCircle = relatedDisplay.showCircleWorks
        let showVA = relatedDisplay.showVoiceActorWorks
        guard allowsCreatorWorks, showCircle || showVA else { return }
        let circleId = showCircle ? effectiveCreatorCircleID : nil
        let vas = showVA ? effectiveCreatorVAs : []
        await effectiveCreatorWorks.load(workID: workID, circleId: circleId, vas: vas, excludeWorkID: workID)
    }


    private var similarRelatedSheet: some View {
        let workID = displayWork.id
        let sst = effectiveSimilarWorks.state(for: workID)
        return RelatedWorksListView(
            title: "相似作品",
            works: sst.works,
            coverURLs: sst.coverURLs,
            displayState: RelatedWorksPresenter.similarListState(sst.state),
            pagination: .standard(
                page: sst.currentPage,
                totalPages: sst.totalPages,
                pageSize: sst.pageSize,
                onPageChange: { p in
                    Task { await effectiveSimilarWorks.goToPage(workID: workID, page: p, excludeWorkID: workID) }
                },
                onPageSizeChange: { ps in
                    Task { await effectiveSimilarWorks.changePageSize(workID: workID, size: ps, excludeWorkID: workID) }
                }
            ),
            filterConfiguration: .local(totalCount: sst.totalCount),
            onRetry: {
                Task { await effectiveSimilarWorks.loadFirst(workID: workID, excludeWorkID: workID) }
            },
            onTapWork: nil,
            destination: { AnyView(WorkDetailView(work: $0, api: api, originRoute: originRoute)) },
            onContextAction: { work, action, panel, loginBinding in
                relatedRouter(panel: panel, onLogin: { loginBinding.wrappedValue = true }).handle(work, action)
            },
            favouriteLabel: similarFavouriteLabel
        )
        .environment(\.sourceRequestContext, detailSourceRequestContext)
        .environment(\.isDetachedCrossSiteOrigin, isCrossSiteDetachedSession)
    }

    private var circleRelatedSheet: some View {
        let workID = displayWork.id
        let cst = effectiveCreatorWorks.state(for: workID)
        return RelatedWorksListView(
            title: "社团作品",
            works: cst.circle.works,
            coverURLs: RelatedWorksPresenter.coverURLs(
                for: cst.circle.works,
                coverOf: { coverURL(forWorkID: $0) }
            ),
            displayState: RelatedWorksPresenter.circleListState(
                overall: cst.state, circle: cst.circle
            ),
            pagination: .standard(
                page: cst.circle.currentPage,
                totalPages: cst.circle.totalPages,
                pageSize: cst.circle.pageSize,
                onPageChange: { p in
                    guard let cid = effectiveCreatorCircleID, cid > 0 else { return }
                    Task { await effectiveCreatorWorks.goToCirclePage(workID: workID, circleId: cid,
                                                                       page: p, excludeWorkID: workID) }
                },
                onPageSizeChange: { ps in
                    guard let cid = effectiveCreatorCircleID, cid > 0 else { return }
                    Task { await effectiveCreatorWorks.changeCirclePageSize(workID: workID, circleId: cid,
                                                                            pageSize: ps, excludeWorkID: workID) }
                }
            ),
            filterConfiguration: .server(
                totalCount: cst.circle.totalCount,
                order: cst.circle.filter.order,
                sort: cst.circle.filter.sort,
                subtitle: cst.circle.filter.subtitle,
                onApply: { order, sort, subtitle in
                    guard let cid = effectiveCreatorCircleID, cid > 0 else { return }
                    let filter = CreatorWorksService.Filter(order: order, sort: sort, subtitle: subtitle)
                    Task {
                        await effectiveCreatorWorks.applyCircleFilter(
                            workID: workID,
                            circleId: cid,
                            filter: filter,
                            excludeWorkID: workID
                        )
                    }
                }
            ),
            onRetry: { Task { await reloadCreator() } },
            onTapWork: nil,
            destination: { AnyView(WorkDetailView(work: $0, api: api, originRoute: originRoute)) },
            onContextAction: { work, action, panel, loginBinding in
                relatedRouter(panel: panel, onLogin: { loginBinding.wrappedValue = true }).handle(work, action)
            },
            favouriteLabel: similarFavouriteLabel
        )
        .environment(\.sourceRequestContext, detailSourceRequestContext)
        .environment(\.isDetachedCrossSiteOrigin, isCrossSiteDetachedSession)
    }

    private var voiceActorRelatedSheet: some View {
        let workID = displayWork.id
        let cst = effectiveCreatorWorks.state(for: workID)
        let candidateVAs = effectiveCreatorVAs
        let sources = cst.vaOrder.compactMap { id in candidateVAs.first { $0.id == id } }
        let selectedID = sources.first { $0.id == relatedVoiceActorID }?.id ?? sources.first?.id
        let source = selectedID.flatMap { cst.voiceActors[$0] } ?? CreatorWorksService.SourceState()
        return RelatedWorksListView(
            title: "声优作品",
            works: source.works,
            coverURLs: RelatedWorksPresenter.coverURLs(
                for: source.works,
                coverOf: { coverURL(forWorkID: $0) }
            ),
            displayState: RelatedWorksPresenter.circleListState(overall: cst.state, circle: source),
            pagination: .standard(
                page: source.currentPage,
                totalPages: source.totalPages,
                pageSize: source.pageSize,
                onPageChange: { page in
                    guard let selectedID else { return }
                    Task { await effectiveCreatorWorks.goToVoiceActorPage(workID: workID, vaId: selectedID,
                                                                         page: page, excludeWorkID: workID) }
                },
                onPageSizeChange: { size in
                    guard let selectedID else { return }
                    Task { await effectiveCreatorWorks.changeVoiceActorPageSize(workID: workID, vaId: selectedID,
                                                                               pageSize: size, excludeWorkID: workID) }
                }
            ),
            filterConfiguration: .server(
                totalCount: source.totalCount,
                order: source.filter.order,
                sort: source.filter.sort,
                subtitle: source.filter.subtitle,
                onApply: { order, sort, subtitle in
                    guard let selectedID else { return }
                    let filter = CreatorWorksService.Filter(order: order, sort: sort, subtitle: subtitle)
                    Task {
                        await effectiveCreatorWorks.applyVoiceActorFilter(
                            workID: workID,
                            vaId: selectedID,
                            filter: filter,
                            excludeWorkID: workID
                        )
                    }
                }
            ),
            onRetry: {
                guard let selectedID else { return }
                Task { await effectiveCreatorWorks.goToVoiceActorPage(workID: workID, vaId: selectedID,
                                                                     page: source.currentPage, excludeWorkID: workID) }
            },
            onTapWork: nil,
            destination: { AnyView(WorkDetailView(work: $0, api: api, originRoute: originRoute)) },
            onContextAction: { work, action, panel, loginBinding in
                relatedRouter(panel: panel, onLogin: { loginBinding.wrappedValue = true }).handle(work, action)
            },
            favouriteLabel: similarFavouriteLabel,
            voiceActorSources: sources,
            selectedSourceID: selectedID,
            onSourceChange: { relatedVoiceActorID = $0 }
        )
        .environment(\.sourceRequestContext, detailSourceRequestContext)
        .environment(\.isDetachedCrossSiteOrigin, isCrossSiteDetachedSession)
    }


    /// 详情页封面：本地导入作品优先取本地库持久封面；外源使用站点封面，不拼 asmr.one 地址。
    private func coverURL(type: String) -> URL? {
        if displayWork.isLocalImported {
            return LocalAudioLibraryStore.shared.coverURL(forWorkID: displayWork.id)
        }
        if let mount = displayWork.sourceMount {
            return mount.coverURL
        }
        return api.coverURL(workId: displayWork.id, type: type, originRoute: originRoute)
    }

    /// 关联作品封面：仅当目标 `workID` 属于本地库（负数或当前本地作品自身）时走本地持久封面；
    /// 本地作品下方挂载的社团/声优/系列关联作品来自主站，统一走 asmr.one 封面端点；外源作品仍不经过主站端点。
    private func coverURL(forWorkID workID: Int) -> URL? {
        if workID < 0 || (displayWork.isLocalImported && workID == displayWork.id) {
            return LocalAudioLibraryStore.shared.coverURL(forWorkID: workID)
        }
        if let mount = displayWork.sourceMount {
            return mount.coverURL
        }
        return api.coverURL(workId: workID, type: "main", originRoute: originRoute)
    }

    private var effectiveHidesSubtitles: Bool {
        subtitleVisibilityOverride ?? defaultHideSubtitles
    }

    private var detailTopMenu: some View {
        NeiroCompactMenu {
            if showsUnindexedEmptyPage || showsStubFullPageError {
                NeiroMenuButton("重新检查", systemImage: "arrow.2.circlepath") {
                    refreshDetail()
                }
                if let code = displayWork.copyableCatalogCode {
                    NeiroMenuButton(LocalizedStringKey(displayWork.catalogCopyTitleKey), systemImage: "number") {
                        ClipboardFeedback.copy(code, message: displayWork.catalogCopiedToastKey)
                    }
                }
                if let dlsite = detailDLSiteURL {
                    let linkTitle = dlsite.host?.contains("dmm.co.jp") == true ? "在 DMM 查看" : "打开 DL 链接"
                    NeiroMenuButton(LocalizedStringKey(linkTitle), systemImage: "safari") {
                        UIApplication.shared.open(dlsite)
                    }
                }
            } else {
                NeiroMenuButton("刷新作品", systemImage: "arrow.2.circlepath") {
                    refreshDetail()
                }
                NeiroMenuButton(
                    effectiveHidesSubtitles ? "显示字幕" : "隐藏字幕",
                    systemImage: effectiveHidesSubtitles ? "eye" : "captions.bubble"
                ) {
                    subtitleVisibilityOverride = !effectiveHidesSubtitles
                }
                if displayWork.sourceMount == nil && !isSelfHostedFileTreeOnlyMode {
                    NeiroMenuButton("生成海报", systemImage: "photo.artframe") {
                        showPosterExport = true
                    }
                }
                if let canonical = detailCanonicalURL {
                    NeiroMenuButton("复制链接", systemImage: "doc.on.doc") {
                        ClipboardFeedback.copy(canonical.absoluteString, message: "已复制链接")
                    }
                }
                if displayWork.isLocalImported,
                   let localRecord = LocalAudioLibraryStore.shared.record(forWorkID: displayWork.id) {
                    NeiroMenuButton("重新匹配", systemImage: "text.magnifyingglass") {
                        presentLocalRematchPanel(for: localRecord)
                    }
                }
                if let dlsite = detailDLSiteURL {
                    let linkTitle = dlsite.host?.contains("dmm.co.jp") == true ? "在 DMM 查看" : "打开 DL 链接"
                    NeiroMenuButton(LocalizedStringKey(linkTitle), systemImage: "safari") {
                        UIApplication.shared.open(dlsite)
                    }
                }
                if displayWork.isLocalImported,
                   let localRecord = LocalAudioLibraryStore.shared.record(forWorkID: displayWork.id) {
                    NeiroMenuButton("移除作品", systemImage: "trash", role: .destructive) {
                        presentLocalDeletePanel(for: localRecord)
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 20))
                .foregroundStyle(NeiroTheme.textPrimary)
                .frame(width: 30, height: 30)
                .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("更多操作")
    }

    private var resolvedSelfHostedBaseURL: URL? {
        guard displayWork.sourceMount == nil, !displayWork.isLocalImported else { return nil }
        switch originRoute {
        case .official:
            return nil
        case .selfHosted(let routeOverride):
            return routeOverride.baseURL
        case nil:
            break
        }
        if api.client.isSelfHostedActive {
            return api.client.effectiveBaseURL
        }
        if let urlStr = displayWork.sourceUrl, let url = URL(string: urlStr),
           let matched = SelfHostedServerStore.shared.routeOverride(forURL: url) {
            return matched.baseURL
        }
        return nil
    }

    /// 规范链接：本地导入作品无在线短链；外部音源指向其站点页，自建服使用自身服务器地址，asmr.one 作品沿用既有短路由。
    private var detailCanonicalURL: URL? {
        if displayWork.isLocalImported { return nil }
        let selfHostedBase = resolvedSelfHostedBaseURL
        let effectiveCatalogID = displayWork.sourceMount?.catalogRJ
            ?? (displayWork.hasRealRJ ? displayWork.displayId : displayWork.sourceId)
        return ExternalWorkLinks(
            workID: displayWork.id,
            displayID: effectiveCatalogID,
            sourceURLString: displayWork.sourceUrl,
            sourceType: displayWork.sourceType,
            sourcePageURL: displayWork.sourceMount?.sourcePageURL,
            isExternalSource: displayWork.sourceMount != nil,
            isSelfHostedSource: selfHostedBase != nil,
            selfHostedBaseURL: selfHostedBase
        ).canonicalURLFull
    }

    /// 原始商品页链接；本地作品及自建无番号纯文件树仅在存在真实 DLsite 番号时返回对应商品页。
    private var detailDLSiteURL: URL? {
        if isSelfHostedFileTreeOnlyMode { return nil }
        if displayWork.isLocalImported {
            guard displayWork.hasFormalCatalogIdentity else { return nil }
            return ExternalWorkLinks(
                workID: displayWork.id,
                displayID: displayWork.sourceId,
                sourceURLString: displayWork.sourceUrl,
                sourceType: nil,
                sourcePageURL: nil,
                isExternalSource: true
            ).dlsiteURL
        }
        let selfHostedBase = resolvedSelfHostedBaseURL
        let effectiveCatalogID = displayWork.sourceMount?.catalogRJ
            ?? (displayWork.hasFormalCatalogIdentity ? (displayWork.copyableCatalogCode ?? displayWork.displayId) : displayWork.sourceId)
        return ExternalWorkLinks(
            workID: displayWork.id,
            displayID: effectiveCatalogID,
            sourceURLString: displayWork.sourceUrl,
            sourceType: displayWork.sourceType,
            sourcePageURL: displayWork.sourceMount?.sourcePageURL,
            isExternalSource: displayWork.sourceMount != nil,
            isSelfHostedSource: selfHostedBase != nil,
            selfHostedBaseURL: selfHostedBase
        ).dlsiteURL
    }

    private func presentLocalRematchPanel(for record: LocalWorkRecord) {
        floatingPanel.present(
            LocalWorkRematchPanel(
                record: record,
                onApply: { metadata in
                    if let updated = try? LocalAudioLibraryStore.shared.rematchWork(
                        workID: record.effectiveWorkID,
                        metadata: metadata
                    ) {
                        localWorkUUID = updated.localUUID
                        vm.applyRematchedLocalRecord(updated)
                    }
                },
                onDismiss: { floatingPanel.dismiss() }
            )
        )
    }

    private func presentLocalDeletePanel(for record: LocalWorkRecord) {
        floatingPanel.present(
            LocalWorkDeleteConfirmPanel(
                title: NeiroLocalization.string("移除本地作品"),
                message: NeiroLocalization.string("确认移除此本地音频？操作不可撤销。"),
                confirmLabel: NeiroLocalization.string("确认移除"),
                onConfirm: {
                    await LocalAudioLibraryStore.shared.deleteWork(workID: record.effectiveWorkID)
                    dismiss()
                },
                onCancel: { floatingPanel.dismiss() }
            )
        )
    }

    private func recordOriginWorkMetadata(_ targetWork: Work, postRefreshNotification: Bool) {
        guard targetWork.sourceMount == nil, !targetWork.isLocalImported else { return }
        if isCrossSiteDetachedSession {
            if let dir = AccountStorageScope.workMetadataDirectory(forAccountKey: originStorageAccountKey),
               let snapshot = WorkTasteMetadata(mainSiteWork: targetWork, at: Date()),
               snapshot.hasTasteContent {
                WorkMetadataSnapshotStore.writeMetadataRecords([snapshot], toDirectory: dir, overwriteExisting: false)
            }
            return
        }
        WorkMetadataSnapshotStore.shared.record(mainSiteWork: targetWork)
        if postRefreshNotification {
            NotificationCenter.default.post(name: .workDetailRefreshed, object: targetWork)
        }
    }

    private func ensureCompleteReviewOnEntry(
        for workID: Int,
        allowed: Bool,
        detached: CrossSiteWorkAccountController?
    ) async {
        if let detached {
            await detached.ensureCompleteReview(workID: workID, api: api, auth: auth)
            return
        }
        guard allowed else { return }
        await review.ensureCompleteReview(for: workID)
    }

    /// 刷新当前详情与关联列表；清空封面内存/磁盘缓存并穿透接口缓存重拉全部元数据与文件树。
    private func refreshDetail() {
        refreshDetailTask?.cancel()
        let requestedWorkID = displayWork.id
        refreshDetailTask = Task { @MainActor in
            let imageContext = detailSourceRequestContext
            var targetCoverURLs: [URL] = []
            if let mainCover = coverURL(type: "main") { targetCoverURLs.append(mainCover) }
            if let thumbCover = coverURL(type: "240x240") { targetCoverURLs.append(thumbCover) }
            await ImageLoader.invalidateCachedImages(for: targetCoverURLs, sourceContext: imageContext)
            guard !Task.isCancelled, displayWork.id == requestedWorkID else { return }
            await vm.load(refreshSource: true)
            guard !Task.isCancelled, displayWork.id == requestedWorkID else { return }
            var postLoadCoverURLs: [URL] = []
            if let mainCover = coverURL(type: "main"), !targetCoverURLs.contains(mainCover) {
                postLoadCoverURLs.append(mainCover)
            }
            if let thumbCover = coverURL(type: "240x240"), !targetCoverURLs.contains(thumbCover) {
                postLoadCoverURLs.append(thumbCover)
            }
            if !postLoadCoverURLs.isEmpty {
                let refreshedContext = detailSourceRequestContext
                await ImageLoader.invalidateCachedImages(for: postLoadCoverURLs, sourceContext: refreshedContext)
                guard !Task.isCancelled, displayWork.id == requestedWorkID else { return }
            }
            coverReloadToken &+= 1
            guard !vm.isWorkNotFound, !vm.hasEmptyTreeLoadError else {
                tasteMatchScore = nil
                isComputingTasteMatch = false
                return
            }
            guard !vm.hasLoadError else { return }
            let targetWork = displayWork
            recordOriginWorkMetadata(targetWork, postRefreshNotification: true)
            let accountReadsAllowed = allowsAsmrAccountReads
            if usesDetachedOriginAccount, let detached = detachedAccountController {
                detached.hydrate(from: targetWork, auth: auth)
                await detached.loadAll(workID: targetWork.id, api: api, auth: auth, forceRefresh: true)
            } else if accountReadsAllowed {
                review.hydrate(from: targetWork)
                if auth.isCloudAuthenticated {
                    await library.loadFavouriteStatus(workID: targetWork.id)
                    await review.ensureCompleteReview(for: targetWork.id, forceRefresh: true)
                }
            }
            await computeRealTasteMatchScore()
            if allowsRelatedWorks, relatedDisplay.showSimilarWorks {
                await effectiveSimilarWorks.loadFirst(workID: targetWork.id, excludeWorkID: targetWork.id)
            }
            if allowsCreatorWorks {
                await reloadCreator()
            }
            await checkRestoreCheckpoint()
        }
    }

    private var displayCircle: String {
        displayWork.circle?.title ?? displayWork.circleName ?? ""
    }

    private var displayCircleObj: Work.Circle? {
        if let c = displayWork.circle, c.id != 0 { return c }
        if let id = displayWork.circleId, id != 0 {
            return Work.Circle(id: id, title: displayWork.circleName ?? displayCircle)
        }
        return nil
    }

    private var sourceURL: URL? {
        guard let s = displayWork.sourceUrl, !s.isEmpty else { return nil }
        return URL(string: s)
    }

    private func formatDuration(_ seconds: Int) -> String {
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        let s = seconds % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

    /// 文件树点击仅播放当前目录的兄弟音轨，保留用户明确点击的版本。
    /// 先校验当前节点与队列；外源媒体解析由播放器处理，旧点击不能覆盖新意图。
    private func playFromTreeNode(_ node: TrackNode, at path: [Int]) {
        let isExternal = displayWork.sourceMount != nil
        if isExternal { filePlaybackRequestRevision += 1 }
        let revision = filePlaybackRequestRevision
        Task {
            let prepared = await vm.prepareForPlayback(at: path, node: node, formatOrder: audioFormatOrder)
            guard !isExternal || revision == filePlaybackRequestRevision else { return }
            guard prepared else {
                // 携带现场信息：外源目录树的失败模式与 asmr.one 不同，只报「失败」无法定位。
                presentFilePlaybackError(playbackFailureDiagnostic(node: node, path: path))
                return
            }
            let current = TrackNode.node(at: path, in: vm.tracks) ?? node
            guard let queue = vm.playbackQueue(
                at: path, requested: current,
                formatOrder: audioFormatOrder
            ) else {
                presentFilePlaybackError(playbackFailureDiagnostic(node: current, path: path))
                return
            }
            let resumePos = fileTreeMarkingContext?.statusSummary(for: current).resumePosition
            player.cacheWork(displayWork)
            player.playQueue(queue.tracks, from: queue.startIndex, seekTo: resumePos)
        }
    }

    private func playVideoAudioOnly(node: TrackNode, seekTo position: Double?, expandFullScreen: Bool) {
        guard let queue = vm.videoAudioOnlyPlaybackQueue(for: node) else {
            presentFilePlaybackError()
            return
        }
        NeiroVideoPlaybackCoordinator.shared.stopAllPiP()
        player.cacheWork(displayWork)
        player.playQueue(queue.tracks, from: queue.startIndex, seekTo: position)
        if expandFullScreen {
            NeiroVideoPlaybackCoordinator.shared.scheduleExpandedAudioPlayer(playerCoordinator: playerCoordinator)
        }
    }

    private func presentFilePlaybackError(_ message: String = "请重新加载作品后重试。") {
        floatingPanel.present(
            CompactFormPanel(title: NeiroLocalization.string("无法播放所选音轨"), onClose: dismissFilePlaybackError) {
                VStack(spacing: 16) {
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(FloatingPanelTheme.secondaryText)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                    Button(action: dismissFilePlaybackError) {
                        Text("好")
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(CompactPrimaryActionStyle())
                }
            }
        )
        filePlaybackErrorPresentationID = floatingPanel.currentPresentationID
    }

    private func dismissFilePlaybackError() {
        guard let id = filePlaybackErrorPresentationID else { return }
        floatingPanel.dismiss(ifCurrent: id)
        filePlaybackErrorPresentationID = nil
    }

    /// 构造可复现的失败说明：命中节点的身份、媒体地址状态与已建队列的规模。
    private func playbackFailureDiagnostic(node: TrackNode, path: [Int]) -> String {
        let hasStream = !(node.mediaStreamUrl ?? "").isEmpty
        let hasKey = node.sourceTrackMount?.rawTrackKey != nil
        let located = vm.audioTracks.count
        let treeAudio = vm.tracks.flatMap { $0.flattenAudio() }.count
        var lines = [
            "路径 \(path.map(String.init).joined(separator: "."))",
            "节点 \(node.title)",
            "媒体地址 \(hasStream ? "有" : "无")",
            "轨道键 \(hasKey ? "有" : "无")",
            "已建队列 \(located)",
            "文件树音频 \(treeAudio)"
        ]
        if let error = vm.error { lines.insert(error, at: 0) }
        if let stream = node.mediaStreamUrl, let url = URL(string: stream) {
            lines.append("主机 \(url.host ?? "无")")
            lines.append("协议 \(url.scheme ?? "无")")
        }
        lines.append("游标 \(vm.didAttemptLoad ? "已加载" : "未加载")")
        return lines.joined(separator: "\n")
    }
}


/// 将关联作品服务状态转换为区块与弹窗的展示决策，隔离社团与声优来源的加载错误。
enum RelatedWorksPresenter {
    static func similarSectionState(_ s: SimilarWorksService.State) -> RelatedWorksSection.State {
        switch s {
        case .idle: return .idle
        case .loading: return .loading
        case .loaded: return .loaded
        case .error(let m): return .error(m)
        }
    }

    static func similarListState(_ s: SimilarWorksService.State) -> RelatedWorksListView.DisplayState {
        switch s {
        case .idle: return .idle
        case .loading: return .loading
        case .loaded: return .loaded
        case .error(let m): return .error(m)
        }
    }

    /// 社团状态独立于声优来源；未请求的社团不继承其他来源错误，翻页时保留旧内容并显示加载状态。
    static func circleSectionState(
        overall: CreatorWorksService.LoadState,
        circle: CreatorWorksService.SourceState
    ) -> RelatedWorksSection.State {
        if case .loading = overall { return .loading }
        if let err = circle.error { return .error(err) }
        if circle.hasLoadedOnce { return .loaded }
        switch overall {
        case .idle: return .idle
        case .loading: return .loading
        case .loaded: return .loaded
        case .error: return .loaded
        }
    }

    static func circleListState(
        overall: CreatorWorksService.LoadState,
        circle: CreatorWorksService.SourceState
    ) -> RelatedWorksListView.DisplayState {
        if case .loading = overall { return .loading }
        if let err = circle.error { return .error(err) }
        if circle.hasLoadedOnce { return .loaded }
        switch overall {
        case .idle: return .idle
        case .loading: return .loading
        case .loaded: return .loaded
        case .error: return .loaded
        }
    }

    /// 汇总声优来源状态；已有声优结果不因社团翻页闪回加载状态，部分失败保留已有数据。
    static func voiceActorSectionState(
        overall: CreatorWorksService.LoadState,
        vaOrder: [String],
        voiceActors: [String: CreatorWorksService.SourceState]
    ) -> RelatedWorksSection.State {
        if vaOrder.isEmpty { return .loaded }
        if let agg = voiceActorAggregatedError(vaOrder: vaOrder, voiceActors: voiceActors) {
            return .error(agg)
        }
        let anyLoaded = vaOrder.contains { voiceActors[$0]?.hasLoadedOnce ?? false }
        if anyLoaded { return .loaded }
        switch overall {
        case .idle: return .idle
        case .loading: return .loading
        case .loaded: return .loaded
        case .error(let m): return .error(m)
        }
    }

    static func voiceActorListState(
        overall: CreatorWorksService.LoadState,
        vaOrder: [String],
        voiceActors: [String: CreatorWorksService.SourceState]
    ) -> RelatedWorksListView.DisplayState {
        if vaOrder.isEmpty { return .loaded }
        if let agg = voiceActorAggregatedError(vaOrder: vaOrder, voiceActors: voiceActors) {
            return .error(agg)
        }
        let anyLoaded = vaOrder.contains { voiceActors[$0]?.hasLoadedOnce ?? false }
        if anyLoaded { return .loaded }
        switch overall {
        case .idle: return .idle
        case .loading: return .loading
        case .loaded: return .loaded
        case .error(let m): return .error(m)
        }
    }

    /// 部分声优来源失败时，按原声优顺序显示首个错误，并保留已有作品。
    static func voiceActorAggregatedError(
        vaOrder: [String],
        voiceActors: [String: CreatorWorksService.SourceState]
    ) -> String? {
        for vaId in vaOrder {
            if let err = voiceActors[vaId]?.error { return err }
        }
        return nil
    }

    static func vaHasMore(mergedCount: Int, canLoadMore: Bool, previewCount: Int = 8) -> Bool {
        mergedCount > previewCount || canLoadMore
    }

    static func voiceActorTotalCount(in state: CreatorWorksService.WorkState) -> Int? {
        if state.vaOrder.count == 1, let onlyID = state.vaOrder.first {
            let total = state.voiceActors[onlyID]?.totalCount ?? 0
            return total > 0 ? total : nil
        }
        let hasMorePages = state.vaOrder.contains { (state.voiceActors[$0]?.totalPages ?? 1) > 1 }
        if !hasMorePages, !state.vaMerged.isEmpty {
            return state.vaMerged.count
        }
        let counts = state.vaOrder.compactMap { state.voiceActors[$0]?.totalCount }.filter { $0 > 0 }
        guard !counts.isEmpty else { return nil }
        return counts.reduce(0, +)
    }

    /// 按作品标识生成封面映射，重复标识保留首项。
    static func coverURLs(for works: [Work], coverOf: (Int) -> URL?) -> [Int: URL] {
        var dict: [Int: URL] = [:]
        for w in works where dict[w.id] == nil {
            if let u = coverOf(w.id) { dict[w.id] = u }
        }
        return dict
    }

    static func shouldRender(showSetting: Bool) -> Bool { showSetting }

    /// 生成包含作品、显示开关与有效创作者标识的加载键。
    /// 列表中的简略作品可能缺少社团或声优，详情补全后必须改变键以重启加载。
    /// 社团 nil 与 0 归一，声优按原序去空去重；关闭的来源使用固定空值，避免无效重载。
    static func creatorTaskKey(
        workID: Int,
        showCircle: Bool,
        showVA: Bool,
        circleId: Int?,
        vas: [Va]?
    ) -> String {
        let circlePart = showCircle ? normalizedCircleId(circleId) : "0"
        let vaPart = showVA ? normalizedVAIDs(vas) : ""
        return "\(workID)|creator|\(showCircle ? 1 : 0)|\(showVA ? 1 : 0)|\(circlePart)|\(vaPart)"
    }

    private static func normalizedCircleId(_ circleId: Int?) -> String {
        let v = circleId ?? 0
        return v > 0 ? String(v) : "0"
    }

    private static func normalizedVAIDs(_ vas: [Va]?) -> String {
        guard let vas = vas else { return "" }
        var seen = Set<String>()
        var ids: [String] = []
        for va in vas {
            let id = va.id
            guard !id.isEmpty, !seen.contains(id) else { continue }
            seen.insert(id)
            ids.append(id)
        }
        return ids.joined(separator: ",")
    }

    /// 首次或新启用的来源才自动加载；已有错误等待显式重试，避免重复请求循环。
    static func creatorNeedsLoad(
        _ st: CreatorWorksService.WorkState,
        circleId: Int?,
        vas: [Va],
        showCircle: Bool,
        showVA: Bool
    ) -> Bool {
        if st.state == .idle { return true }
        if showCircle, let cid = circleId, cid > 0, !st.circle.hasLoadedOnce, st.circle.error == nil {
            return true
        }
        if showVA {
            let vaIds = Set(vas.map { $0.id }.filter { !$0.isEmpty })
            if !vaIds.isEmpty {
                for vaId in vaIds where st.voiceActors[vaId] == nil { return true }
            }
        }
        return false
    }
}

/// 为详情页弹出的标签/声优/社团/分级列表提供独立导航栈、迷你播放条避让与本地悬浮层。
private struct EntityWorksSheetContainer<Content: View>: View {
    var sourceRequestContext: SourceRequestContext = .asmrOne
    @Environment(\.dismiss) private var dismiss
    @State private var localFloatingPanel = FloatingPanelCoordinator()
    @ViewBuilder let content: () -> Content

    var body: some View {
        NavigationStack {
            content()
        }
        .modalMiniPlayer()
        .overlay { FloatingPanelHost() }
        .environment(\.sourceRequestContext, sourceRequestContext)
        .environment(\.transparentHeaderContext, .sheet)
        .environment(localFloatingPanel)
        .neiroSheetSurface()
        .presentationDragIndicator(.visible)
        .onReceive(NotificationCenter.default.publisher(for: .searchRJCode)) { _ in
            dismiss()
        }
    }
}

/// 本地作品详情页按名称反查主站社团/声优/标签实体的会话级内存索引，供点击弹出主站半屏列表与挂载关联作品。
@MainActor
private final class LocalMainSiteDirectoryCache {
    static let shared = LocalMainSiteDirectoryCache()

    struct ResolvedEntities: Sendable {
        let circle: Work.Circle?
        let vasByName: [String: Va]
        let tagsByName: [String: Tag]
    }

    private var cachedScope: BlockRuleScope?
    private var circlesByKey: [String: (circle: Work.Circle, count: Int)] = [:]
    private var vasByKey: [String: (va: Va, count: Int)] = [:]
    private var tagsByKey: [String: (tag: Tag, count: Int)] = [:]
    private var hasLoadedCircles = false
    private var hasLoadedVAs = false
    private var hasLoadedTags = false
    private var loadingTask: Task<Void, Never>?
    private var loadingTaskID: UUID?

    private func invalidateIfScopeChanged(_ currentScope: BlockRuleScope) {
        guard cachedScope != currentScope else { return }
        cachedScope = currentScope
        loadingTask?.cancel()
        loadingTask = nil
        loadingTaskID = nil
        circlesByKey.removeAll()
        vasByKey.removeAll()
        tagsByKey.removeAll()
        hasLoadedCircles = false
        hasLoadedVAs = false
        hasLoadedTags = false
    }

    func resolve(
        circleName: String,
        vaNames: [String],
        tagNames: [String],
        api: AsmrAPI
    ) async -> ResolvedEntities {
        guard !APIClient.isPureOfflineMode else {
            return ResolvedEntities(circle: nil, vasByName: [:], tagsByName: [:])
        }
        let needsCircle = !circleName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let needsVAs = !vaNames.isEmpty
        let needsTags = !tagNames.isEmpty
        guard needsCircle || needsVAs || needsTags else {
            return ResolvedEntities(circle: nil, vasByName: [:], tagsByName: [:])
        }

        await ensureLoaded(api: api)

        let matchedCircle: Work.Circle? = needsCircle ? matchCircle(circleName) : nil

        var matchedVAs: [String: Va] = [:]
        for rawName in vaNames {
            if let hit = matchVA(rawName) {
                matchedVAs[rawName] = hit
            }
        }

        var matchedTags: [String: Tag] = [:]
        for rawName in tagNames {
            if let hit = matchTag(rawName) {
                matchedTags[rawName] = hit
            }
        }

        return ResolvedEntities(circle: matchedCircle, vasByName: matchedVAs, tagsByName: matchedTags)
    }

    func resolveCircle(name: String, api: AsmrAPI) async -> Work.Circle? {
        guard !APIClient.isPureOfflineMode else { return nil }
        await ensureLoaded(api: api)
        return matchCircle(name)
    }

    func resolveVA(name: String, api: AsmrAPI) async -> Va? {
        guard !APIClient.isPureOfflineMode else { return nil }
        await ensureLoaded(api: api)
        return matchVA(name)
    }

    func resolveTag(name: String, api: AsmrAPI) async -> Tag? {
        guard !APIClient.isPureOfflineMode else { return nil }
        await ensureLoaded(api: api)
        return matchTag(name)
    }

    private func matchCircle(_ rawName: String) -> Work.Circle? {
        for key in Self.normalizedKeys(for: rawName, transform: Self.mainActorTransform) {
            if let hit = circlesByKey[key]?.circle { return hit }
        }
        return nil
    }

    private func matchVA(_ rawName: String) -> Va? {
        for key in Self.normalizedKeys(for: rawName, transform: Self.mainActorTransform) {
            if let hit = vasByKey[key]?.va { return hit }
        }
        return nil
    }

    private func matchTag(_ rawName: String) -> Tag? {
        for key in Self.normalizedKeys(for: rawName, transform: Self.mainActorTransform) {
            if let hit = tagsByKey[key]?.tag { return hit }
        }
        // DLsite 常出现「双声道立体声/人头麦」「人外娘/魔物娘」类斜杠复合标签，全词未命中时按段拆分择优匹配。
        let normalizedSlash = rawName
            .replacingOccurrences(of: "／", with: "/")
            .replacingOccurrences(of: "・", with: "/")
        let segments = normalizedSlash
            .split(separator: "/")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard segments.count > 1 else { return nil }
        var best: (tag: Tag, count: Int)? = nil
        for seg in segments {
            for key in Self.normalizedKeys(for: seg, transform: Self.mainActorTransform) {
                if let candidate = tagsByKey[key] {
                    if best == nil || candidate.count > best!.count {
                        best = candidate
                    }
                    break
                }
            }
        }
        return best?.tag
    }

    private func ensureLoaded(api: AsmrAPI) async {
        let requestScope = api.client.activeBlockRuleScope
        invalidateIfScopeChanged(requestScope)
        if hasLoadedCircles && hasLoadedVAs && hasLoadedTags { return }
        if let existing = loadingTask {
            await existing.value
            return
        }
        let taskID = UUID()
        loadingTaskID = taskID
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.loadingTaskID == taskID {
                    self.loadingTask = nil
                    self.loadingTaskID = nil
                }
            }
            let needCircles = !self.hasLoadedCircles
            let needVAs = !self.hasLoadedVAs
            let needTags = !self.hasLoadedTags
            async let circlesReq: [SearchEntity]? = needCircles ? (try? await api.getCircleEntities()) : nil
            async let vasReq: [SearchEntity]? = needVAs ? (try? await api.getVaEntities()) : nil
            async let tagsReq: [SearchEntity]? = needTags ? (try? await api.getTagEntities()) : nil
            let (circles, vas, tags) = await (circlesReq, vasReq, tagsReq)
            guard !Task.isCancelled,
                  self.loadingTaskID == taskID,
                  self.cachedScope == requestScope,
                  api.client.activeBlockRuleScope == requestScope else {
                return
            }
            if let circles, !circles.isEmpty {
                let map = await Task.detached(priority: .utility) {
                    let transform = StringTransform("Traditional-Simplified")
                    var result: [String: (Work.Circle, Int)] = [:]
                    for entity in circles {
                        guard let cid = Int(entity.id), cid > 0 else { continue }
                        let model = Work.Circle(id: cid, title: entity.name)
                        for key in Self.allKeys(for: entity, transform: transform) {
                            if let prev = result[key], prev.1 >= entity.count { continue }
                            result[key] = (model, entity.count)
                        }
                    }
                    return result
                }.value
                guard !Task.isCancelled, self.loadingTaskID == taskID else { return }
                self.circlesByKey = map
                self.hasLoadedCircles = true
            }
            if let vas, !vas.isEmpty {
                let map = await Task.detached(priority: .utility) {
                    let transform = StringTransform("Traditional-Simplified")
                    var result: [String: (Va, Int)] = [:]
                    for entity in vas {
                        let trimmedID = entity.id.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmedID.isEmpty else { continue }
                        let model = Va(id: trimmedID, name: entity.name)
                        for key in Self.allKeys(for: entity, transform: transform) {
                            if let prev = result[key], prev.1 >= entity.count { continue }
                            result[key] = (model, entity.count)
                        }
                    }
                    return result
                }.value
                guard !Task.isCancelled, self.loadingTaskID == taskID else { return }
                self.vasByKey = map
                self.hasLoadedVAs = true
            }
            if let tags, !tags.isEmpty {
                let map = await Task.detached(priority: .utility) {
                    let transform = StringTransform("Traditional-Simplified")
                    var result: [String: (Tag, Int)] = [:]
                    for entity in tags {
                        guard let tid = Int(entity.id), tid > 0 else { continue }
                        let model = Tag(id: tid, name: entity.name)
                        for key in Self.allKeys(for: entity, transform: transform) {
                            if let prev = result[key], prev.1 >= entity.count { continue }
                            result[key] = (model, entity.count)
                        }
                    }
                    return result
                }.value
                guard !Task.isCancelled, self.loadingTaskID == taskID else { return }
                self.tagsByKey = map
                self.hasLoadedTags = true
            }
        }
        loadingTask = task
        await task.value
    }

    private static let mainActorTransform = StringTransform("Traditional-Simplified")

    nonisolated private static func allKeys(for entity: SearchEntity, transform: StringTransform) -> [String] {
        var seen = Set<String>()
        var keys: [String] = []
        for raw in entity.allNames {
            for key in normalizedKeys(for: raw, transform: transform) where seen.insert(key).inserted {
                keys.append(key)
            }
        }
        return keys
    }

    nonisolated private static func normalizedKeys(for raw: String, transform: StringTransform) -> [String] {
        let halfwidth = (raw.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? raw)
            .replacingOccurrences(of: "　", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !halfwidth.isEmpty else { return [] }

        var seen = Set<String>()
        var keys: [String] = []
        func append(_ s: String) {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
            keys.append(trimmed)
        }

        append(halfwidth)
        let compact = stripJoinPunctuation(halfwidth)
        append(compact)

        if let simplified = halfwidth.applyingTransform(transform, reverse: false),
           simplified != halfwidth {
            append(simplified)
            append(stripJoinPunctuation(simplified))
        }
        return keys
    }

    nonisolated private static func stripJoinPunctuation(_ text: String) -> String {
        text.replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "・", with: "")
            .replacingOccurrences(of: "･", with: "")
            .replacingOccurrences(of: "·", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
    }
}
