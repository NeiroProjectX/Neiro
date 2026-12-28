import SwiftUI

/// 首页作品浏览与搜索入口，协调推荐、榜单、设置和作品操作。
/// 作品详情沿用根导航栈，设置弹窗使用独立导航栈保留内部返回层级。
struct HomeView: View {
    let api: AsmrAPI
    @Binding var path: [RootRoute]

    @State private var vm: HomeViewModel
    @State private var searchVM: SearchViewModel
    @Environment(AuthSession.self) private var auth
    @Environment(BlocklistStore.self) private var blocklist
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(UserLibraryService.self) private var library
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(RecommendationService.self) private var recommendation
    @Environment(AvatarStore.self) private var avatarStore
    @Environment(EndpointSettingsStore.self) private var endpointStore
    @Environment(PlayerPresentationCoordinator.self) private var playerCoordinator: PlayerPresentationCoordinator?
    /// 分页控件的本地绑定值随服务响应同步，服务仍是页码的权威来源。
    @State private var personalizedPage: Int = 1
    @State private var personalizedPageSize: Int = 20
    @State private var publicPage: Int = 1
    @State private var publicPageSize: Int = 20
    @State private var searchPage: Int = 1
    @State private var searchPageSize: Int = 20
    @FocusState private var searchFocused: Bool
    /// 候选面板与键盘焦点独立，收起键盘或滚动候选不应关闭面板。
    @State private var candidatePanelPresented: Bool = false
    /// 未登录或缺少推荐身份时使用公开推荐。
    @State private var publicRecommendation: PublicRecommendationService
    /// 个性化失败时显式切换公开推荐的会话级覆盖；账户身份变化时重置为自动模式。
    @State private var publicRecommendationAccountKey: String?
    @State private var contextWork: Work?
    @AppStorage("showRankingEntryOnHome") private var showRankingEntryOnHome = true
    @AppStorage("showBlindBoxEntryOnHome") private var showBlindBoxEntryOnHome = true
    @AppStorage(InteractionPreferencesKeys.workCardLayoutMode) private var storedLayoutModeRaw = WorkCardLayoutMode.grid.rawValue
    @AppStorage(InteractionPreferencesKeys.cardTagDensity) private var storedCardDensityRaw = CardDensity.detail.rawValue
    @AppStorage(InteractionPreferencesKeys.recordSearchHistory) private var recordSearchHistory = true
    @AppStorage(LocalAudioSource.homeVisibilityStorageKey) private var showLocalAudioEntryOnHome = false
    @State private var importCoordinator = LocalAudioImportCoordinator.shared
    @State private var showRanking = false
    @State private var rankingService: RankingService
    @State private var settingsPresentation = SettingsPresentation()
    @State private var scrollTracker = NeiroScrollOffsetTracker()
    @State private var scrollTopTrigger: Int = 0
    @State private var logTitleTapCount: Int = 0
    @State private var lastLogTitleTapAt: Date = .distantPast
    @State private var selfHostedStore = SelfHostedServerStore.shared
    @State private var showSourceSwitcherSheet = false
    @Environment(ClipboardWorkCoordinator.self) private var clipboardCoordinator
    @Environment(ExternalSourcesSettings.self) private var externalSettings: ExternalSourcesSettings?
    @Environment(ExternalSourceRegistry.self) private var externalRegistry: ExternalSourceRegistry?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var externalVM: ExternalSourcesViewModel?
    @State private var externalBrowseState = ExternalSourceBrowseState()
    @State private var externalHomeSubTab: ExternalHomeSubTab = .online
    @State private var externalViewportHeight: CGFloat = 0
    @State private var rjCoordinator = HomeRJSearchCoordinator()
    @State private var externalHistoryPresented: Bool = false
    @State private var rjVerificationPage: HomeRJSearchCoordinator.VerificationSheetRequest?
    @State private var pendingRJVerificationRetry: HomeRJSearchCoordinator.VerificationSheetRequest?
    @State private var selfHostedDirectoryVM: SelfHostedDirectoryViewModel
    @State private var selfHostedSubTab: SelfHostedHomeSubTab = .works
    @State private var isRefreshingSelfHosted = false
    @State private var previewDirectoryNode: TrackNode?
    @State private var pendingExternalDirectoryJump: ExternalDirectoryJumpTarget?
    @State private var pendingSelfHostedDirectoryJump: SelfHostedDirectoryJumpTarget?

    private enum ExternalHomeSubTab: Hashable {
        case online
        case local
    }

    private enum SelfHostedHomeSubTab: Hashable {
        case works
        case directory
        case local
    }

    private var resolvedExternalSettings: ExternalSourcesSettings {
        externalSettings ?? ExternalSourcesSettings.shared
    }

    private var resolvedExternalRegistry: ExternalSourceRegistry {
        externalRegistry ?? ExternalSourceRegistry(settings: resolvedExternalSettings)
    }

    private var isExternalHomeActive: Bool {
        resolvedExternalSettings.isHomeExternalActive
    }

    private var isExternalLocalActive: Bool {
        isExternalHomeActive && showLocalAudioEntryOnHome && externalHomeSubTab == .local
    }

    private var isExternalOnlineActive: Bool {
        isExternalHomeActive && !isExternalLocalActive
    }

    private var headerActiveSourceName: String {
        if let extID = resolvedExternalSettings.activeHomeProviderID, isExternalHomeActive {
            return ExternalSourceID.displayName(for: extID)
        }
        return selfHostedStore.activeServer?.displayName ?? "ASMR.ONE"
    }

    private var isUsingAccentSourceName: Bool {
        isExternalHomeActive || selfHostedStore.isSelfHostedActive
    }

    /// 包含会话代次，覆盖同一账户重新登录及离线恢复重试。
    private var accountSyncKey: String {
        "\(auth.sessionRevision)|\(auth.state)|\(auth.isOffline)|\(auth.user?.recommenderUuid ?? "")"
    }

    private var contextRouter: WorkContextActionRouter {
        WorkContextActionRouter(
            auth: auth,
            library: library,
            floatingPanel: floatingPanel,
            onLogin: { settingsPresentation.present() }
        )
    }

    /// 从收藏服务读取菜单状态；未登录时仍可点击，以进入登录流程。
    private func favouriteLabel(_ work: Work) -> (title: String, image: String, disabled: Bool) {
        let disabled = contextRouter.favouriteInProgress(for: work.id) || auth.isVerifyingCloudSession
        return (contextRouter.favouriteTitle(for: work.id),
                contextRouter.favouriteImage(for: work.id),
                disabled)
    }

    private func handleContextAction(_ work: Work, _ action: WorkContextAction) {
        contextWork = work
        contextRouter.handle(work, action)
    }

    init(api: AsmrAPI, path: Binding<[RootRoute]>) {
        self.api = api
        _path = path
        let defaultPageSize = InteractionPreferences.defaultHomePageSize()
        _personalizedPageSize = State(initialValue: defaultPageSize)
        _publicPageSize = State(initialValue: defaultPageSize)
        _searchPageSize = State(initialValue: defaultPageSize)
        _vm = State(initialValue: HomeViewModel(api: api))
        _searchVM = State(initialValue: SearchViewModel(api: api))
        _publicRecommendation = State(initialValue: PublicRecommendationService(api: api))
        _rankingService = State(initialValue: RankingService(api: api))
        _selfHostedDirectoryVM = State(initialValue: SelfHostedDirectoryViewModel(api: api))
    }

    private var supportsSelfHostedDirectories: Bool {
        selfHostedStore.activeServer?.supportsDirectories == true
    }

    private var isSelfHostedDirectoryMode: Bool {
        !isExternalHomeActive && selfHostedStore.isSelfHostedActive && supportsSelfHostedDirectories
    }

    private var isSelfHostedDirectoryActive: Bool {
        isSelfHostedDirectoryMode && selfHostedSubTab == .directory
    }

    private var selfHostedDirectoryTabTitle: String {
        if let custom = selfHostedStore.activeServer?.directoryLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return custom
        }
        return NeiroLocalization.string("目录")
    }

    private var selfHostedAvailableSubTabs: [SelfHostedHomeSubTab] {
        var tabs: [SelfHostedHomeSubTab] = [.works, .directory]
        if showLocalAudioEntryOnHome {
            tabs.append(.local)
        }
        return tabs
    }

    private var hasActiveSearch: Bool { searchVM.hasActiveQuery }
    private var isDraftEmpty: Bool {
        searchVM.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var isRJMultiSiteActiveOnOfficial: Bool {
        !isExternalHomeActive
            && hasActiveSearch
            && rjCoordinator.isActive
            && rjCoordinator.activeScope == .officialMain
    }

    private var isRJMultiSiteActiveOnExternal: Bool {
        isExternalOnlineActive
            && rjCoordinator.isActive
            && rjCoordinator.activeScope == .externalHome(resolvedExternalSettings.activeHomeProviderID ?? "")
    }

    private var canShowExternalHistoryPanel: Bool {
        isExternalOnlineActive
            && resolvedExternalSettings.isHomeEntryAvailable
            && recordSearchHistory
            && !searchVM.history.isEmpty
    }

    /// 仅当存在输入草稿（显示候选）或开启「记录搜索历史」（显示历史面板）时才弹出搜索浮窗。
    private var canPresentCandidatePanel: Bool {
        !isDraftEmpty || recordSearchHistory
    }

    @ViewBuilder
    private func candidateOverlay(anchor: Anchor<CGRect>?) -> some View {
        if candidatePanelPresented, canPresentCandidatePanel, let anchor {
            GeometryReader { proxy in
                let searchRect = proxy[anchor]
                let geometry = candidatePanelGeometry(for: searchRect)
                if geometry.width > 32 {
                    ZStack(alignment: .topLeading) {
                        Color.black.opacity(0.001)
                            .padding(.top, max(0, searchRect.maxY))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                candidatePanelPresented = false
                                searchFocused = false
                            }
                            .simultaneousGesture(
                                DragGesture(minimumDistance: 6).onChanged { _ in
                                    candidatePanelPresented = false
                                    searchFocused = false
                                }
                            )
                            .accessibilityHidden(true)

                        candidatePanel
                            .frame(width: geometry.width, alignment: .topLeading)
                            .padding(.top, searchRect.maxY + 8)
                            .padding(.leading, geometry.x)
                    }
                }
            }
            .transition(.opacity)
        }
    }

    private func candidatePanelGeometry(for searchRect: CGRect) -> (width: CGFloat, x: CGFloat) {
        if hSize == .regular {
            let width = min(max(0, searchRect.width - 32), 520)
            return (width, searchRect.minX + (searchRect.width - width) / 2)
        }
        return (max(0, searchRect.width - 32), searchRect.minX + 16)
    }


    private var recommendForcePublic: Bool {
        publicRecommendationAccountKey == accountSyncKey
    }
    private var usePersonalizedRecommend: Bool {
        !recommendForcePublic && recommendation.isAvailable
    }
    private var isPersonalizedFeed: Bool {
        vm.feed == .personalized && usePersonalizedRecommend
    }
    private var isPublicRecommendFeed: Bool {
        vm.feed == .personalized && !usePersonalizedRecommend && !isWaitingForRecommendationAccount
    }
    private var isWaitingForRecommendationAccount: Bool {
        !recommendForcePublic && recommendation.isAwaitingAuthentication
    }
    private var recommendationLoadKey: String {
        "\(accountSyncKey)|\(recommendForcePublic)|\(recommendSubtitle)"
    }
    private var recommendSubtitle: Int { vm.subtitle ? 1 : 0 }
    private func reloadRecommendation(ifNeeded: Bool = false) async {
        guard !isWaitingForRecommendationAccount, !Task.isCancelled else { return }
        if usePersonalizedRecommend {
            if ifNeeded {
                await recommendation.loadFirstIfNeeded(subtitle: recommendSubtitle)
            } else {
                await recommendation.loadFirst(subtitle: recommendSubtitle)
            }
        } else {
            if ifNeeded {
                await publicRecommendation.loadFirstIfNeeded(subtitle: recommendSubtitle)
            } else {
                await publicRecommendation.loadFirst(subtitle: recommendSubtitle)
            }
        }
    }

    var body: some View {
        applyHomeSheets(
            to: applyHomePaginationObservers(
                to: applyHomeLifecycle(
                    to: homePagedScrollContent
                )
            )
        )
    }

    private var homePagedScrollContent: some View {
        PagedScrollView(
            page: [
                vm.currentPage,
                vm.pageSize,
                personalizedPage,
                personalizedPageSize,
                publicPage,
                publicPageSize,
                searchPage,
                searchPageSize,
                externalVM?.page ?? 1,
                externalVM?.pageSize ?? 20,
                selfHostedDirectoryVM.page,
                selfHostedDirectoryVM.pageSize
            ],
            showsQuickScrollButtons: true,
            topOverscrollPolicy: .native,
            scrollToTopTrigger: scrollTopTrigger,
            scrollTracker: scrollTracker
        ) {
            homeFeedStack
        }
        .coordinateSpace(name: "homeExternalMasonryViewport")
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { externalViewportHeight = proxy.size.height }
                    .onChange(of: proxy.size.height) { _, newHeight in
                        externalViewportHeight = newHeight
                    }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        // 用搜索框锚点定位覆盖层，避免候选面板挤压作品列表或随滚动坐标漂移。
        // 宽度按可用空间收缩，过窄时不渲染，防止过渡帧出现非法尺寸。
        .overlayPreferenceValue(SearchFieldBoundsKey.self) { anchor in
            if isExternalHomeActive {
                if isExternalOnlineActive {
                    externalHistoryOverlay(anchor: anchor)
                }
            } else if !isSelfHostedDirectoryActive {
                candidateOverlay(anchor: anchor)
            }
        }
        .overlay(alignment: .top) {
            if !candidatePanelPresented && !externalHistoryPresented && !searchFocused {
                NeiroDockedTransitionHost(
                    tracker: scrollTracker,
                    dockStart: (hasActiveSearch || isSelfHostedDirectoryActive || (isExternalHomeActive && !showLocalAudioEntryOnHome) ? 122 : 156) + stickyExtraOffset,
                    dockEnd: (hasActiveSearch || isSelfHostedDirectoryActive || (isExternalHomeActive && !showLocalAudioEntryOnHome) ? 148 : 176) + stickyExtraOffset
                ) {
                    compactStickyHeader
                }
            }
        }
        .scrollIndicators(.hidden)
        .background(NeiroTheme.background)
        .toolbar(.hidden, for: .navigationBar)
        .settingsSheet(settingsPresentation)
    }

    private var homeFeedStack: some View {
        VStack(spacing: 0) {
                headerSection
                if isExternalHomeActive {
                    externalSearchSection
                        .anchorPreference(key: SearchFieldBoundsKey.self, value: .bounds) { $0 }
                    clipboardBannerSection
                    if showLocalAudioEntryOnHome {
                        externalFeedSelector
                            .modifier(NeiroScrollFadeOutModifier(
                                tracker: scrollTracker,
                                fadeStart: 118 + stickyExtraOffset,
                                fadeEnd: 144 + stickyExtraOffset
                            ))
                    }
                    if isExternalLocalActive {
                        filterRow
                            .modifier(NeiroScrollFadeOutModifier(
                                tracker: scrollTracker,
                                fadeStart: 152 + stickyExtraOffset,
                                fadeEnd: 172 + stickyExtraOffset
                            ))
                        feedListSection
                    } else if isRJMultiSiteActiveOnExternal {
                        rjAggregatedResultsSection
                    } else if let extVM = externalVM {
                        if extVM.selectedEntity != nil || !extVM.selectedKeywordFilters.isEmpty {
                            ExternalFilterChipsBar(
                                vm: extVM,
                                state: externalBrowseState,
                                settings: resolvedExternalSettings,
                                horizontalPadding: 16
                            )
                        }
                        let sortOrders = ExternalSourceBrowseState.sortFilterOrders(for: extVM.selectedProviderID)
                        if !sortOrders.isEmpty {
                            ExternalSortFilterBar(
                                vm: extVM,
                                state: externalBrowseState,
                                settings: resolvedExternalSettings,
                                horizontalPadding: 16
                            )
                            .modifier(NeiroScrollFadeOutModifier(
                                tracker: scrollTracker,
                                fadeStart: (showLocalAudioEntryOnHome ? 152 : 118) + stickyExtraOffset,
                                fadeEnd: (showLocalAudioEntryOnHome ? 172 : 144) + stickyExtraOffset
                            ))
                        }
                        ExternalSourceResultsSection(
                            vm: extVM,
                            state: externalBrowseState,
                            settings: resolvedExternalSettings,
                            viewportHeight: externalViewportHeight,
                            viewportCoordinateSpaceName: "homeExternalMasonryViewport",
                            horizontalPadding: 16
                        )
                    } else {
                        WorkGridSkeleton()
                            .padding(.horizontal, 16)
                            .frame(minHeight: 300, alignment: .top)
                    }
                } else if isSelfHostedDirectoryActive {
                    selfHostedDirectorySearchSection
                    clipboardBannerSection
                    selfHostedFeedSelector
                        .modifier(NeiroScrollFadeOutModifier(
                            tracker: scrollTracker,
                            fadeStart: 118 + stickyExtraOffset,
                            fadeEnd: 144 + stickyExtraOffset
                        ))
                    SelfHostedDirectorySection(
                        vm: selfHostedDirectoryVM,
                        rootTitle: selfHostedDirectoryTabTitle,
                        onOpenTrack: { entry in openSelfHostedDirectoryEntry(entry) },
                        onPlayAudioOnly: { entry in
                            if let node = entry.asTrackNode() {
                                let resumePos = selfHostedDirectoryResumePosition(for: entry, node: node)
                                playSelfHostedDirectoryVideoAudioOnly(node: node, seekTo: resumePos, expandFullScreen: false)
                            }
                        }
                    )
                } else {
                    searchSection
                        .anchorPreference(key: SearchFieldBoundsKey.self, value: .bounds) { $0 }
                    clipboardBannerSection
                    if !searchVM.tokens.isEmpty {
                        chipsSection
                    }
                    if hasActiveSearch {
                        if !isRJMultiSiteActiveOnOfficial {
                            filterRow
                                .modifier(NeiroScrollFadeOutModifier(
                                    tracker: scrollTracker,
                                    fadeStart: 108 + stickyExtraOffset,
                                    fadeEnd: 136 + stickyExtraOffset
                                ))
                        }
                        searchResultsSection
                    } else {
                        if isSelfHostedDirectoryMode {
                            selfHostedFeedSelector
                                .modifier(NeiroScrollFadeOutModifier(
                                    tracker: scrollTracker,
                                    fadeStart: 118 + stickyExtraOffset,
                                    fadeEnd: 144 + stickyExtraOffset
                                ))
                        } else if availableFeeds.count > 1 {
                            feedSelector
                                .modifier(NeiroScrollFadeOutModifier(
                                    tracker: scrollTracker,
                                    fadeStart: 118 + stickyExtraOffset,
                                    fadeEnd: 144 + stickyExtraOffset
                                ))
                        }
                        filterRow
                            .modifier(NeiroScrollFadeOutModifier(
                                tracker: scrollTracker,
                                fadeStart: 152 + stickyExtraOffset,
                                fadeEnd: 172 + stickyExtraOffset
                            ))
                        if vm.feed == .personalized {
                            recommendationListSection
                        } else {
                            feedListSection
                        }
                    }
                }
            }
            .miniPlayerContentPadding()
    }

    private func applyHomeLifecycle(to content: some View) -> some View {
        applyHomeSourceAndAccountLifecycle(
            to: applyHomeSearchLifecycle(to: content)
        )
    }

    private func applyHomeSearchLifecycle(to content: some View) -> some View {
        content
        .onChange(of: searchVM.draftText) { _, newValue in
            guard !isExternalHomeActive else { return }
            let hasDraft = !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            candidatePanelPresented = searchFocused ? (hasDraft || recordSearchHistory) : hasDraft
        }
        .onChange(of: searchFocused) { _, isFocused in
            if isExternalHomeActive {
                externalHistoryPresented = isFocused && canShowExternalHistoryPanel
            } else {
                externalHistoryPresented = false
                if isFocused {
                    candidatePanelPresented = canPresentCandidatePanel
                }
            }
        }
        .onChange(of: recordSearchHistory) { _, enabled in
            if !enabled {
                externalHistoryPresented = false
                if isDraftEmpty {
                    candidatePanelPresented = false
                }
            }
        }
        .onChange(of: searchVM.historyRevision) { _, _ in
            if isExternalHomeActive && searchVM.history.isEmpty {
                externalHistoryPresented = false
            }
        }
        .onChange(of: searchVM.activeExpression) { _, newValue in
            if !searchVM.hasActiveQuery {
                if rjCoordinator.activeScope == .officialMain {
                    rjCoordinator.reset()
                }
            } else if rjCoordinator.isActive,
                      rjCoordinator.activeScope == .officialMain,
                      HomeRJSearchCoordinator.strictRJQuery(fromSearchExpression: newValue) == nil {
                rjCoordinator.reset()
            }
        }
    }

    private func applyHomeSourceAndAccountLifecycle(to content: some View) -> some View {
        let withAccountAndTasks = applyHomeExternalAndFeedTasks(
            to: applyHomeAccountAndServerLifecycle(to: content)
        )
        return applyHomeNotificationLifecycle(to: withAccountAndTasks)
    }

    private func applyHomeAccountAndServerLifecycle(to content: some View) -> some View {
        content
        .onChange(of: auth.sessionRevision) { _, _ in
            guard !selfHostedStore.isSelfHostedActive else { return }
            let isAuthenticated = auth.isCloudAuthenticated
            rankingService.reset()
            vm.snapshotAccountKey = auth.user.flatMap { AccountStorageScope.accountKey(for: $0) }
            vm.resetForAccountChange(isAuthenticated: isAuthenticated)
            Task { await searchVM.resetForAccountChange(isAuthenticated: isAuthenticated) }
            // 推荐由自己的会话任务刷新；首页普通频道复用现有加载入口。
            if vm.feed != .personalized {
                Task { await vm.loadFirst() }
            }
        }
        .onChange(of: selfHostedStore.switchRevision) { _, _ in
            handleSelfHostedServerSwitch()
        }
        .onChange(of: selfHostedStore.tokenRevision) { _, _ in
            guard selfHostedStore.isSelfHostedActive else { return }
            let isAuthenticated = auth.isCloudAuthenticated
            vm.resetForAccountChange(isAuthenticated: isAuthenticated)
            searchVM.candidateIndex.clearCache()
            searchVM.reset()
            Task { await searchVM.resetForSourceChange(isAuthenticated: isAuthenticated) }
            if isSelfHostedDirectoryActive {
                Task { await selfHostedDirectoryVM.reload() }
            } else if vm.feed != .personalized {
                Task { await vm.loadFirst() }
            }
            Task { await selfHostedStore.refreshActiveServerCapabilities() }
        }
        .onChange(of: searchVM.candidateIndex.tags, initial: true) { _, tags in
            blocklist.registerTagAliases(tags, scope: searchVM.candidateIndex.tagsScope)
        }
        .onChange(of: storedCardDensityRaw) { _, newValue in
            let nextDensity = CardDensity(rawValue: newValue) ?? .detail
            if vm.density != nextDensity {
                vm.density = nextDensity
            }
        }
    }

    private func applyHomeExternalAndFeedTasks(to content: some View) -> some View {
        content
        .task {
            searchVM.configurePlaylistStatus {
                selfHostedStore.isSelfHostedActive ? [] : (recommendation.markedPlaylistId.map { [$0] } ?? [])
            }
            vm.snapshotAccountKey = auth.user.flatMap { AccountStorageScope.accountKey(for: $0) }
            if selfHostedStore.isSelfHostedActive && (vm.feed == .personalized || vm.feed == .popular || vm.feed == .local) {
                vm.beginFeedSwitch(.latest)
            }
            if vm.works.isEmpty { await vm.bootstrap() }
            if selfHostedStore.isSelfHostedActive {
                await selfHostedStore.refreshActiveServerCapabilities()
            }
            await recommendation.ensureSynced()
            #if DEBUG
            SearchExpressionSelfCheck.assertAll()
            APIClient.assertSearchURLEncoding()
            AdvancedNamespaceSelfCheck.assertAll()
            #endif
        }
        .onChange(of: showLocalAudioEntryOnHome) { _, isVisible in
            guard !isVisible else { return }
            if externalHomeSubTab == .local { externalHomeSubTab = .online }
            if selfHostedSubTab == .local { selfHostedSubTab = .works }
            if vm.feed == .local {
                vm.beginFeedSwitch(.latest)
                Task { await vm.loadFirst() }
            }
        }
        .task(id: resolvedExternalSettings.switchRevision) {
            handleExternalSettingsSwitch()
            await syncExternalHomeSource()
        }
        .onChange(of: externalVM?.keyword) { _, value in
            if let value, externalBrowseState.keyword != value {
                externalBrowseState.keyword = value
            }
        }
        .task(id: "\(selfHostedSubTab)|\(vm.feed)|\(selfHostedStore.switchRevision)|\(selfHostedStore.tokenRevision)|\(auth.sessionRevision)|\(vm.isLoading)|\(vm.hasLoadedOnce)") {
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled,
                  !isExternalHomeActive,
                  !isSelfHostedDirectoryActive,
                  selfHostedSubTab != .local,
                  vm.feed != .local,
                  vm.feed != .personalized,
                  !vm.hasLoadedOnce,
                  !vm.isLoading,
                  vm.works.isEmpty,
                  vm.error == nil else { return }
            await vm.loadFirst()
        }
    }

    private func applyHomeNotificationLifecycle(to content: some View) -> some View {
        content
        // 追加条件时保留已提交表达式，避免丢失原有普通文本或结构化筛选。
        .onReceive(NotificationCenter.default.publisher(for: .searchAddTokens)) { note in
            guard let tokens = note.object as? [SearchToken] else { return }
            searchFocused = false
            rjCoordinator.reset()
            Task { await searchVM.addTokensToActiveSearch(tokens) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .searchRJCode)) { note in
            guard let rawRJ = note.object as? String,
                  let rj = HomeRJSearchCoordinator.strictRJQuery(rawRJ) else { return }
            handleHomeRJCodeSearch(rj)
        }
        .onReceive(NotificationCenter.default.publisher(for: .jumpToHomeExternalDirectory)) { note in
            guard let jump = note.object as? ExternalDirectoryJumpTarget else { return }
            handleHomeExternalDirectoryJump(jump)
        }
        .onReceive(NotificationCenter.default.publisher(for: .jumpToSettingsExternalDirectory)) { note in
            showRanking = false
            if let jump = note.object as? ExternalDirectoryJumpTarget {
                settingsPresentation.presentExternalDirectory(jump)
            } else {
                settingsPresentation.present()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .jumpToHomeSelfHostedDirectory)) { note in
            guard let jump = note.object as? SelfHostedDirectoryJumpTarget else { return }
            handleHomeSelfHostedDirectoryJump(jump)
        }
        .onReceive(NotificationCenter.default.publisher(for: .localAudioLibraryDidChange)) { _ in
            if vm.feed == .local {
                vm.reloadLocalWorks()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AccountStorageScope.didSwitchNotification)) { _ in
            searchVM.reloadHistoryFromScope()
        }
        .onReceive(NotificationCenter.default.publisher(for: .workDetailRefreshed)) { note in
            if let updated = note.object as? Work {
                vm.applyRefreshedWork(updated)
                searchVM.applyRefreshedWork(updated)
            }
        }
    }

    @MainActor
    private func handleSelfHostedServerSwitch() {
        candidatePanelPresented = false
        externalHistoryPresented = false
        searchFocused = false
        rjCoordinator.reset()
        rankingService.reset()
        let hasPendingDirJump = pendingSelfHostedDirectoryJump != nil
        selfHostedSubTab = hasPendingDirJump ? .directory : .works
        selfHostedDirectoryVM.reset()
        let isAuthenticated = auth.isCloudAuthenticated
        vm.snapshotAccountKey = auth.user.flatMap { AccountStorageScope.accountKey(for: $0) }
        vm.resetForAccountChange(isAuthenticated: isAuthenticated)
        if selfHostedStore.isSelfHostedActive && (vm.feed == .personalized || vm.feed == .popular || vm.feed == .local) {
            vm.beginFeedSwitch(.latest)
        }
        searchVM.candidateIndex.clearCache()
        searchVM.reset()
        Task { await searchVM.resetForSourceChange(isAuthenticated: isAuthenticated) }
        Task { await recommendation.ensureSynced() }
        searchVM.reloadHistoryFromScope()
        if hasPendingDirJump {
            Task { await performPendingSelfHostedDirectoryJumpIfNeeded() }
        } else if vm.feed != .personalized {
            Task { await vm.loadFirst() }
        }
        if selfHostedStore.isSelfHostedActive {
            Task { await selfHostedStore.refreshActiveServerCapabilities() }
        }
    }

    @MainActor
    private func prepareHomeForExternalNavigation() {
        showRanking = false
        settingsPresentation.didDismiss()
        if !path.isEmpty {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                path.removeAll()
            }
        }
        candidatePanelPresented = false
        externalHistoryPresented = false
        searchFocused = false
        rjCoordinator.reset()
    }

    @ViewBuilder
    private var clipboardBannerSection: some View {
        if clipboardCoordinator.isBannerVisible, let match = clipboardCoordinator.detectedMatch {
            let canCrossSite = !selfHostedStore.isSelfHostedActive
                && resolvedExternalSettings.isHomeEntryAvailable
                && HomeRJSearchCoordinator.strictRJQuery(match.rjCode) != nil
            RJClipboardBanner(
                rjCode: match.rjCode,
                probeState: clipboardCoordinator.probeState,
                canCrossSiteSearch: canCrossSite
            ) {
                let detected = clipboardCoordinator.detectedWork
                let currentProbe = clipboardCoordinator.probeState
                clipboardCoordinator.dismiss()
                if let work = detected {
                    if path.last != .work(work) { path.append(.work(work)) }
                } else if currentProbe == .notIndexed && canCrossSite {
                    triggerClipboardCrossSiteSearch(match.rjCode)
                } else if let stub = try? Work(id: match.id, title: match.rjCode, sourceId: match.rjCode) {
                    if path.last != .work(stub) { path.append(.work(stub)) }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 6)
            .transition(.opacity)
        }
    }

    @MainActor
    private func triggerClipboardCrossSiteSearch(_ rj: String) {
        guard let normalizedRJ = HomeRJSearchCoordinator.strictRJQuery(rj) else { return }
        if isExternalHomeActive,
           let providerID = resolvedExternalSettings.activeHomeProviderID,
           let extVM = externalVM {
            prepareHomeForExternalNavigation()
            externalHomeSubTab = .online
            externalBrowseState.keyword = normalizedRJ
            externalBrowseState.invalidateNavigation(vm: extVM)
            let playlistStatus = recommendation.markedPlaylistId.map { [$0] } ?? []
            Task {
                await rjCoordinator.search(
                    rj: normalizedRJ,
                    scope: .externalHome(providerID),
                    api: api,
                    registry: resolvedExternalRegistry,
                    settings: resolvedExternalSettings,
                    playlistStatus: playlistStatus
                )
            }
            return
        }
        handleHomeRJCodeSearch(normalizedRJ)
    }

    @MainActor
    private func handleHomeRJCodeSearch(_ rj: String) {
        prepareHomeForExternalNavigation()
        if isExternalHomeActive {
            externalHomeSubTab = .online
            externalBrowseState.keyword = rj
            submitHomeExternalSearch()
        } else {
            selfHostedSubTab = .works
            if vm.feed == .local {
                vm.beginFeedSwitch(.latest)
            }
            searchVM.reset()
            searchVM.draftText = rj
            submitMainHomeSearch()
        }
    }

    @MainActor
    private func handleHomeExternalDirectoryJump(_ jump: ExternalDirectoryJumpTarget) {
        prepareHomeForExternalNavigation()
        selfHostedStore.selectOfficialCluster()
        externalHomeSubTab = .online
        externalBrowseState.keyword = ""
        pendingExternalDirectoryJump = jump
        if resolvedExternalSettings.isHomeExternalActive
            && resolvedExternalSettings.activeHomeProviderID == jump.combinedProviderID {
            Task { await performPendingExternalDirectoryJumpIfNeeded() }
        } else {
            resolvedExternalSettings.selectHomeProvider(jump.combinedProviderID)
        }
    }

    @MainActor
    private func handleHomeSelfHostedDirectoryJump(_ jump: SelfHostedDirectoryJumpTarget) {
        prepareHomeForExternalNavigation()
        resolvedExternalSettings.clearHomeSelection()
        pendingSelfHostedDirectoryJump = jump
        if selfHostedStore.activeServerID == jump.serverID {
            selfHostedSubTab = .directory
            Task { await performPendingSelfHostedDirectoryJumpIfNeeded() }
        } else {
            selfHostedStore.selectServer(jump.serverID)
        }
    }

    @MainActor
    private func syncExternalHomeSource() async {
        guard resolvedExternalSettings.isHomeExternalActive,
              let providerID = resolvedExternalSettings.activeHomeProviderID else {
            externalHomeSubTab = .online
            if let extVM = externalVM {
                externalBrowseState.invalidateNavigation(vm: extVM)
            }
            return
        }
        externalHomeSubTab = .online
        candidatePanelPresented = false
        let extVM = externalVM ?? resolvedExternalRegistry.browsingViewModel(settings: resolvedExternalSettings)
        if externalVM !== extVM {
            externalVM = extVM
        }
        if !externalBrowseState.hasStarted {
            externalBrowseState.hasStarted = true
            externalBrowseState.keyword = extVM.keyword
        }
        if pendingExternalDirectoryJump != nil {
            await performPendingExternalDirectoryJumpIfNeeded()
            return
        }
        if extVM.selectedProviderID != providerID {
            let query = externalBrowseState.keyword
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                extVM.beginProviderSwitch(providerID, keyword: query)
            }
            await extVM.selectProvider(providerID, keyword: query, forceReload: true)
        } else if !extVM.isLoading {
            if extVM.hasLoaded && !extVM.works.isEmpty && extVM.error == nil {
                extVM.resumeListMetadataEnrichment()
            } else {
                await extVM.loadInitialContent()
            }
        }
    }

    @MainActor
    private func performPendingExternalDirectoryJumpIfNeeded() async {
        guard let jump = pendingExternalDirectoryJump else { return }
        pendingExternalDirectoryJump = nil
        guard resolvedExternalSettings.isHomeExternalActive else {
            return
        }
        externalHomeSubTab = .online
        let extVM = externalVM ?? resolvedExternalRegistry.browsingViewModel(settings: resolvedExternalSettings)
        if externalVM !== extVM {
            externalVM = extVM
        }
        externalBrowseState.invalidateNavigation(vm: extVM)
        externalBrowseState.hasStarted = true
        externalBrowseState.keyword = ""
        let hidingSubtitles = UserDefaults.standard.bool(forKey: FileBrowserPreferencesKeys.hideSubtitles)
        _ = await extVM.jumpToDirectory(jump, forceRefresh: true, hidingSubtitles: hidingSubtitles)
        guard !Task.isCancelled else { return }
        scrollTopTrigger += 1
    }

    @MainActor
    private func performPendingSelfHostedDirectoryJumpIfNeeded() async {
        guard let jump = pendingSelfHostedDirectoryJump else { return }
        pendingSelfHostedDirectoryJump = nil
        guard selfHostedStore.activeServerID == jump.serverID else {
            return
        }
        selfHostedSubTab = .directory
        await selfHostedDirectoryVM.navigateToDirectory(
            rawWorkKey: jump.rawWorkKey,
            directoryPath: jump.directoryPath,
            forceRefresh: true
        )
        guard !Task.isCancelled else { return }
        if let recID = jump.savedRecordID,
           selfHostedDirectoryVM.error == nil,
           let target = jump.highlightTrackKey,
           selfHostedDirectoryVM.files.contains(where: { ($0.hash ?? $0.path) == target }) {
            ExternalPersonalLibraryStore.shared.clearFileTreeTrackRemoved(
                scope: .selfHosted(jump.serverID),
                trackIdentityKey: recID
            )
        }
        scrollTopTrigger += 1
    }

    private func applyHomePaginationObservers(to content: some View) -> some View {
        content
        // 标记列表身份补全后，重新应用依赖该身份的推荐过滤。
        .onChange(of: recommendation.markedPlaylistId) { _, newMarked in
            if let newMarked, isPersonalizedFeed, recommendation.state == .loaded {
                Task { await recommendation.loadFirst(subtitle: recommendSubtitle) }
            }
        }
        .onChange(of: recommendation.currentPage) { _, newPage in
            if personalizedPage != newPage { personalizedPage = newPage }
        }
        .onChange(of: recommendation.pageSize) { _, newPageSize in
            if personalizedPageSize != newPageSize { personalizedPageSize = newPageSize }
        }
        .onChange(of: publicRecommendation.currentPage) { _, newPage in
            if publicPage != newPage { publicPage = newPage }
        }
        .onChange(of: publicRecommendation.pageSize) { _, newPageSize in
            if publicPageSize != newPageSize { publicPageSize = newPageSize }
        }
    }

    private func applyHomeSheets(to content: some View) -> some View {
        content
        // 等榜单完成关闭后再导航登录，避免同时修改呈现状态与根路径。
        .sheet(isPresented: $showRanking) {
            RankingSheetHost(
                rankingService: rankingService,
                api: api,
                density: vm.density,
                onLogin: { settingsPresentation.present() }
            )
        }
        .sheet(isPresented: $showSourceSwitcherSheet) {
            HomeSourceSwitcherSheet(endpointStore: endpointStore)
        }
        .sheet(isPresented: $importCoordinator.isPresented, onDismiss: {
            if !importCoordinator.isExtracting && !importCoordinator.isCommitting {
                importCoordinator.dismissAndCleanup()
            }
        }) {
            LocalAudioImportSheet(
                onNavigateToStorage: {
                    importCoordinator.dismissAndCleanup()
                    settingsPresentation.present()
                },
                onCommittedWork: { _ in
                    if !showLocalAudioEntryOnHome {
                        showLocalAudioEntryOnHome = true
                    }
                    if isExternalHomeActive {
                        externalHomeSubTab = .local
                    }
                    if vm.feed != .local {
                        vm.beginFeedSwitch(.local)
                    }
                    vm.reloadLocalWorks(page: 1)
                }
            )
        }
        .sheet(item: $rjVerificationPage, onDismiss: {
            guard let retry = pendingRJVerificationRetry else { return }
            pendingRJVerificationRetry = nil
            Task {
                await rjCoordinator.retryProvider(retry.providerID, registry: resolvedExternalRegistry)
            }
        }) { page in
            if HentaiAsmrVerificationSession.isSourceURL(page.url) {
                HentaiAsmrVerificationView(url: page.url) {
                    pendingRJVerificationRetry = page
                }
            } else {
                JapaneseAsmrVerificationView(url: page.url) {
                    pendingRJVerificationRetry = page
                }
            }
        }
        .sheet(item: $previewDirectoryNode) { node in
            let epGroup = selfHostedDirectoryVM.videoEpisodes(for: node)
            FilePreviewView(
                node: node,
                api: api,
                videoEpisodes: epGroup.episodes,
                initialVideoEpisodeIndex: epGroup.initialIndex,
                onSwitchVideoToAudioOnly: { currentTime, epIndex in
                    let targetNode = epGroup.episodes.indices.contains(epIndex)
                        ? epGroup.episodes[epIndex].node : node
                    previewDirectoryNode = nil
                    playSelfHostedDirectoryVideoAudioOnly(node: targetNode, seekTo: currentTime, expandFullScreen: true)
                }
            )
            .environment(\.sourceRequestContext, selfHostedStore.activeImageRequestContext)
        }
        .modifier(
            ExternalBrowsePresentationModifier(
                vm: externalVM,
                state: externalBrowseState,
                settings: resolvedExternalSettings,
                registry: resolvedExternalRegistry
            )
        )
    }

    // MARK: - 顶栏与设置入口

    private var headerSection: some View {
        HStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text("Neiro")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .fixedSize()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        handleHeaderBrandTap()
                    }

                if selfHostedStore.hasConfiguredServers || resolvedExternalSettings.isHomeEntryAvailable {
                    Button {
                        searchFocused = false
                        showSourceSwitcherSheet = true
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text(verbatim: "/")
                                .font(.system(size: 13, weight: .regular))
                                .foregroundStyle(NeiroTheme.textTertiary.opacity(0.45))
                            Text(verbatim: headerActiveSourceName)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(isUsingAccentSourceName ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .frame(minHeight: 28, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(NeiroLocalization.string("切换来源"))
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            if isExternalHomeActive {
                let isBusy = isRJMultiSiteActiveOnExternal
                    ? (rjCoordinator.isLoading || !rjCoordinator.refreshingProviderIDs.isEmpty)
                    : (externalVM?.isLoading == true || externalVM?.isEnrichingMetadata == true)
                Button {
                    if isRJMultiSiteActiveOnExternal, let targetRJ = rjCoordinator.targetRJ,
                       let providerID = resolvedExternalSettings.activeHomeProviderID {
                        let playlistStatus = selfHostedStore.isSelfHostedActive ? [] : (recommendation.markedPlaylistId.map { [$0] } ?? [])
                        Task {
                            await rjCoordinator.search(
                                rj: targetRJ,
                                scope: .externalHome(providerID),
                                api: api,
                                registry: resolvedExternalRegistry,
                                settings: resolvedExternalSettings,
                                playlistStatus: playlistStatus
                            )
                        }
                    } else if let extVM = externalVM, !isExternalLocalActive {
                        externalBrowseState.performNavigation(vm: extVM, settings: resolvedExternalSettings) {
                            await extVM.refreshCurrentProvider()
                            return nil
                        }
                    }
                } label: {
                    Image(systemName: "arrow.2.circlepath")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(!isExternalLocalActive && !isBusy ? NeiroTheme.textPrimary : NeiroTheme.textTertiary)
                        .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion && !isExternalLocalActive && isBusy)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isExternalLocalActive || isBusy)
                .accessibilityLabel("刷新当前网站")
            } else {
                if showBlindBoxEntryOnHome {
                    Button {
                        searchFocused = false
                        floatingPanel.present(
                            BlindBoxFloatingCard(
                                api: api,
                                onRevealAndPlay: { work in
                                    path.append(.work(work))
                                },
                                onDismiss: {
                                    floatingPanel.dismiss()
                                }
                            )
                        )
                    } label: {
                        Image(systemName: "sparkles")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(NeiroLocalization.string("随心漫游"))
                    .accessibilityHint(NeiroLocalization.string("从声海中随心漫游作品试听与偶遇"))
                }

                if selfHostedStore.isSelfHostedActive {
                    selfHostedRefreshButton
                }

                if showRankingEntryOnHome && !selfHostedStore.isSelfHostedActive {
                    Button { showRanking = true } label: {
                        Image(systemName: "chart.bar.xaxis")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("榜单")
                    .accessibilityHint("查看 ASMR.ONE 官方日周月榜")
                }
            }

            Button {
                searchFocused = false
                settingsPresentation.present()
            } label: {
                homeAccountAvatar(size: 40, iconFontSize: 20, iconWeight: .medium)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("我的")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private var selfHostedRefreshButton: some View {
        let isLocalTab = vm.feed == .local || (isSelfHostedDirectoryMode && selfHostedSubTab == .local)
        let isFeedBusy = isSelfHostedDirectoryActive
            ? selfHostedDirectoryVM.isLoading
            : (hasActiveSearch ? searchVM.isLoading : vm.isLoading)
        let isBusy = !isLocalTab && (isRefreshingSelfHosted || isFeedBusy)
        return Button {
            guard !isLocalTab, !isBusy else { return }
            Task {
                isRefreshingSelfHosted = true
                defer { isRefreshingSelfHosted = false }
                await selfHostedStore.refreshActiveServerCapabilities()
                if isSelfHostedDirectoryActive {
                    await selfHostedDirectoryVM.reload()
                } else if hasActiveSearch {
                    await searchVM.reloadActive(bypassCache: true)
                } else if vm.feed != .personalized {
                    await vm.reloadCurrentPage(bypassSnapshot: true)
                }
                NotificationCenter.default.post(name: .selfHostedCatalogRefreshed, object: nil)
            }
        } label: {
            Image(systemName: "arrow.2.circlepath")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(!isLocalTab && !isBusy ? NeiroTheme.textPrimary : NeiroTheme.textTertiary)
                .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion && isBusy)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isLocalTab || isBusy)
        .accessibilityLabel(NeiroLocalization.string("刷新当前网站"))
    }

    /// 首页标题静默 5 连击切换设置中的运行日志入口，不渲染次数角标或按压闪动。
    private func handleHeaderBrandTap() {
        let now = Date()
        if now.timeIntervalSince(lastLogTitleTapAt) > 0.9 {
            logTitleTapCount = 0
        }
        lastLogTitleTapAt = now
        logTitleTapCount += 1
        guard logTitleTapCount >= 5 else { return }
        logTitleTapCount = 0
        NeiroHaptics.impact(.light)
        let enabled = NeiroLogCenter.shared.toggleEntryVisibility()
        ClipboardFeedback.showToast(message: enabled ? "已启用运行日志" : "已隐藏运行日志入口")
    }

    private var stickyExtraOffset: CGFloat {
        if isExternalHomeActive {
            guard isExternalOnlineActive, let extVM = externalVM else { return 0 }
            return (extVM.selectedEntity != nil || !extVM.selectedKeywordFilters.isEmpty) ? 42 : 0
        }
        let clipboardOffset: CGFloat = (clipboardCoordinator.isBannerVisible && clipboardCoordinator.detectedMatch != nil) ? 52 : 0
        let chipsOffset: CGFloat = searchVM.tokens.isEmpty ? 0 : 46
        return clipboardOffset + chipsOffset
    }

    /// 上滑浏览作品时在顶部显现的单行渐变吸顶栏。
    private var compactStickyHeader: some View {
        HStack(spacing: 8) {
            Text("Neiro")
                .font(.system(size: 13.5, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 7.5)
                .padding(.vertical, 2.5)
                .background(NeiroTheme.accentCrimson,
                            in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))

            if isExternalHomeActive {
                compactStickyHeaderExternalContent
            } else {
                compactStickyHeaderStandardContent
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 16)
        .background(NeiroTopFadeGradient())
    }

    @ViewBuilder
    private var compactStickyHeaderExternalContent: some View {
        if showLocalAudioEntryOnHome {
            NeiroCompactMenu(minHitWidth: 0, minHitHeight: 32) {
                NeiroMenuButton("在线", isSelected: externalHomeSubTab == .online) {
                    externalHomeSubTab = .online
                }
                Divider().padding(.horizontal, 14)
                NeiroMenuButton("本地", isSelected: externalHomeSubTab == .local) {
                    switchExternalToLocalTab()
                }
            } label: {
                HStack(spacing: 3) {
                    Text(externalHomeSubTab == .local ? "本地" : "在线")
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(NeiroTheme.textPrimary)
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }

        if isExternalLocalActive {
            NeiroCompactMenu(minHitWidth: 0, minHitHeight: 32) {
                ForEach(LocalWorksOrder.allCases) { o in
                    NeiroMenuButton(LocalizedStringKey(o.menuLabel), isSelected: vm.localOrder == o) {
                        vm.selectLocalOrder(o)
                    }
                    if o != LocalWorksOrder.allCases.last {
                        Divider().padding(.horizontal, 14)
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(LocalizedStringKey(vm.localOrder.menuLabel))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(NeiroTheme.textSecondary)
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else if isRJMultiSiteActiveOnExternal {
            Spacer(minLength: 0)
        } else if let extVM = externalVM {
            let sortOrders = ExternalSourceBrowseState.sortFilterOrders(for: extVM.selectedProviderID)
            if !sortOrders.isEmpty {
                NeiroCompactMenu(minHitWidth: 0, minHitHeight: 32) {
                    ForEach(sortOrders, id: \.self) { order in
                        let selected = extVM.selectedSortOrder == order
                            && (extVM.selectedProviderID != ExternalSourceID.asmr18Fans || order != .latest || extVM.selectedCategory == nil)
                        let title = ExternalSourceBrowseState.sortOrderTitle(order, for: extVM.selectedProviderID)
                        NeiroMenuButton(LocalizedStringKey(title), isSelected: selected) {
                            guard !selected else { return }
                            let query = externalBrowseState.keyword
                            externalBrowseState.performNavigation(vm: extVM, settings: resolvedExternalSettings) {
                                await extVM.selectSortOrder(order, keyword: query)
                                return nil
                            }
                        }
                        if order != sortOrders.last {
                            Divider().padding(.horizontal, 14)
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(LocalizedStringKey(ExternalSourceBrowseState.sortOrderTitle(extVM.selectedSortOrder, for: extVM.selectedProviderID)))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }

        Spacer(minLength: 4)

        HStack(spacing: 2) {
            if isExternalLocalActive {
                compactOrderDirectionButton
                compactLocalImportButton
                compactSubtitleButton
                compactDensityButton
            } else if isRJMultiSiteActiveOnExternal {
                Text("\(rjCoordinator.mergedWorks.count) 部")
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.trailing, 4)
            } else if let extVM = externalVM {
                if extVM.showsResultCountLabel, let totalCount = extVM.totalCount {
                    Text("\(totalCount) 部")
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.trailing, 4)
                }
                if !ExternalSourceBrowseState.sortFilterOrders(for: extVM.selectedProviderID).isEmpty {
                    ExternalLayoutModeToggleButton(compact: true)
                }
            }
            compactHeaderSearchAndAvatarButtons
        }
    }

    @ViewBuilder
    private var compactStickyHeaderStandardContent: some View {
                if isSelfHostedDirectoryMode {
                    NeiroCompactMenu(minHitWidth: 0, minHitHeight: 32) {
                        ForEach(selfHostedAvailableSubTabs, id: \.self) { tab in
                            NeiroMenuButton(verbatim: selfHostedSubTabLabel(for: tab), isSelected: selfHostedSubTab == tab) {
                                switchSelfHostedSubTab(tab)
                            }
                            if tab != selfHostedAvailableSubTabs.last {
                                Divider().padding(.horizontal, 14)
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(selfHostedSubTabLabel(for: selfHostedSubTab))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else if !hasActiveSearch && availableFeeds.count > 1 {
                    NeiroCompactMenu(minHitWidth: 0, minHitHeight: 32) {
                        ForEach(availableFeeds) { feed in
                            NeiroMenuButton(feedTitleKey(for: feed), isSelected: vm.feed == feed) {
                                guard vm.feed != feed else { return }
                                if feed == .personalized || feed == .local {
                                    vm.beginFeedSwitch(feed)
                                } else {
                                    vm.beginFeedSwitch(feed)
                                    Task { await vm.loadFirst() }
                                }
                            }
                            if feed != availableFeeds.last {
                                Divider().padding(.horizontal, 14)
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(feedTitleKey(for: vm.feed))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                if showsSortControls && !isSelfHostedDirectoryActive {
                    if isLocalFeedActive {
                        NeiroCompactMenu(minHitWidth: 0, minHitHeight: 32) {
                            ForEach(LocalWorksOrder.allCases) { o in
                                NeiroMenuButton(LocalizedStringKey(o.menuLabel), isSelected: vm.localOrder == o) {
                                    vm.selectLocalOrder(o)
                                }
                                if o != LocalWorksOrder.allCases.last {
                                    Divider().padding(.horizontal, 14)
                                }
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Text(LocalizedStringKey(vm.localOrder.menuLabel))
                                    .lineLimit(1)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 8.5, weight: .semibold))
                            }
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .frame(minHeight: 32)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else {
                        NeiroCompactMenu(minHitWidth: 0, minHitHeight: 32) {
                            ForEach(WorkOrder.displayCases) { o in
                                NeiroMenuButton(LocalizedStringKey(o.menuLabel), isSelected: activeOrder == o) {
                                    Task { await selectActiveOrder(o) }
                                }
                                .disabled(o.requiresAccount && !auth.isCloudAuthenticated)
                                if o != WorkOrder.displayCases.last {
                                    Divider().padding(.horizontal, 14)
                                }
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Text(LocalizedStringKey(activeOrder.displayLabel(sort: activeSort)))
                                    .lineLimit(1)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 8.5, weight: .semibold))
                            }
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .frame(minHeight: 32)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

            Spacer(minLength: 4)

            HStack(spacing: 2) {
                if isSelfHostedDirectoryActive {
                    Text("\(selfHostedDirectoryVM.totalCount) 部")
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.trailing, 4)
                } else {
                    if showsSortControls {
                        compactOrderDirectionButton
                    }
                    if isLocalFeedActive {
                        compactLocalImportButton
                    }
                    compactSubtitleButton
                    compactDensityButton
                }
                compactHeaderSearchAndAvatarButtons
            }
    }

    @ViewBuilder
    private var compactHeaderSearchAndAvatarButtons: some View {
        Button {
            scrollTopTrigger &+= 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                searchFocused = true
            }
        } label: {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(NeiroTheme.textPrimary)
                .frame(width: 30, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("搜索")

        Button {
            searchFocused = false
            settingsPresentation.present()
        } label: {
            homeAccountAvatar(size: 28, iconFontSize: 16, iconWeight: .medium)
                .frame(width: 32, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("我的")
    }

    /// 右上角头像：主站为圆形、自建服为正六边形、外源网站为方圆角；未上传时统一展示纯线性图标。
    @ViewBuilder
    private func homeAccountAvatar(size: CGFloat, iconFontSize: CGFloat, iconWeight: Font.Weight) -> some View {
        let _ = avatarStore.avatarRevision
        if let extID = resolvedExternalSettings.activeHomeProviderID, isExternalHomeActive {
            if let extAvatar = avatarStore.exositeAvatar(preferredLegacyProviderID: extID) {
                AvatarView(
                    image: extAvatar,
                    size: size,
                    cornerRadius: size >= 36 ? 11 : 7.5,
                    shapeKind: .roundedSquare(size >= 36 ? 11 : 7.5),
                    strokeWidth: 0.5,
                    strokeColor: NeiroTheme.hairline,
                    shadowColor: .black.opacity(0.04),
                    shadowRadius: 2,
                    shadowY: 1
                )
            } else {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: iconFontSize, weight: iconWeight))
                    .foregroundStyle(NeiroTheme.textPrimary)
            }
        } else if let activeServer = selfHostedStore.activeServer {
            if let serverAvatar = avatarStore.avatar(forSelfHostedServerID: activeServer.id) {
                AvatarView(
                    image: serverAvatar,
                    size: size,
                    shapeKind: .roundedHexagon,
                    strokeWidth: 0.5,
                    strokeColor: NeiroTheme.hairline,
                    shadowColor: .black.opacity(0.04),
                    shadowRadius: 2,
                    shadowY: 1
                )
            } else {
                Image(systemName: "server.rack")
                    .font(.system(size: iconFontSize, weight: iconWeight))
                    .foregroundStyle(NeiroTheme.textPrimary)
            }
        } else if let avatar = avatarStore.currentAvatar {
            AvatarView(
                image: avatar,
                size: size,
                strokeWidth: 0.5,
                strokeColor: NeiroTheme.hairline,
                shadowColor: .black.opacity(0.04),
                shadowRadius: 2,
                shadowY: 1
            )
        } else {
            Image(systemName: "person")
                .symbolVariant(.none)
                .font(.system(size: iconFontSize, weight: iconWeight))
                .foregroundStyle(NeiroTheme.textPrimary)
        }
    }

    private var compactOrderDirectionButton: some View {
        Button {
            Task { await toggleActiveSortDirection() }
        } label: {
            Image(systemName: (isLocalFeedActive || activeOrder.supportsDirection) ? "arrow.up.arrow.down" : "shuffle")
                .font(.system(size: 13))
                .foregroundStyle(
                    isLocalFeedActive
                        ? (vm.localSort == .asc ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                        : (activeOrder.supportsDirection && activeSort == .asc ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                )
                .frame(width: 28, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var compactSubtitleButton: some View {
        Button {
            Task { await toggleActiveSubtitle() }
        } label: {
            Image(systemName: activeSubtitle ? "captions.bubble.fill" : "captions.bubble")
                .font(.system(size: 13))
                .foregroundStyle(activeSubtitle ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                .frame(width: 28, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var compactDensityButton: some View {
        Button {
            vm.density = vm.density == .detail ? .compact : .detail
        } label: {
            Image(systemName: vm.density == .detail ? "rectangle.grid.1x2" : "square.grid.2x2")
                .font(.system(size: 13))
                .foregroundStyle(NeiroTheme.textSecondary)
                .frame(width: 28, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 常驻搜索框

    private var searchSection: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(NeiroTheme.textSecondary)
            TextField("搜索作品、声优、社团、RJ号…", text: $searchVM.draftText)
                .font(.subheadline)
                .submitLabel(.search)
                .focused($searchFocused)
                .onSubmit {
                    submitMainHomeSearch()
                }
                // 清空输入只影响编辑草稿；退出搜索由独立操作重置已提交条件。
            if !searchVM.draftText.isEmpty {
                Button {
                    searchVM.draftText = ""
                    candidatePanelPresented = recordSearchHistory
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空输入")
            }
            if hasActiveSearch {
                Button {
                    searchVM.reset()
                    rjCoordinator.reset()
                } label: {
                    Text("退出搜索")
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                .foregroundStyle(NeiroTheme.accentText)
                .frame(minHeight: 28)
                .accessibilityLabel("退出搜索")
                .accessibilityHint("清空所有搜索条件并返回首页推荐")
            }
            Button {
                searchFocused = false
                let activeServer = selfHostedStore.activeServer
                let allowedNamespaces: [AdvancedNamespace]
                let allowsExclusion: Bool
                if selfHostedStore.isSelfHostedActive {
                    let rawNames = activeServer?.resolvedSearchNamespaces ?? SelfHostedServerProfile.standardKikoeruSearchNamespaces
                    let mapped = rawNames.compactMap { AdvancedNamespace(rawValue: $0) }
                    allowedNamespaces = mapped.isEmpty ? [.plain] : mapped
                    allowsExclusion = activeServer?.supportsExcludeSearch ?? false
                } else {
                    allowedNamespaces = AdvancedNamespace.allCases
                    allowsExclusion = true
                }
                floatingPanel.presentSheet(
                    AdvancedSearchView(
                        searchVM: searchVM,
                        allowedNamespaces: allowedNamespaces,
                        allowsExclusion: allowsExclusion
                    ),
                    detents: [.medium, .large]
                )
            } label: {
                HStack(spacing: 4) {
                    Text("高级")
                    Image(systemName: "sliders.horizontal.3")
                        .font(.system(size: 13))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                .foregroundStyle(NeiroTheme.accentText)
                .frame(minHeight: 28)
            .accessibilityLabel("高级搜索")
            .accessibilityHint("不输入 $ 也能添加标签/声优/社团等条件")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 40)
        .neiroCardSurface(cornerRadius: 12)
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
    }

    private var externalSearchSection: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(NeiroTheme.textSecondary)
            TextField("搜索或留空浏览", text: $externalBrowseState.keyword)
                .font(.subheadline)
                .submitLabel(.search)
                .focused($searchFocused)
                .onSubmit {
                    submitHomeExternalSearch()
                }
            if !externalBrowseState.keyword.isEmpty {
                Button {
                    externalBrowseState.keyword = ""
                    externalHistoryPresented = false
                    submitHomeExternalSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空输入")
            }
            if isRJMultiSiteActiveOnExternal {
                Button {
                    externalBrowseState.keyword = ""
                    externalHistoryPresented = false
                    rjCoordinator.reset()
                    submitHomeExternalSearch()
                } label: {
                    Text("退出搜索")
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                .foregroundStyle(NeiroTheme.accentText)
                .frame(minHeight: 28)
                .accessibilityLabel("退出搜索")
                .accessibilityHint("清空所有搜索条件并返回首页推荐")
            }
            Button {
                submitHomeExternalSearch()
            } label: {
                Text("搜索")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(minWidth: 36, minHeight: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("搜索")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 40)
        .neiroCardSurface(cornerRadius: 12)
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
    }

    private var selfHostedDirectorySearchSection: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(NeiroTheme.textSecondary)
            TextField("搜索或留空浏览", text: $selfHostedDirectoryVM.draftKeyword)
                .font(.subheadline)
                .submitLabel(.search)
                .focused($searchFocused)
                .onSubmit {
                    searchFocused = false
                    Task { await selfHostedDirectoryVM.submitSearch() }
                }
            if !selfHostedDirectoryVM.draftKeyword.isEmpty || selfHostedDirectoryVM.isSearching {
                Button {
                    searchFocused = false
                    Task { await selfHostedDirectoryVM.clearSearch() }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空输入")
            }
            Button {
                searchFocused = false
                Task { await selfHostedDirectoryVM.submitSearch() }
            } label: {
                Text("搜索")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(minWidth: 36, minHeight: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("搜索")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 40)
        .neiroCardSurface(cornerRadius: 12)
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
    }

    private func submitMainHomeSearch() {
        searchFocused = false
        candidatePanelPresented = false
        let expr = searchVM.buildExpression()
        if HomeRJSearchCoordinator.shouldAggregateOfficialHome(
            settings: resolvedExternalSettings,
            isSelfHosted: selfHostedStore.isSelfHostedActive
        ), let rj = HomeRJSearchCoordinator.strictRJQuery(fromSearchExpression: expr) {
            searchVM.commitExternalHandledQuery(expr)
            let playlistStatus = recommendation.markedPlaylistId.map { [$0] } ?? []
            Task {
                await rjCoordinator.search(
                    rj: rj,
                    scope: .officialMain,
                    api: api,
                    registry: resolvedExternalRegistry,
                    settings: resolvedExternalSettings,
                    playlistStatus: playlistStatus
                )
            }
        } else {
            rjCoordinator.reset()
            Task { await searchVM.submit() }
        }
    }

    private func submitMainHistoryItem(_ item: String) {
        candidatePanelPresented = false
        searchFocused = false
        if HomeRJSearchCoordinator.shouldAggregateOfficialHome(
            settings: resolvedExternalSettings,
            isSelfHosted: selfHostedStore.isSelfHostedActive
        ), let rj = HomeRJSearchCoordinator.strictRJQuery(fromSearchExpression: item) {
            searchVM.draftText = ""
            searchVM.commitExternalHandledQuery(item)
            let playlistStatus = recommendation.markedPlaylistId.map { [$0] } ?? []
            Task {
                await rjCoordinator.search(
                    rj: rj,
                    scope: .officialMain,
                    api: api,
                    registry: resolvedExternalRegistry,
                    settings: resolvedExternalSettings,
                    playlistStatus: playlistStatus
                )
            }
        } else {
            rjCoordinator.reset()
            Task { await searchVM.searchHistoryItem(item) }
        }
    }

    private func submitHomeExternalSearch() {
        searchFocused = false
        externalHistoryPresented = false
        guard let extVM = externalVM else { return }
        externalHomeSubTab = .online
        let trimmed = externalBrowseState.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedExternalSettings.isHomeEntryAvailable && !trimmed.isEmpty {
            searchVM.recordSharedHistoryQuery(trimmed)
        }
        if let providerID = resolvedExternalSettings.activeHomeProviderID,
           HomeRJSearchCoordinator.shouldAggregateExternalHome(settings: resolvedExternalSettings, providerID: providerID),
           let rj = HomeRJSearchCoordinator.strictRJQuery(trimmed) {
            externalBrowseState.invalidateNavigation(vm: extVM)
            let playlistStatus = selfHostedStore.isSelfHostedActive ? [] : (recommendation.markedPlaylistId.map { [$0] } ?? [])
            Task {
                await rjCoordinator.search(
                    rj: rj,
                    scope: .externalHome(providerID),
                    api: api,
                    registry: resolvedExternalRegistry,
                    settings: resolvedExternalSettings,
                    playlistStatus: playlistStatus
                )
            }
        } else {
            rjCoordinator.reset()
            externalBrowseState.submitSearch(vm: extVM, settings: resolvedExternalSettings)
        }
    }

    private func submitExternalHistoryItem(_ item: String) {
        externalHistoryPresented = false
        searchFocused = false
        let extracted = HomeRJSearchCoordinator.externalSearchQuery(fromHistoryItem: item)
        guard !extracted.isEmpty else { return }
        externalBrowseState.keyword = extracted
        submitHomeExternalSearch()
    }

    @MainActor
    private func handleExternalSettingsSwitch() {
        candidatePanelPresented = false
        externalHistoryPresented = false
        searchFocused = false

        if !resolvedExternalSettings.isHomeEntryAvailable {
            if rjCoordinator.isActive {
                rjCoordinator.reset()
                if hasActiveSearch && !selfHostedStore.isSelfHostedActive {
                    Task { await searchVM.reloadActive() }
                }
            }
            return
        }

        if let providerID = resolvedExternalSettings.activeHomeProviderID, isExternalHomeActive {
            if rjCoordinator.isActive && rjCoordinator.activeScope != .externalHome(providerID) {
                rjCoordinator.reset()
            }
        } else if !selfHostedStore.isSelfHostedActive {
            if rjCoordinator.isActive && rjCoordinator.activeScope != .officialMain {
                rjCoordinator.reset()
            }
            if hasActiveSearch,
               !rjCoordinator.isActive,
               let rj = HomeRJSearchCoordinator.strictRJQuery(fromSearchExpression: searchVM.activeExpression) {
                let playlistStatus = recommendation.markedPlaylistId.map { [$0] } ?? []
                Task {
                    await rjCoordinator.search(
                        rj: rj,
                        scope: .officialMain,
                        api: api,
                        registry: resolvedExternalRegistry,
                        settings: resolvedExternalSettings,
                        playlistStatus: playlistStatus
                    )
                }
            }
        }
    }

    // MARK: - 结构化条件

    private var chipsSection: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(searchVM.tokens, id: \.self) { token in
                    chipView(token)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
    }

    private func chipView(_ token: SearchToken) -> some View {
        HStack(spacing: 4) {
            Text(tokenDisplayText(token))
            Button {
                searchVM.removeToken(token)
                submitMainHomeSearch()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("移除筛选")
        }
        .neiroSelection(isSelected: true, compact: true)
        .accessibilityLabel(tokenDisplayText(token))
        .accessibilityHint("双击切换包含/排除")
        .onTapGesture(count: 2) {
            if let toggled = searchVM.toggleToken(token) {
                _ = toggled
                submitMainHomeSearch()
            }
        }
    }

    private func tokenDisplayText(_ token: SearchToken) -> String {
        switch token {
        case .plainText(let t):
            return t
        case .excludeText(let t):
            return "-\(t)"
        case .structured(let ns, let v, let negated):
            return "\(negated ? "-" : "")\(ns.displayName)：\(v)"
        }
    }

    // MARK: - 候选面板

    private var candidatePanel: some View {
        // 显式读取候选缓存状态，确保索引加载完成后刷新面板。
        let _ = (searchVM.candidateIndex.tags.count,
                 searchVM.candidateIndex.vas.count,
                 searchVM.candidateIndex.circles.count)
        let items = searchVM.suggestions(limit: 40)
        let kindState: SearchCandidateIndex.LoadState? = neededCandidateKind.map {
            searchVM.candidateIndex.state(for: $0)
        }
        let isTransient: Bool = kindState.map { state in
            if case .loading = state { return true }
            if case .error = state { return true }
            return false
        } ?? false
        let isDraftEmpty = self.isDraftEmpty
        let history = searchVM.history

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(NeiroLocalization.string(isDraftEmpty ? "搜索历史" : "候选"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(FloatingPanelTheme.secondaryText)
                Spacer()
                if isDraftEmpty && !history.isEmpty {
                    Button(action: { searchVM.clearHistory() }) {
                        Text("清除")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .frame(minHeight: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空")
                }
                NeiroPanelCloseButton(font: .caption.weight(.semibold)) {
                    candidatePanelPresented = false
                    searchFocused = false
                }
                .accessibilityLabel("关闭")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            if let kind = neededCandidateKind {
                let state = searchVM.candidateIndex.state(for: kind)
                if case .loading = state {
                    HStack(spacing: 6) {
                        ProgressView().scaleEffect(0.7)
                        Text("加载\(kind.displayName.neiroLocalized)索引…")
                            .font(.caption)
                            .foregroundStyle(FloatingPanelTheme.secondaryText)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                } else if case .error = state {
                    HStack(spacing: 6) {
                        Image(systemName: "wifi.exclamationmark")
                            .font(.caption)
                        Text("\(kind.displayName.neiroLocalized)索引加载失败")
                            .font(.caption)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Button("重试") { Task { await searchVM.candidateIndex.retry(kind) } }
                            .buttonStyle(NeiroCompactTextActionStyle(font: .caption.weight(.semibold)))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(NeiroTheme.controlFill))
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)
                    .accessibilityLabel(String(format: NeiroLocalization.string("%@索引加载失败，可重试"),
                                              kind.displayName.neiroLocalized))
                }
            }
            if isDraftEmpty {
                if history.isEmpty {
                    if !isTransient {
                        Text("输入关键词，或点「高级」按标签/声优/社团等条件搜索")
                            .font(.caption)
                            .foregroundStyle(FloatingPanelTheme.tertiaryText)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                    }
                } else {
                    FlowLayout(spacing: 8) {
                        ForEach(history, id: \.self) { item in
                            HStack(spacing: 4) {
                                Text(verbatim: HomeRJSearchCoordinator.historyChipDisplayText(for: item))
                                    .font(.caption)
                                    .foregroundStyle(NeiroTheme.textPrimary)
                                    .lineLimit(1)
                                Button {
                                    searchVM.removeHistory(item)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(NeiroTheme.textTertiary)
                                        .frame(width: 14, height: 14)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("删除")
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(NeiroTheme.controlFill)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(NeiroTheme.hairline, lineWidth: 0.5)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .onTapGesture {
                                submitMainHistoryItem(item)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
            } else if items.isEmpty {
                if !isTransient {
                    Text("输入关键词，或点「高级」按标签/声优/社团等条件搜索")
                        .font(.caption)
                        .foregroundStyle(FloatingPanelTheme.tertiaryText)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                }
            } else if items.count <= 6 {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(items) { suggestion in
                        candidateRow(suggestion)
                    }
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(items) { suggestion in
                            candidateRow(suggestion)
                        }
                    }
                }
                .frame(maxHeight: 280)
            }
        }
        .neiroPanelSurface(cornerRadius: 12)
        // 水平边距由锚点定位层统一计算，避免 frame 与 padding 叠加造成超宽。
        .padding(.bottom, 14)
        // 只加载当前命名空间的索引，避免无关实体请求。
        .task(id: neededCandidateKind) {
            if let kind = neededCandidateKind {
                await searchVM.candidateIndex.ensureLoaded(kind)
            }
        }
    }

    /// 只有结构化命名空间触发实体索引加载，普通文本不发起索引请求。
    private var neededCandidateKind: SearchCandidateIndex.Kind? {
        let raw = searchVM.draftText.lowercased()
        if raw.contains("$tag:") || raw.contains("$-tag:") || raw.contains("$tagw:") || raw.contains("$-tagw:") { return .tag }
        if raw.contains("$va:") || raw.contains("$-va:") { return .va }
        if raw.contains("$circle:") || raw.contains("$-circle:") { return .circle }
        return nil
    }

    private func candidateRow(_ suggestion: SearchSuggestion) -> some View {
        HStack(spacing: 10) {
            Image(systemName: candidateIcon(suggestion))
                .font(.system(size: 13))
                .foregroundStyle(FloatingPanelTheme.secondaryText)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 8) {
                Text(suggestion.displayText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(FloatingPanelTheme.primaryText)
                    .lineLimit(1)
                if !suggestion.description.isEmpty {
                    Text(suggestion.description)
                        .font(.caption2)
                        .foregroundStyle(FloatingPanelTheme.tertiaryText)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .accessibilityLabel(suggestion.displayText)
        .blockContextMenu(target: suggestion.blockTarget, onOpen: { applySuggestion(suggestion) })
    }

    private func candidateIcon(_ suggestion: SearchSuggestion) -> String {
        if suggestion.isNamespacePrompt { return "tag.fill" }
        guard let token = suggestion.token else { return "magnifyingglass" }
        switch token {
        case .plainText: return "text.magnifyingglass"
        case .excludeText: return "minus.circle"
        case .structured(let ns, _, let negated):
            if negated { return "minus.circle" }
            switch ns {
            case .tag:     return "tag"
            case .tagw:    return "tag.slash"
            case .va:     return "mic"
            case .circle: return "person.3"
            case .rate:   return "star"
            case .price:  return "yensign"
            case .sell:   return "cart"
            case .age:    return "18.circle"
            case .duration: return "clock"
            case .lang:     return "globe"
            }
        }
    }

    private func applySuggestion(_ suggestion: SearchSuggestion) {
        if suggestion.isNamespacePrompt, let ns = suggestion.namespace {
            let prefix = suggestion.namespaceNegated ? "$-" : "$"
            searchVM.draftText = "\(prefix)\(ns.rawValue):"
            return
        }
        if let token = suggestion.token {
            searchFocused = false
            // 搜索进行中保留已提交条件；否则基于当前草稿追加。
            Task { await searchVM.addTokensToActiveSearch([token]) }
        }
    }


    // MARK: - 频道选择

    private var isLocalFeedActive: Bool {
        if isExternalHomeActive {
            return isExternalLocalActive
        }
        return !hasActiveSearch && vm.feed == .local
    }

    private func feedTitleKey(for feed: HomeFeed) -> LocalizedStringKey {
        if selfHostedStore.isSelfHostedActive && feed == .latest {
            return "在线"
        }
        return feed.label
    }

    private func switchExternalToLocalTab() {
        externalHomeSubTab = .local
        if vm.feed != .local {
            vm.beginFeedSwitch(.local)
        } else {
            vm.reloadLocalWorks()
        }
    }

    private var externalFeedSelector: some View {
        HStack(spacing: 8) {
            Button {
                externalHomeSubTab = .online
            } label: {
                Text("在线")
                    .frame(maxWidth: .infinity)
                    .neiroSelection(isSelected: externalHomeSubTab == .online)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("在线")
            .accessibilityAddTraits(externalHomeSubTab == .online ? .isSelected : [])

            Button {
                switchExternalToLocalTab()
            } label: {
                Text("本地")
                    .frame(maxWidth: .infinity)
                    .neiroSelection(isSelected: externalHomeSubTab == .local)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("本地")
            .accessibilityAddTraits(externalHomeSubTab == .local ? .isSelected : [])
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 5)
    }

    private var selfHostedFeedSelector: some View {
        HStack(spacing: 8) {
            ForEach(selfHostedAvailableSubTabs, id: \.self) { tab in
                let isCurrent = selfHostedSubTab == tab
                let label = selfHostedSubTabLabel(for: tab)
                Button {
                    switchSelfHostedSubTab(tab)
                } label: {
                    Text(label)
                        .frame(maxWidth: .infinity)
                        .neiroSelection(isSelected: isCurrent)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(label)
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 5)
    }

    private func selfHostedSubTabLabel(for tab: SelfHostedHomeSubTab) -> String {
        switch tab {
        case .works:
            return NeiroLocalization.string("作品")
        case .directory:
            return selfHostedDirectoryTabTitle
        case .local:
            return NeiroLocalization.string("本地")
        }
    }

    private func switchSelfHostedSubTab(_ tab: SelfHostedHomeSubTab) {
        candidatePanelPresented = false
        searchFocused = false
        if hasActiveSearch {
            searchVM.reset()
            rjCoordinator.reset()
        }
        guard selfHostedSubTab != tab else {
            if tab == .directory {
                Task { await selfHostedDirectoryVM.goToRoot() }
            }
            return
        }
        selfHostedSubTab = tab
        switch tab {
        case .works:
            if vm.feed != .latest {
                let didRestore = vm.beginFeedSwitch(.latest)
                if !didRestore {
                    Task { await vm.loadFirst() }
                }
            } else if !vm.hasLoadedOnce || (vm.works.isEmpty && !vm.isLoading) || vm.error != nil {
                Task { await vm.loadFirst() }
            }
        case .directory:
            if vm.feed == .local {
                vm.beginFeedSwitch(.latest)
            }
            Task { await selfHostedDirectoryVM.loadInitialIfNeeded() }
        case .local:
            if vm.feed != .local {
                vm.beginFeedSwitch(.local)
            } else {
                vm.reloadLocalWorks()
            }
        }
    }

    private func selfHostedDirectoryResumePosition(for entry: SelfHostedDirectoryEntry, node: TrackNode) -> Double? {
        guard let server = selfHostedStore.activeServer else { return nil }
        let scope: ExternalLibraryScope = .selfHosted(server.id)
        let rawWorkKey = selfHostedDirectoryVM.navigationStack.last?.path ?? "root"
        let ctx = FileTreeTrackMarkingContext(
            scope: scope,
            providerID: "selfhosted",
            instanceID: server.storageAccountKey,
            twoLetterCode: "自建",
            directoryPath: selfHostedDirectoryVM.navigationStack.map(\.name).joined(separator: " / "),
            rawWorkKey: rawWorkKey,
            selfHostedWorkID: entry.workId,
            artworkURLString: nil
        )
        return ctx.statusSummary(for: node).resumePosition
    }

    private func openSelfHostedDirectoryEntry(_ entry: SelfHostedDirectoryEntry, seekTo explicitPosition: Double? = nil) {
        guard let node = entry.asTrackNode() else { return }
        if node.isAudio, let queue = selfHostedDirectoryVM.playbackQueue(for: entry) {
            let resumePosition = explicitPosition ?? selfHostedDirectoryResumePosition(for: entry, node: node)
            NeiroVideoPlaybackCoordinator.shared.stopAllPiP()
            AudioPlayerService.shared.playQueue(queue.tracks, from: queue.startIndex, seekTo: resumePosition)
        } else {
            previewDirectoryNode = node
        }
    }

    private func playSelfHostedDirectoryVideoAudioOnly(node: TrackNode, seekTo position: Double?, expandFullScreen: Bool) {
        guard let queue = selfHostedDirectoryVM.videoAudioOnlyPlaybackQueue(for: node) else { return }
        NeiroVideoPlaybackCoordinator.shared.stopAllPiP()
        AudioPlayerService.shared.playQueue(queue.tracks, from: queue.startIndex, seekTo: position)
        if expandFullScreen {
            NeiroVideoPlaybackCoordinator.shared.scheduleExpandedAudioPlayer(playerCoordinator: playerCoordinator)
        }
    }

    private var availableFeeds: [HomeFeed] {
        if selfHostedStore.isSelfHostedActive {
            return showLocalAudioEntryOnHome ? [.latest, .local] : [.latest]
        }
        return showLocalAudioEntryOnHome ? HomeFeed.allCases : HomeFeed.onlineCases
    }

    private var feedSelector: some View {
        HStack(spacing: 8) {
            ForEach(availableFeeds) { feed in
                feedTab(feed)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 5)
    }

    private func feedTab(_ feed: HomeFeed) -> some View {
        let isCurrent = vm.feed == feed
        return Button {
            if hasActiveSearch {
                searchVM.reset()
                rjCoordinator.reset()
            }
            guard vm.feed != feed else { return }
            if feed == .personalized {
                vm.beginFeedSwitch(.personalized)
            } else {
                let didRestore = vm.beginFeedSwitch(feed)
                if !didRestore {
                    Task { await vm.loadFirst() }
                }
            }
        } label: {
            Text(feedTitleKey(for: feed))
                .frame(maxWidth: .infinity)
                .neiroSelection(isSelected: isCurrent)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(feedTitleKey(for: feed)))
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    // MARK: - 筛选

    private var activeOrder: WorkOrder {
        hasActiveSearch ? searchVM.order : vm.order
    }

    private var activeSort: WorkSort {
        hasActiveSearch ? searchVM.sort : vm.sort
    }

    private var activeSubtitle: Bool {
        hasActiveSearch ? searchVM.subtitle : vm.subtitle
    }

    private var showsSortControls: Bool {
        (hasActiveSearch && !isRJMultiSiteActiveOnOfficial) || vm.feed == .latest || vm.feed == .local
    }

    private func selectActiveOrder(_ order: WorkOrder) async {
        if hasActiveSearch {
            await searchVM.selectOrder(order)
        } else {
            await vm.selectOrder(order)
        }
    }

    private func toggleActiveSortDirection() async {
        if hasActiveSearch {
            await searchVM.toggleSortDirection()
        } else if vm.feed == .local {
            vm.localSort = (vm.localSort == .desc ? .asc : .desc)
            vm.reloadLocalWorks(page: 1)
        } else {
            if vm.order.supportsDirection {
                vm.sort = (vm.sort == .desc ? .asc : .desc)
            }
            await vm.applyFilters()
        }
    }

    private func toggleActiveSubtitle() async {
        if hasActiveSearch {
            await searchVM.toggleSubtitle()
        } else {
            vm.subtitle.toggle()
            if vm.feed != .personalized {
                await vm.applyFilters()
            }
        }
    }

    private var currentFilterTargetWorks: [Work] {
        if hasActiveSearch { return searchVM.results }
        if isPersonalizedFeed { return recommendation.works }
        if isPublicRecommendFeed { return publicRecommendation.works }
        return vm.works
    }

    private var currentFilterTotalCount: Int {
        if hasActiveSearch { return searchVM.totalCount }
        if isPersonalizedFeed { return recommendation.totalCount }
        if isPublicRecommendFeed { return publicRecommendation.totalCount }
        return vm.totalCount
    }

    private var filterRow: some View {
        let count = currentFilterTotalCount
        let targetWorks = currentFilterTargetWorks
        let hasHidden = targetWorks.count > blocklist.filter(targetWorks).count
        let showsTotalCount = !hasHidden && (!hasActiveSearch || !searchVM.isLoading || count > 0)
        return HStack(spacing: 8) {
            if showsTotalCount {
                Text("\(count) 部")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .fixedSize()
            }

            // 热门与推荐使用固定排序，最新、本地频道与搜索态提供排序控件。
            if showsSortControls {
                sortFieldButton
            }

            Spacer(minLength: 0)

            HStack(spacing: 0) {
                if showsSortControls {
                    sortDirectionButton
                }
                if isLocalFeedActive {
                    localImportButton
                }
                subtitleButton
                densityButton
            }
        }
        .frame(minHeight: 44)
        .padding(.horizontal, 16)
        .padding(.bottom, 0)
    }

    private var localImportButton: some View {
        Button {
            importCoordinator.presentSheet()
        } label: {
            Image(systemName: "folder.badge.plus")
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textSecondary)
                .frame(width: NeiroLayout.filterControlWidth, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("导入本地音频")
    }

    private var compactLocalImportButton: some View {
        Button {
            importCoordinator.presentSheet()
        } label: {
            Image(systemName: "folder.badge.plus")
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(NeiroTheme.textPrimary)
                .frame(width: 30, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("导入本地音频")
    }

    @ViewBuilder
    private var sortFieldButton: some View {
        if isLocalFeedActive {
            NeiroCompactMenu {
                ForEach(LocalWorksOrder.allCases) { o in
                    NeiroMenuButton(LocalizedStringKey(o.menuLabel), isSelected: vm.localOrder == o) {
                        vm.selectLocalOrder(o)
                    }
                    if o != LocalWorksOrder.allCases.last {
                        Divider().padding(.horizontal, 14)
                    }
                }
            } label: {
                sortLabel(text: LocalizedStringKey(vm.localOrder.menuLabel))
            }
            .accessibilityLabel(String(format: NeiroLocalization.string("排序字段：%@"),
                                       NeiroLocalization.string(vm.localOrder.menuLabel)))
        } else {
            NeiroCompactMenu {
                ForEach(WorkOrder.displayCases) { o in
                    let title = o.menuLabel
                    NeiroMenuButton(LocalizedStringKey(title),
                                    isSelected: activeOrder == o) {
                        Task { await selectActiveOrder(o) }
                    }
                    .disabled(o.requiresAccount && !auth.isCloudAuthenticated)
                    .accessibilityHint(o == .nsfw ? "选择后优先显示全年龄作品" : "")
                    if o != WorkOrder.displayCases.last {
                        Divider().padding(.horizontal, 14)
                    }
                }
            } label: {
                sortLabel(text: LocalizedStringKey(activeOrder.displayLabel(sort: activeSort)))
            }
            .accessibilityLabel(String(format: NeiroLocalization.string("排序字段：%@"),
                                       NeiroLocalization.string(activeOrder.displayLabel(sort: activeSort))))
        }
    }

    private var sortDirectionButton: some View {
        Button {
            Task { await toggleActiveSortDirection() }
        } label: {
            Group {
                if isLocalFeedActive || activeOrder.supportsDirection {
                    Image(systemName: "arrow.up.arrow.down")
                } else {
                    Image(systemName: "shuffle")
                }
            }
                .foregroundStyle(
                    isLocalFeedActive
                        ? (vm.localSort == .asc ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                        : (activeOrder.supportsDirection && activeSort == .asc ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                )
                .font(.subheadline)
                .frame(minWidth: NeiroLayout.filterControlWidth, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(NeiroLocalization.string((isLocalFeedActive || activeOrder.supportsDirection) ? (isLocalFeedActive ? vm.localSort.label : activeSort.label) : "换一批"))
        .accessibilityHint(NeiroLocalization.string((isLocalFeedActive || activeOrder.supportsDirection) ? "点击切换排序方向" : "重新随机排列作品并回到第一页"))
    }

    /// 将字幕筛选提交给当前内容源，避免修改非活跃推荐服务。
    private var subtitleButton: some View {
        return Button {
            Task { await toggleActiveSubtitle() }
        } label: {
            Image(systemName: activeSubtitle ? "captions.bubble.fill" : "captions.bubble")
                .font(.subheadline)
                .foregroundStyle(activeSubtitle ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                .frame(width: NeiroLayout.filterControlWidth, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("字幕筛选")
        .accessibilityHint(NeiroLocalization.string(activeSubtitle ? "当前仅显示有字幕作品，点击关闭" : "点击仅显示有字幕作品"))
    }

    private var activeLayoutMode: WorkCardLayoutMode {
        WorkCardLayoutMode(rawValue: storedLayoutModeRaw) ?? .grid
    }

    private var layoutButtonIconName: String {
        activeLayoutMode == .list ? "rectangle.grid.1x2" : "rectangle.grid.2x2"
    }

    private var layoutButtonAccessibilityLabel: String {
        activeLayoutMode == .list ? "切换为卡片模式" : "切换为列表模式"
    }

    private func toggleWorkLayoutMode() {
        storedLayoutModeRaw = activeLayoutMode == .list
            ? WorkCardLayoutMode.grid.rawValue
            : WorkCardLayoutMode.list.rawValue
        NeiroHaptics.selectionChanged()
    }

    private var densityButton: some View {
        Button {
            toggleWorkLayoutMode()
        } label: {
            Image(systemName: layoutButtonIconName)
                .font(.subheadline)
                .frame(width: NeiroLayout.filterControlWidth, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(NeiroLocalization.string(layoutButtonAccessibilityLabel))
    }

    /// `key` 用 `LocalizedStringKey`：`Text(String)` 是原样显示的重载，不会查语言表。
    private func sortLabel(text key: LocalizedStringKey) -> some View {
        HStack(spacing: 4) {
            Text(key)
            Image(systemName: "chevron.down").font(.system(size: 8))
        }
        .font(.caption)
        .foregroundStyle(NeiroTheme.textSecondary)
        .frame(minHeight: 44)
    }

    // MARK: - 作品列表

    private var feedListSection: some View {
        let isSkeleton = vm.feed != .local && (!vm.hasLoadedOnce || (vm.isLoading && !vm.isRefreshingFromSnapshot))
        return NeiroSkeletonCrossfade(isLoading: isSkeleton) {
            WorkGridSkeleton()
                .padding(.horizontal, 16)
                .frame(minHeight: 260, alignment: .top)
        } content: {
            VStack(spacing: 0) {
                if vm.feed == .local && vm.works.isEmpty {
                    localEmptyStateView
                } else if let error = vm.error, vm.works.isEmpty {
                    EmptyStateView(
                        title: "加载失败",
                        systemImage: "wifi.exclamationmark",
                        message: LocalizedStringKey(error),
                        actionTitle: "重试",
                        action: { Task { await vm.loadFirst() } }
                    )
                    .frame(minHeight: 260)
                } else {
                    VStack(spacing: 0) {
                        MasonryWorkGrid(
                            works: vm.works,
                            coverURLs: vm.coverURLs,
                            density: vm.density,
                            onTapWork: { work in path.append(.work(work)) },
                            onContextAction: handleContextAction,
                            favouriteLabel: favouriteLabel,
                            onRefreshWorkMetadata: { work in
                                guard work.isLocalImported else { return }
                                Task { _ = await LocalAudioLibraryStore.shared.refreshWork(workID: work.id) }
                            },
                            onRematchLocalWork: { work in
                                presentLocalRematchPanel(for: work)
                            },
                            onRemoveLocalWork: { work in
                                presentLocalDeletePanel(for: work)
                            },
                            appliesBlocklist: vm.feed != .local,
                            showsBlockedNotice: vm.feed != .local,
                            blockedNoticeTotalCount: vm.totalCount,
                            coverReloadTokenForWork: { vm.coverReloadToken(for: $0) }
                        )
                        .padding(.horizontal, 16)

                        NumericPaginationBar(
                            page: $vm.currentPage,
                            totalPages: vm.computedTotalPages,
                            pageSize: $vm.pageSize,
                            totalCount: vm.totalCount,
                            onApply: {
                                vm.beginPageTransition(to: vm.currentPage)
                                Task { await vm.goToPage(vm.currentPage) }
                            }
                        )
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .disabled(vm.feed != .local && vm.isLoading)
                    }
                }
            }
        }
    }

    private var localEmptyStateView: some View {
        let isSubtitleFiltered = vm.subtitle && !LocalAudioLibraryStore.shared.works.isEmpty
        let titleKey: LocalizedStringKey = isSubtitleFiltered ? "暂无带字幕的本地作品" : "暂无本地作品"
        let actionKey: LocalizedStringKey = isSubtitleFiltered ? "显示全部" : "导入音频"
        return VStack(spacing: 14) {
            Image(systemName: isSubtitleFiltered ? "captions.bubble" : "music.note.house")
                .symbolVariant(.none)
                .font(.system(size: 48, weight: .light))
                .foregroundStyle(NeiroTheme.textTertiary)

            VStack(spacing: 6) {
                Text(titleKey)
                    .font(.system(size: 16.5, weight: .semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)

                if !isSubtitleFiltered {
                    Text("导入音频后即可离线收听")
                        .font(.subheadline)
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }
            }

            Button {
                if isSubtitleFiltered {
                    Task { await toggleActiveSubtitle() }
                } else {
                    importCoordinator.presentSheet()
                }
            } label: {
                Text(actionKey)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 9)
                    .background(
                        NeiroTheme.accentCrimson,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, minHeight: 360)
        .padding(.horizontal, 24)
        .padding(.vertical, 32)
    }

    private func presentLocalRematchPanel(for work: Work) {
        guard let record = LocalAudioLibraryStore.shared.record(forWorkID: work.id) else { return }
        floatingPanel.present(
            LocalWorkRematchPanel(
                record: record,
                onApply: { metadata in
                    _ = try? LocalAudioLibraryStore.shared.rematchWork(
                        workID: record.effectiveWorkID,
                        metadata: metadata
                    )
                },
                onDismiss: { floatingPanel.dismiss() }
            )
        )
    }

    private func presentLocalDeletePanel(for work: Work) {
        guard let record = LocalAudioLibraryStore.shared.record(forWorkID: work.id) else { return }
        floatingPanel.present(
            LocalWorkDeleteConfirmPanel(
                title: NeiroLocalization.string("移除本地作品"),
                message: NeiroLocalization.string("确认移除此本地音频？操作不可撤销。"),
                confirmLabel: NeiroLocalization.string("确认移除"),
                onConfirm: {
                    await LocalAudioLibraryStore.shared.deleteWork(workID: record.effectiveWorkID)
                },
                onCancel: { floatingPanel.dismiss() }
            )
        )
    }

    // MARK: - 个性化推荐列表

    private var recommendationListSection: some View {
        let isWaitingSkeleton = isWaitingForRecommendationAccount && !auth.isOffline
        return NeiroSkeletonCrossfade(isLoading: isWaitingSkeleton) {
            WorkGridSkeleton()
                .padding(.horizontal, 16)
                .frame(minHeight: 260, alignment: .top)
        } content: {
            VStack(spacing: 0) {
                if isWaitingForRecommendationAccount && auth.isOffline {
                    EmptyStateView(
                        title: "暂时无法验证账户",
                        systemImage: "wifi.exclamationmark",
                        message: auth.errorMessage.map { LocalizedStringKey($0) } ?? "请检查网络后重试",
                        actionTitle: "重试",
                        action: { Task { await auth.restoreSession() } }
                    )
                    .frame(minHeight: 260)
                } else if usePersonalizedRecommend {
                    personalizedListSection
                } else {
                    publicRecommendationListSection
                }
            }
        }
        // 频道进入、认证就绪和筛选变更共用入口，不监听请求结果，避免失败重试循环。
        .task(id: recommendationLoadKey) {
            await reloadRecommendation(ifNeeded: true)
        }
    }

    /// 个性化推荐内容，分页由推荐服务驱动。
    /// 加载中展示网格骨架占位；失败后在无旧作品时展示错误态并允许重试或切至公开推荐。
    private var personalizedListSection: some View {
        let sub = recommendSubtitle
        let isSkeleton = recommendation.state == .idle || recommendation.state == .loading
        return NeiroSkeletonCrossfade(isLoading: isSkeleton) {
            WorkGridSkeleton()
                .padding(.horizontal, 16)
                .frame(minHeight: 260, alignment: .top)
        } content: {
            VStack(spacing: 0) {
                if recommendation.works.isEmpty {
                    switch recommendation.state {
                    case .idle, .loading:
                        EmptyView()
                    case .unavailable:
                        EmptyStateView(
                            title: "推荐不可用",
                            systemImage: "sparkles",
                            message: "登录后可查看为你推荐",
                            actionTitle: "去登录",
                            action: { settingsPresentation.present() }
                        )
                        .frame(minHeight: 260)
                    case .error(let msg):
                        personalizedErrorView(msg, sub: sub)
                    case .loaded:
                        EmptyStateView(
                            title: "暂无推荐",
                            systemImage: "sparkles",
                            message: "稍后再来看看"
                        )
                        .frame(minHeight: 260)
                    }
                } else {
                    let banner: String? = if case .error(let msg) = recommendation.state { msg } else { nil }
                    personalizedWorksContent(sub: sub, errorBanner: banner)
                }
            }
        }
    }

    @ViewBuilder
    private func personalizedWorksContent(sub: Int, errorBanner: String?) -> some View {
        VStack(spacing: 0) {
            if let banner = errorBanner {
                personalizedErrorBanner(banner, sub: sub)
            }
            MasonryWorkGrid(
                works: recommendation.works,
                coverURLs: recommendation.coverURLs,
                density: vm.density,
                onTapWork: { work in path.append(.work(work)) },
                onContextAction: handleContextAction,
                favouriteLabel: favouriteLabel,
                blockedNoticeTotalCount: recommendation.totalCount
            )
            .padding(.horizontal, 16)

            NumericPaginationBar(
                page: $personalizedPage,
                totalPages: recommendation.totalPages,
                pageSize: $personalizedPageSize,
                totalCount: recommendation.totalCount,
                onApply: {
                    recommendation.beginPageTransition()
                    let s = recommendSubtitle
                    if personalizedPageSize != recommendation.pageSize {
                        Task { await recommendation.changePageSize(personalizedPageSize, subtitle: s) }
                    } else {
                        Task { await recommendation.goToPage(personalizedPage, subtitle: s) }
                    }
                }
            )
            .disabled(recommendation.state == .loading)
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
    }

    private func personalizedErrorView(_ msg: String, sub: Int) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(NeiroTheme.textSecondary.opacity(0.6))
            Text("加载失败")
                .font(.headline)
                .foregroundStyle(NeiroTheme.textPrimary)
            Text(msg)
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            HStack(spacing: 12) {
                Button("重试") { Task { await recommendation.loadFirst(subtitle: sub) } }
                    .buttonStyle(NeiroTextActionStyle())
                Button("切换公开推荐") {
                    publicRecommendationAccountKey = accountSyncKey
                }
                .buttonStyle(NeiroTextActionStyle())
            }
        }
        .frame(maxWidth: .infinity, minHeight: 260)
        .padding()
    }

    private func personalizedErrorBanner(_ msg: String, sub: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.exclamationmark")
                .font(.subheadline)
            Text(msg)
                .font(.caption)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button("重试") { Task { await recommendation.loadFirst(subtitle: sub) } }
                .buttonStyle(NeiroCompactTextActionStyle(font: .caption.weight(.semibold)))
            Button("公开") {
                publicRecommendationAccountKey = accountSyncKey
            }
            .buttonStyle(NeiroCompactTextActionStyle(font: .caption.weight(.semibold)))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(NeiroTheme.controlFill)
        )
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    // MARK: - 公开随机推荐列表

    /// 未登录或缺少推荐身份时的公开推荐内容，失败时提供重试。
    private var publicRecommendationListSection: some View {
        let sub = recommendSubtitle
        let isSkeleton = publicRecommendation.state == .idle || publicRecommendation.state == .loading
        return NeiroSkeletonCrossfade(isLoading: isSkeleton) {
            WorkGridSkeleton()
                .padding(.horizontal, 16)
                .frame(minHeight: 260, alignment: .top)
        } content: {
            VStack(spacing: 0) {
                if publicRecommendation.works.isEmpty {
                    switch publicRecommendation.state {
                    case .idle, .loading:
                        EmptyView()
                    case .error(let msg):
                        publicRecommendationErrorView(msg, sub: sub)
                    case .loaded:
                        EmptyStateView(
                            title: "暂无推荐",
                            systemImage: "sparkles",
                            message: "稍后再来看看"
                        )
                        .frame(minHeight: 260)
                    }
                } else {
                    let banner: String? = if case .error(let msg) = publicRecommendation.state { msg } else { nil }
                    publicRecommendationWorksContent(sub: sub, errorBanner: banner)
                }
            }
        }
    }

    @ViewBuilder
    private func publicRecommendationWorksContent(sub: Int, errorBanner: String?) -> some View {
        VStack(spacing: 0) {
            if let banner = errorBanner {
                publicRecommendationErrorBanner(banner, sub: sub)
            }
            MasonryWorkGrid(
                works: publicRecommendation.works,
                coverURLs: publicRecommendation.coverURLs,
                density: vm.density,
                onTapWork: { work in path.append(.work(work)) },
                onContextAction: handleContextAction,
                favouriteLabel: favouriteLabel,
                blockedNoticeTotalCount: publicRecommendation.totalCount
            )
            .padding(.horizontal, 16)

            NumericPaginationBar(
                page: $publicPage,
                totalPages: publicRecommendation.totalPages,
                pageSize: $publicPageSize,
                totalCount: publicRecommendation.totalCount,
                onApply: {
                    publicRecommendation.beginPageTransition()
                    let s = recommendSubtitle
                    if publicPageSize != publicRecommendation.pageSize {
                        Task { await publicRecommendation.changePageSize(publicPageSize, subtitle: s) }
                    } else {
                        Task { await publicRecommendation.goToPage(publicPage, subtitle: s) }
                    }
                }
            )
            .disabled(publicRecommendation.state == .loading)
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
    }

    private func publicRecommendationErrorView(_ msg: String, sub: Int) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(NeiroTheme.textSecondary.opacity(0.6))
            Text("加载失败")
                .font(.headline)
                .foregroundStyle(NeiroTheme.textPrimary)
            Text(msg)
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("重试") { Task { await publicRecommendation.retry(subtitle: sub) } }
                .buttonStyle(NeiroTextActionStyle())
        }
        .frame(maxWidth: .infinity, minHeight: 260)
        .padding()
    }

    private func publicRecommendationErrorBanner(_ msg: String, sub: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.exclamationmark")
                .font(.subheadline)
            Text(msg)
                .font(.caption)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button("重试") { Task { await publicRecommendation.retry(subtitle: sub) } }
                .buttonStyle(NeiroCompactTextActionStyle(font: .caption.weight(.semibold)))
                .disabled(publicRecommendation.state == .loading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(NeiroTheme.controlFill)
        )
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private func externalHistoryOverlay(anchor: Anchor<CGRect>?) -> some View {
        if externalHistoryPresented, canShowExternalHistoryPanel, let anchor {
            GeometryReader { proxy in
                let searchRect = proxy[anchor]
                let geometry = candidatePanelGeometry(for: searchRect)
                if geometry.width > 32 {
                    ZStack(alignment: .topLeading) {
                        Color.black.opacity(0.001)
                            .padding(.top, max(0, searchRect.maxY))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                externalHistoryPresented = false
                                searchFocused = false
                            }
                            .simultaneousGesture(
                                DragGesture(minimumDistance: 6).onChanged { _ in
                                    externalHistoryPresented = false
                                    searchFocused = false
                                }
                            )
                            .accessibilityHidden(true)

                        externalHistoryPanel
                            .frame(width: geometry.width, alignment: .topLeading)
                            .padding(.top, searchRect.maxY + 8)
                            .padding(.leading, geometry.x)
                    }
                }
            }
            .transition(.opacity)
        }
    }

    private var externalHistoryPanel: some View {
        let history = searchVM.history
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(NeiroLocalization.string("搜索历史"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(FloatingPanelTheme.secondaryText)
                Spacer()
                if !history.isEmpty {
                    Button {
                        searchVM.clearHistory()
                        externalHistoryPresented = false
                    } label: {
                        Text("清除")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .frame(minHeight: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空")
                }
                NeiroPanelCloseButton(font: .caption.weight(.semibold)) {
                    externalHistoryPresented = false
                    searchFocused = false
                }
                .accessibilityLabel("关闭")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)

            FlowLayout(spacing: 8) {
                ForEach(history, id: \.self) { item in
                    HStack(spacing: 4) {
                        Text(verbatim: HomeRJSearchCoordinator.historyChipDisplayText(for: item))
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .lineLimit(1)
                        Button {
                            searchVM.removeHistory(item)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(NeiroTheme.textTertiary)
                                .frame(width: 14, height: 14)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("删除")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(NeiroTheme.controlFill)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(NeiroTheme.hairline, lineWidth: 0.5)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .onTapGesture {
                        submitExternalHistoryItem(item)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .neiroPanelSurface(cornerRadius: 12)
        .padding(.bottom, 14)
    }

    // MARK: - 搜索结果

    @ViewBuilder
    private var searchResultsSection: some View {
        if isRJMultiSiteActiveOnOfficial {
            rjAggregatedResultsSection
        } else {
            standardSearchResultsSection
        }
    }

    private var rjAggregatedResultsSection: some View {
        NeiroSkeletonCrossfade(isLoading: rjCoordinator.isLoading) {
            WorkGridSkeleton()
                .padding(.horizontal, 16)
                .frame(minHeight: 260, alignment: .top)
        } content: {
            VStack(spacing: 14) {
                if rjCoordinator.mergedWorks.isEmpty
                    && rjCoordinator.pendingVerifications.isEmpty
                    && rjCoordinator.errorMessage == nil {
                    EmptyStateView(
                        title: "没有找到作品",
                        systemImage: "magnifyingglass",
                        message: "换个关键词试试"
                    )
                    .frame(minHeight: 260)
                } else if rjCoordinator.mergedWorks.isEmpty
                            && rjCoordinator.pendingVerifications.isEmpty,
                          let error = rjCoordinator.errorMessage {
                    EmptyStateView(
                        title: "搜索失败",
                        systemImage: "wifi.exclamationmark",
                        message: LocalizedStringKey(error),
                        actionTitle: "重试",
                        action: { retryActiveRJSearch() }
                    )
                    .frame(minHeight: 260)
                } else {
                    if !rjCoordinator.mergedWorks.isEmpty {
                        MasonryWorkGrid(
                            works: rjCoordinator.mergedWorks,
                            coverURLs: rjCoordinator.mergedCoverURLs,
                            density: vm.density,
                            onTapWork: { work in path.append(.work(work)) },
                            onContextAction: handleContextAction,
                            favouriteLabel: favouriteLabel,
                            appliesBlocklist: true,
                            showsBlockedNotice: rjCoordinator.mergedWorks.contains { $0.sourceMount == nil },
                            blockedNoticeTotalCount: nil,
                            hidesLegacyUpdatedDate: true,
                            hidesSourceBadgeInCard: true,
                            cornerSourceCodeForWork: { work in
                                rjCoordinator.sourceCodesByWorkID[work.id] ?? HomeRJSourceCode.sourceCode(for: work)
                            }
                        )
                        .padding(.horizontal, 16)
                    }
                    if !rjCoordinator.pendingVerifications.isEmpty {
                        rjPendingVerificationCard
                            .padding(.horizontal, 16)
                            .padding(.top, rjCoordinator.mergedWorks.isEmpty ? 8 : 0)
                    }
                }
            }
        }
    }

    private var rjPendingVerificationCard: some View {
        VStack(spacing: 0) {
            ForEach(Array(rjCoordinator.pendingVerifications.enumerated()), id: \.element.id) { index, item in
                let isRefreshing = rjCoordinator.refreshingProviderIDs.contains(item.providerID)
                HStack(spacing: 12) {
                    Text(verbatim: item.displayName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 8)

                    Button {
                        pendingRJVerificationRetry = nil
                        rjVerificationPage = HomeRJSearchCoordinator.VerificationSheetRequest(
                            providerID: item.providerID,
                            url: item.url
                        )
                    } label: {
                        Text(NeiroLocalization.string(isRefreshing ? "验证中…" : "验证"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(
                                NeiroTheme.accentCrimson.opacity(isRefreshing ? 0.65 : 1),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(isRefreshing)
                    .accessibilityLabel("\(item.displayName) \(NeiroLocalization.string("验证"))")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)

                if index + 1 < rjCoordinator.pendingVerifications.count {
                    Rectangle()
                        .fill(NeiroTheme.hairline)
                        .frame(height: 0.5)
                        .padding(.horizontal, 14)
                }
            }
        }
        .neiroCardSurface(cornerRadius: 12)
    }

    private func retryActiveRJSearch() {
        guard let scope = rjCoordinator.activeScope,
              let targetRJ = rjCoordinator.targetRJ else { return }
        let playlistStatus = selfHostedStore.isSelfHostedActive ? [] : (recommendation.markedPlaylistId.map { [$0] } ?? [])
        Task {
            await rjCoordinator.search(
                rj: targetRJ,
                scope: scope,
                api: api,
                registry: resolvedExternalRegistry,
                settings: resolvedExternalSettings,
                playlistStatus: playlistStatus
            )
        }
    }

    private var standardSearchResultsSection: some View {
        NeiroSkeletonCrossfade(isLoading: searchVM.isLoading) {
            WorkGridSkeleton()
                .padding(.horizontal, 16)
                .frame(minHeight: 260, alignment: .top)
        } content: {
            VStack(spacing: 0) {
                if searchVM.results.isEmpty && searchVM.error == nil {
                    EmptyStateView(
                        title: "没有找到作品",
                        systemImage: "magnifyingglass",
                        message: "换个关键词试试"
                    )
                    .frame(minHeight: 260)
                } else if searchVM.results.isEmpty, let error = searchVM.error {
                    EmptyStateView(
                        title: "搜索失败",
                        systemImage: "wifi.exclamationmark",
                        message: LocalizedStringKey(error),
                        actionTitle: "重试",
                        action: { Task { await searchVM.retry() } }
                    )
                    .frame(minHeight: 260)
                } else {
                    VStack(spacing: 0) {
                        if let error = searchVM.error {
                            HStack(spacing: 8) {
                                Image(systemName: "wifi.exclamationmark")
                                    .font(.caption)
                                Text(error)
                                    .font(.caption)
                                    .lineLimit(2)
                                Spacer(minLength: 4)
                                Button("重试") { Task { await searchVM.retry() } }
                                    .buttonStyle(NeiroCompactTextActionStyle(font: .caption.weight(.semibold)))
                                    .disabled(searchVM.isLoading)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(NeiroTheme.controlFill)
                            )
                            .padding(.horizontal, 16)
                            .padding(.bottom, 8)
                        }
                        MasonryWorkGrid(
                            works: searchVM.results,
                            coverURLs: searchVM.coverURLs,
                            density: vm.density,
                            onTapWork: { work in path.append(.work(work)) },
                            onContextAction: handleContextAction,
                            favouriteLabel: favouriteLabel,
                            blockedNoticeTotalCount: searchVM.totalCount,
                            coverReloadTokenForWork: { searchVM.coverReloadToken(for: $0) }
                        )
                        .padding(.horizontal, 16)

                        NumericPaginationBar(
                            page: $searchPage,
                            totalPages: searchVM.totalPages,
                            pageSize: $searchPageSize,
                            totalCount: searchVM.totalCount,
                            onApply: {
                                guard searchVM.beginPageTransition() else { return }
                                if searchPageSize != searchVM.pageSize {
                                    Task { await searchVM.changePageSize(searchPageSize, fromPreparedTransition: true) }
                                } else {
                                    Task { await searchVM.goToPage(searchPage, fromPreparedTransition: true) }
                                }
                            }
                        )
                        // 请求期间禁止重复分页，避免本地页码领先于服务结果。
                        .disabled(searchVM.isLoading)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .onAppear {
                            // 进入结果区时同步视图分页状态与搜索结果当前页。
                            searchPage = searchVM.currentPage
                            searchPageSize = searchVM.pageSize
                        }
                        .onChange(of: searchVM.currentPage) { _, new in searchPage = new }
                        .onChange(of: searchVM.pageSize) { _, new in searchPageSize = new }
                    }
                }
            }
        }
    }
}

/// 为首页预览装配依赖，偏好和屏蔽规则使用独立存储域。
private struct HomePreviewHost: View {
    private let api: AsmrAPI
    private let auth: AuthSession
    private let library: UserLibraryService
    private let recommendation: RecommendationService
    private let avatarStore: AvatarStore
    private let blocklist: BlocklistStore
    private let previewDefaults: UserDefaults
    private let floatingPanel = FloatingPanelCoordinator()
    private let playerPresentation = PlayerPresentationCoordinator()
    @State private var path: [RootRoute] = []

    init() {
        guard let defaults = UserDefaults(suiteName: "com.neiro.preview.home") else {
            preconditionFailure("Cannot create isolated preview defaults")
        }
        self.previewDefaults = defaults
        self.blocklist = BlocklistStore(defaults: defaults)
        let api = AsmrAPI()
        self.api = api
        let auth = AuthSession(api: api)
        self.auth = auth
        let membership = WorkPlaylistMembershipService(api: api, auth: auth)
        self.library = UserLibraryService(api: api, auth: auth, membership: membership)
        self.recommendation = RecommendationService(api: api, auth: auth)
        self.avatarStore = AvatarStore(auth: auth)
    }

    var body: some View {
        HomeView(api: api, path: $path)
            .environment(auth)
            .environment(library)
            .environment(recommendation)
            .environment(avatarStore)
            .environment(floatingPanel)
            .environment(playerPresentation)
            .environment(LyricsStore())
            .environment(LyricsPiPManager())
            .environment(blocklist)
            .environment(EndpointSettingsStore())
            .defaultAppStorage(previewDefaults)
    }
}

/// 搜索框的几何锚点，供外层稳定定位候选面板，避免滚动坐标漂移。
private struct SearchFieldBoundsKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

/// 首页来源切换半屏：统一列出官方主站、外源网站与自建音源，展示声波/电波/服务器图标、延迟、当前选中态与长按拖动排序。
private struct HomeSourceSwitcherSheet: View {
    let endpointStore: EndpointSettingsStore
    @Environment(\.dismiss) private var dismiss
    @Environment(ExternalSourcesSettings.self) private var externalSettings: ExternalSourcesSettings?
    @State private var selfHostedStore = SelfHostedServerStore.shared
    @State private var routeManager = NetworkRouteManager.shared

    private enum ReorderZone: Equatable {
        case external
        case selfHosted
    }

    @State private var draggingZone: ReorderZone?
    @State private var draggingItemKey: String?
    @State private var dragStartIndex: Int = 0
    @State private var dragRowStride: CGFloat = 58
    @State private var currentDragTranslationY: CGFloat = 0
    @State private var rowFrames: [String: CGRect] = [:]
    @State private var lastSwapTimestamp: TimeInterval = 0

    private static let reorderCoordinateSpace = "neiro.homeSourceSwitcher.reorderArea"

    private var resolvedExternalSettings: ExternalSourcesSettings {
        externalSettings ?? ExternalSourcesSettings.shared
    }

    private var isMeasuringAny: Bool {
        endpointStore.state == .measuring
            || selfHostedStore.isMeasuring
            || routeManager.isMeasuringExternal
    }

    private var sheetDetents: Set<PresentationDetent> {
        if resolvedExternalSettings.isHomeEntryAvailable {
            return [.medium, .large]
        }
        let serverCount = selfHostedStore.isEnabled ? selfHostedStore.servers.count : 0
        let count = 1 + serverCount
        let height = min(max(CGFloat(count) * 60 + 132, 240), 440)
        return [.height(height), .medium]
    }

    var body: some View {
        let externalDragIDs = resolvedExternalSettings.orderedProviderIDs.map { externalDragID($0) }
        let selfHostedDragIDs = selfHostedStore.servers.map { selfHostedDragID($0.id) }

        return ScrollView {
            VStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(NeiroLocalization.string("官方主站"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .padding(.horizontal, 2)

                    officialCard
                }

                if resolvedExternalSettings.isHomeEntryAvailable {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(NeiroLocalization.string("外源网站"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .padding(.horizontal, 2)
                            .padding(.top, 6)

                        ForEach(resolvedExternalSettings.orderedProviderIDs, id: \.self) { providerID in
                            let dragID = externalDragID(providerID)
                            let isDragging = draggingZone == .external && draggingItemKey == dragID
                            reorderableRow(
                                zone: .external,
                                dragID: dragID,
                                orderedIDs: externalDragIDs,
                                onMove: { from, to in
                                    resolvedExternalSettings.moveProviders(fromOffsets: from, toOffset: to)
                                }
                            ) {
                                externalCard(providerID, isDragging: isDragging)
                            }
                        }
                    }
                }

                if selfHostedStore.hasConfiguredServers {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(NeiroLocalization.string("自建音源"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .padding(.horizontal, 2)
                            .padding(.top, 6)

                        ForEach(selfHostedStore.servers) { server in
                            let dragID = selfHostedDragID(server.id)
                            let isDragging = draggingZone == .selfHosted && draggingItemKey == dragID
                            reorderableRow(
                                zone: .selfHosted,
                                dragID: dragID,
                                orderedIDs: selfHostedDragIDs,
                                onMove: { from, to in
                                    selfHostedStore.moveServers(fromOffsets: from, toOffset: to)
                                }
                            ) {
                                serverCard(server, isDragging: isDragging)
                            }
                        }
                    }
                }
            }
            .coordinateSpace(name: Self.reorderCoordinateSpace)
            .onPreferenceChange(SourceSwitcherFramePreferenceKey.self) { frames in
                rowFrames.merge(frames) { _, new in new }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .scrollDisabled(draggingItemKey != nil)
        .onDisappear { resetDragState() }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .neiroSheetHeader(title: NeiroLocalization.string("切换来源")) {
            Button(NeiroLocalization.string(isMeasuringAny ? "测速中…" : "测速")) {
                startAllMeasurements()
            }
            .buttonStyle(NeiroTextActionStyle())
            .disabled(isMeasuringAny)
        }
        .neiroSheetSurface()
        .presentationDetents(sheetDetents)
        .presentationDragIndicator(.visible)
    }

    private func externalDragID(_ providerID: String) -> String { "ext:\(providerID)" }
    private func selfHostedDragID(_ serverID: UUID) -> String { "sh:\(serverID.uuidString)" }

    private func reorderableRow<Content: View>(
        zone: ReorderZone,
        dragID: String,
        orderedIDs: [String],
        onMove: @escaping (IndexSet, Int) -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let isDragging = draggingZone == zone && draggingItemKey == dragID
        let currentIndex = orderedIDs.firstIndex(of: dragID) ?? dragStartIndex
        let shiftedSlots = isDragging ? (currentIndex - dragStartIndex) : 0
        let visualOffsetY = isDragging ? (currentDragTranslationY - CGFloat(shiftedSlots) * dragRowStride) : 0

        return content()
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: SourceSwitcherFramePreferenceKey.self,
                        value: [dragID: proxy.frame(in: .named(Self.reorderCoordinateSpace))]
                    )
                }
            }
            .scaleEffect(isDragging ? 1.02 : 1.0)
            .shadow(
                color: isDragging ? Color.black.opacity(0.20) : .clear,
                radius: isDragging ? 12 : 0,
                x: 0,
                y: isDragging ? 6 : 0
            )
            .offset(y: visualOffsetY)
            .zIndex(isDragging ? 100 : 0)
            .animation(.spring(response: 0.24, dampingFraction: 0.86), value: orderedIDs)
            .animation(.easeOut(duration: 0.16), value: isDragging)
            .scrollSafeLongPressReorder(
                isEnabled: orderedIDs.count > 1,
                minimumPressDuration: 0.25,
                onDragBegan: {
                    beginDragIfNeeded(zone: zone, dragID: dragID, orderedIDs: orderedIDs)
                },
                onDragChanged: { translationY in
                    updateDragTranslation(translationY, zone: zone, dragID: dragID, orderedIDs: orderedIDs, onMove: onMove)
                },
                onDragEnded: {
                    resetDragState()
                }
            )
    }

    private func beginDragIfNeeded(zone: ReorderZone, dragID: String, orderedIDs: [String]) {
        guard draggingItemKey != dragID,
              orderedIDs.count > 1,
              let startIdx = orderedIDs.firstIndex(of: dragID) else { return }
        draggingZone = zone
        draggingItemKey = dragID
        dragStartIndex = startIdx
        let rowHeight = rowFrames[dragID]?.height ?? 50
        dragRowStride = rowHeight + 10
        currentDragTranslationY = 0
        NeiroHaptics.impact(.medium)
    }

    private func updateDragTranslation(
        _ translationY: CGFloat,
        zone: ReorderZone,
        dragID: String,
        orderedIDs: [String],
        onMove: (IndexSet, Int) -> Void
    ) {
        guard draggingZone == zone, draggingItemKey == dragID else { return }
        currentDragTranslationY = translationY
        guard let currentIndex = orderedIDs.firstIndex(of: dragID) else { return }

        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSwapTimestamp >= 0.08 else { return }

        let desiredOffsetSlots = Int((translationY / max(dragRowStride, 40)).rounded())
        let targetIndex = min(max(0, dragStartIndex + desiredOffsetSlots), orderedIDs.count - 1)
        guard targetIndex != currentIndex else { return }

        lastSwapTimestamp = now
        let destinationOffset = targetIndex > currentIndex ? targetIndex + 1 : targetIndex
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            onMove(IndexSet(integer: currentIndex), destinationOffset)
        }
        NeiroHaptics.impact(.light)
    }

    private func resetDragState() {
        guard draggingItemKey != nil || draggingZone != nil else { return }
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            draggingZone = nil
            draggingItemKey = nil
            currentDragTranslationY = 0
            dragStartIndex = 0
        }
    }

    private func startAllMeasurements() {
        if endpointStore.state != .measuring {
            endpointStore.startMeasurement()
        }
        if selfHostedStore.hasConfiguredServers {
            selfHostedStore.startMeasurement()
        }
        if resolvedExternalSettings.isHomeEntryAvailable {
            routeManager.startExternalMeasurement()
        }
    }

    private var officialCard: some View {
        let isSelected = !selfHostedStore.isSelfHostedActive && !resolvedExternalSettings.isHomeExternalActive
        let latency: TimeInterval? = endpointStore.effectiveEndpointID
            .flatMap { endpointStore.snapshot(for: $0) }
            .flatMap { $0.failure == .none ? $0.latency : nil }
        return Button {
            resolvedExternalSettings.clearHomeSelection()
            selfHostedStore.selectOfficialCluster()
            dismiss()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "waveform")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(isSelected ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                    .frame(width: 24, height: 24)

                Text(verbatim: "ASMR.ONE")
                    .font(.headline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                if endpointStore.state == .measuring {
                    Text(NeiroLocalization.string("测速中…"))
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textSecondary)
                } else if let latency {
                    Text(EndpointSettingsPresentation.latencyText(latency))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(EndpointColors.bandColor(
                            EndpointSettingsPresentation.latencyBand(latency: latency)
                        ))
                }

                if isSelected {
                    Image(systemName: "checkmark.seal")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(NeiroTheme.accentText)
                        .accessibilityLabel("当前")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .neiroCardSurface(cornerRadius: 13)
            .overlay {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(isSelected ? NeiroTheme.accentCrimson.opacity(0.9) : Color.clear, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func serverCard(_ server: SelfHostedServerProfile, isDragging: Bool) -> some View {
        let isSelected = selfHostedStore.activeServerID == server.id && !resolvedExternalSettings.isHomeExternalActive
        let snapshot = selfHostedStore.snapshots[server.id]
        return HStack(spacing: 12) {
            Image(systemName: "server.rack")
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(isSelected ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                .frame(width: 24, height: 24)

            Text(server.displayName)
                .font(.headline)
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 8)

            if selfHostedStore.isMeasuring {
                Text(NeiroLocalization.string("测速中…"))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textSecondary)
            } else if let snapshot, snapshot.isReachable {
                Text(EndpointSettingsPresentation.latencyText(snapshot.latency))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(EndpointColors.bandColor(
                        EndpointSettingsPresentation.latencyBand(latency: snapshot.latency)
                    ))
            } else {
                Text(NeiroLocalization.string(snapshot?.errorKey ?? "未测速"))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
            }

            if isSelected {
                Image(systemName: "checkmark.seal")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(NeiroTheme.accentText)
                    .accessibilityLabel("当前")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .neiroCardSurface(cornerRadius: 13)
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(
                    isDragging
                        ? NeiroTheme.accentCrimson.opacity(0.65)
                        : (isSelected ? NeiroTheme.accentCrimson.opacity(0.9) : Color.clear),
                    lineWidth: 1.5
                )
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .onTapGesture {
            guard draggingItemKey == nil else { return }
            resolvedExternalSettings.clearHomeSelection()
            selfHostedStore.selectServer(server.id)
            dismiss()
        }
    }

    private func externalCard(_ providerID: String, isDragging: Bool) -> some View {
        let isSelected = resolvedExternalSettings.isHomeExternalActive
            && resolvedExternalSettings.activeHomeProviderID == providerID
        let pingID = ExternalSourceID.pingSiteID(for: providerID)
        let isMeasuring = pingID.map(routeManager.isMeasuringExternalSite) ?? false
        let latencyMetric = pingID.flatMap { routeManager.externalLatencies[$0] }
        return HStack(spacing: 12) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 16.5, weight: .regular))
                .foregroundStyle(isSelected ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                .frame(width: 24, height: 24)

            Text(verbatim: ExternalSourceID.displayName(for: providerID))
                .font(.headline)
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 8)

            if isMeasuring {
                Text(NeiroLocalization.string("测速中…"))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textSecondary)
            } else if let latencyMetric {
                if latencyMetric.isOK {
                    Text(EndpointSettingsPresentation.latencyText(latencyMetric.latency))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(EndpointColors.bandColor(
                            EndpointSettingsPresentation.latencyBand(latency: latencyMetric.latency)
                        ))
                } else {
                    Text(NeiroLocalization.string("连接失败"))
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.dangerText)
                }
            } else {
                Text(NeiroLocalization.string("未测速"))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
            }

            if isSelected {
                Image(systemName: "checkmark.seal")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(NeiroTheme.accentText)
                    .accessibilityLabel("当前")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .neiroCardSurface(cornerRadius: 13)
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(
                    isDragging
                        ? NeiroTheme.accentCrimson.opacity(0.65)
                        : (isSelected ? NeiroTheme.accentCrimson.opacity(0.9) : Color.clear),
                    lineWidth: 1.5
                )
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .onTapGesture {
            guard draggingItemKey == nil else { return }
            selfHostedStore.selectOfficialCluster()
            resolvedExternalSettings.selectHomeProvider(providerID)
            dismiss()
        }
    }
}

private struct SourceSwitcherFramePreferenceKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

#Preview { HomePreviewHost() }
