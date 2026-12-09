import Foundation
import SwiftUI

/// 外部音源只读浏览页：按当前来源浏览或检索，作品详情在本页导航栈内打开。
/// 常规浏览复用会话内状态与列表缓存；按实体进入时使用独立视图模型以免污染主浏览状态。
struct ExternalSourcesView: View {
    @Environment(ExternalSourceRegistry.self) private var registry
    @Environment(ExternalSourcesSettings.self) private var settings
    private let initialEntity: SourceEntityRef?

    init(initialEntity: SourceEntityRef? = nil) {
        self.initialEntity = initialEntity
    }

    #if DEBUG
    private var providedViewModel: ExternalSourcesViewModel? = nil

    init(viewModel: ExternalSourcesViewModel) {
        initialEntity = nil
        providedViewModel = viewModel
    }
    #endif

    var body: some View {
        // 环境依赖在构造时才可读，因此把状态与内容交给承载视图建立。
        #if DEBUG
        Content(registry: registry, settings: settings, initialEntity: initialEntity, viewModel: providedViewModel)
        #else
        Content(registry: registry, settings: settings, initialEntity: initialEntity)
        #endif
    }

    private struct Content: View {
        @State private var vm: ExternalSourcesViewModel
        @State private var keyword = ""
        @State private var selectedWork: Work?
        @State private var navigationIntent: UInt64 = 0
        @State private var hasStarted = false
        @State private var verificationPage: VerificationPage?
        @State private var pendingVerificationRetryURL: URL?
        @State private var showsArchiveMonthSheet = false
        @State private var showsJasmrFilterSheet = false
        @State private var previewFileItem: DirectoryPreviewItem?
        @State private var scrollViewportHeight: CGFloat = 0
        @State private var scrollTracker = NeiroScrollOffsetTracker()
        @State private var scrollTopAnchor = UUID()
        @State private var scrollBottomAnchor = UUID()
        @State private var showsQuickScrollButtons = false
        @State private var hideQuickButtonsTask: Task<Void, Never>?
        @State private var viewportController = NeiroScrollViewportController()
        @State private var allowsResumeBanner = true
        @AppStorage(FileBrowserPreferencesKeys.hideSubtitles) private var hideSubtitlesInFileBrowser = false
        @Environment(\.dismiss) private var dismiss
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.asmrAPI) private var api
        @Environment(ExternalSourceRegistry.self) private var registry
        @Environment(ExternalSourcesSettings.self) private var settings
        /// 网格组件与恢复横幅从环境读取屏蔽规则。
        @Environment(BlocklistStore.self) private var blocklist
        private let player = AudioPlayerService.shared

        private struct VerificationPage: Identifiable {
            let url: URL
            var id: String { url.absoluteString }
        }

        private struct DirectoryPreviewItem: Identifiable {
            let node: TrackNode
            var id: String { node.id }
        }

        init(registry: ExternalSourceRegistry, settings: ExternalSourcesSettings, initialEntity: SourceEntityRef?) {
            let resolved: ExternalSourcesViewModel
            if let initialEntity {
                resolved = ExternalSourcesViewModel(
                    registry: registry,
                    settings: settings,
                    initialProviderID: ExternalSourceID.defaultProviderID,
                    initialEntity: initialEntity
                )
            } else {
                resolved = registry.browsingViewModel(settings: settings)
            }
            _vm = State(initialValue: resolved)
        }

        #if DEBUG
        init(registry: ExternalSourceRegistry, settings: ExternalSourcesSettings,
             initialEntity: SourceEntityRef?, viewModel: ExternalSourcesViewModel?) {
            let resolved: ExternalSourcesViewModel
            if let viewModel {
                resolved = viewModel
            } else if let initialEntity {
                resolved = ExternalSourcesViewModel(
                    registry: registry,
                    settings: settings,
                    initialProviderID: ExternalSourceID.defaultProviderID,
                    initialEntity: initialEntity
                )
            } else {
                resolved = registry.browsingViewModel(settings: settings)
            }
            _vm = State(initialValue: resolved)
        }
        #endif

        var body: some View {
            // 与 PreferencesView 一致：在滚动内容内预留导航高度，避免重复顶部内边距。
            ScrollViewReader { scrollProxy in
                ZStack(alignment: .bottomTrailing) {
                    ScrollView {
                        VStack(spacing: 0) {
                            Color.clear
                                .frame(height: 1)
                                .id(scrollTopAnchor)
                            Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
                            Color.clear.frame(height: 6)
                            searchRow
                            if vm.selectedEntity != nil || !vm.selectedKeywordFilters.isEmpty {
                                externalFilterChips
                            }
                            if allowsResumeBanner,
                               let resumeWork = vm.lastViewedWork,
                               selectedWork == nil,
                               vm.canOpen(resumeWork),
                               !blocklist.isBlocked(resumeWork) {
                                resumeWorkBanner(resumeWork)
                            }
                            Color.clear.frame(height: 10)
                            providerSelector
                                .modifier(NeiroScrollFadeOutModifier(
                                    tracker: scrollTracker,
                                    fadeStart: 78 + stickyExtraOffset,
                                    fadeEnd: 102 + stickyExtraOffset
                                ))
                            if !sortFilterOrders.isEmpty {
                                externalSortFilterBar(options: sortFilterOrders)
                                    .modifier(NeiroScrollFadeOutModifier(
                                        tracker: scrollTracker,
                                        fadeStart: 108 + stickyExtraOffset,
                                        fadeEnd: 128 + stickyExtraOffset
                                    ))
                            }
                            if vm.showsDirectoryBreadcrumb || vm.canGoUp {
                                directoryBar
                                Rectangle()
                                    .fill(NeiroTheme.hairline)
                                    .frame(height: 0.5)
                                    .padding(.horizontal, 16)
                                    .padding(.top, 8)
                                    .padding(.bottom, 2)
                            }
                            results
                            Color.clear
                                .frame(height: 1)
                                .id(scrollBottomAnchor)
                        }
                        .miniPlayerContentPadding()
                    }
                    .scrollIndicators(.hidden)
                    .coordinateSpace(name: "externalMasonryViewport")
                    .neiroScrollViewport(
                        topOverscrollPolicy: .bounded(maxDistance: 52),
                        controller: viewportController
                    ) { offset in
                        handleExternalScrollOffset(offset)
                    }
                    .background {
                        GeometryReader { proxy in
                            Color.clear
                                .onAppear { scrollViewportHeight = proxy.size.height }
                                .onChange(of: proxy.size.height) { _, newHeight in
                                    scrollViewportHeight = newHeight
                                }
                        }
                    }

                    // 放在 ScrollView 外部上层 ZStack，避免惯性减速期拦截首击触控。
                    NeiroScrollQuickButtonsOverlay(
                        isVisible: showsQuickScrollButtons,
                        onScrollToTop: {
                            if !viewportController.scrollToTop(animated: true) {
                                withAnimation(.easeInOut(duration: 0.28)) {
                                    scrollProxy.scrollTo(scrollTopAnchor, anchor: .top)
                                }
                            }
                        },
                        onScrollToBottom: {
                            if !viewportController.scrollToBottom(animated: true) {
                                withAnimation(.easeInOut(duration: 0.28)) {
                                    scrollProxy.scrollTo(scrollBottomAnchor, anchor: .bottom)
                                }
                            }
                        }
                    )
                }
                .transparentHeader(.secondary, NeiroLocalization.string("外部音源"), onBack: { dismiss() }) {
                    Button {
                        performNavigation {
                            await vm.refreshCurrentProvider()
                            return nil
                        }
                    } label: {
                        Image(systemName: "arrow.2.circlepath")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(canSearch && !vm.isLoading ? NeiroTheme.textPrimary : NeiroTheme.textTertiary)
                            .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion && (vm.isLoading || vm.isEnrichingMetadata))
                            .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .disabled(!canSearch || vm.isLoading)
                    .accessibilityLabel("刷新当前音源")
                    .accessibilityHint("刷新当前选中的外部音源并重新加载未完成的标签信息")
                } subbar: {
                    NeiroDockedTransitionHost(
                        tracker: scrollTracker,
                        dockStart: (sortFilterOrders.isEmpty ? 86 : 106) + stickyExtraOffset,
                        dockEnd: (sortFilterOrders.isEmpty ? 108 : 126) + stickyExtraOffset
                    ) {
                        compactStickyHeader {
                            if !viewportController.scrollToTop(animated: true) {
                                withAnimation(.easeInOut(duration: 0.26)) {
                                    scrollProxy.scrollTo(scrollTopAnchor, anchor: .top)
                                }
                            }
                        }
                    }
                }
            }
            .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
            // 常规浏览若已有缓存列表则直接恢复，避免关闭重开反复撞击外源站点；首次为空或失败时触发加载。
            .task {
                if !hasStarted {
                    hasStarted = true
                    keyword = vm.keyword
                }
                if !settings.isEnabled {
                    settings.activateForBrowsing()
                }
                settings.setSelectedProviderID(vm.selectedProviderID)
                guard !vm.isLoading else { return }
                if vm.hasLoaded && !vm.works.isEmpty && vm.error == nil {
                    vm.resumeListMetadataEnrichment()
                } else {
                    await vm.loadInitialContent()
                }
            }
            .onDisappear {
                invalidateNavigation()
                hideQuickButtonsTask?.cancel()
                hideQuickButtonsTask = nil
            }
            .onChange(of: vm.keyword) { _, value in keyword = value }
            .navigationDestination(item: $selectedWork) { work in
                if let api {
                    WorkDetailView(work: work, api: api, externalSources: registry,
                                   onExternalEntitySelected: selectEntity,
                                   onExternalKeywordSearch: searchExternalKeyword)
                        .environment(\.sourceRequestContext, .external)
                }
            }
            .sheet(item: $verificationPage, onDismiss: retryAfterVerification) { page in
                if HentaiAsmrVerificationSession.isSourceURL(page.url) {
                    HentaiAsmrVerificationView(url: page.url) {
                        pendingVerificationRetryURL = page.url
                    }
                } else {
                    JapaneseAsmrVerificationView(url: page.url) {
                        pendingVerificationRetryURL = page.url
                    }
                }
            }
            .sheet(isPresented: $showsArchiveMonthSheet) {
                JapaneseAsmrArchiveMonthSheet(initialSelection: vm.selectedArchiveMonth) { chosen in
                    let cleared = ""
                    keyword = cleared
                    performNavigation {
                        await vm.selectJapaneseAsmrArchiveMonth(chosen, keyword: cleared)
                        return nil
                    }
                }
            }
            .sheet(isPresented: $showsJasmrFilterSheet) {
                JasmrFilterSheet(initialFilters: vm.selectedJasmrFilters) { chosen in
                    let query = keyword
                    performNavigation {
                        await vm.selectJasmrFilters(chosen, keyword: query)
                        return nil
                    }
                }
            }
            .sheet(item: $previewFileItem) { item in
                if let api {
                    FilePreviewView(
                        node: item.node,
                        api: api,
                        resolveMedia: vm.inlineMediaResolver(for: item.node),
                        sourcePageURL: vm.visibleDirectoryWork?.sourceMount?.sourcePageURL
                    )
                }
            }
            // 外源子树不带 asmr.one 的 Referer，避免跨源泄漏。
            .environment(\.sourceRequestContext, .external)
            .environment(blocklist)
        }

        // MARK: - 搜索框

        /// 键盘提交与搜索按钮共用同一路径；清空关键字即回到浏览列表。
        private func submitSearch() {
            let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            performNavigation {
                await vm.submit(keyword: trimmed)
                return nil
            }
        }

        private var canSearch: Bool { hasStarted && settings.isEnabled }

        private func invalidateNavigation() {
            navigationIntent &+= 1
            vm.cancelPendingNavigation()
        }

        private func performNavigation(_ operation: @escaping @MainActor () async -> Work?) {
            invalidateNavigation()
            let intent = navigationIntent
            Task {
                guard intent == navigationIntent, settings.isEnabled else { return }
                let work = await operation()
                guard intent == navigationIntent, settings.isEnabled,
                      let work, vm.canOpen(work) else { return }
                vm.recordOpenedWork(work)
                selectedWork = work
            }
        }

        /// 验证页完全关闭后再重试，避免页面离场取消刚启动的列表请求。
        private func retryAfterVerification() {
            let verifiedURL = pendingVerificationRetryURL
            pendingVerificationRetryURL = nil
            guard let verifiedURL, vm.browserVerificationURL == verifiedURL else { return }
            performNavigation { await vm.retry() }
        }

        private var searchRow: some View {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(NeiroTheme.textTertiary)
                TextField("搜索或留空浏览", text: $keyword)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .submitLabel(.search)
                    .onSubmit { submitSearch() }
                    .accessibilityLabel("搜索关键字")
                    .accessibilityHint("输入关键字后回车搜索，清空后回到浏览列表")
                if !keyword.isEmpty {
                    Button {
                        keyword = ""
                        submitSearch()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空输入")
                }
                Button {
                    submitSearch()
                } label: {
                    Text("搜索")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(canSearch ? NeiroTheme.accentText : NeiroTheme.textTertiary)
                        .frame(minWidth: 44, minHeight: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canSearch)
                .accessibilityLabel("搜索")
                .accessibilityHint("按关键字搜索当前选中的外部音源")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .neiroCardSurface(cornerRadius: 12)
            .padding(.horizontal, 20)
        }

        // MARK: - 来源选择

        /// 来源名称保持可读；采用紧凑下划线页签以释放首屏与筛选栏空间。
        private var providerSelector: some View {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 18) {
                        ForEach(ExternalSourceID.allProviderIDs, id: \.self) { providerID in
                            let isSelected = providerID == vm.selectedProviderID
                            Button {
                                guard !isSelected else { return }
                                let query = keyword
                                performNavigation {
                                    await vm.selectProvider(providerID, keyword: query, forceReload: true)
                                    return nil
                                }
                                var transaction = Transaction()
                                transaction.disablesAnimations = true
                                withTransaction(transaction) {
                                    vm.beginProviderSwitch(providerID, keyword: query)
                                }
                            } label: {
                                Text(ExternalSourceID.displayName(for: providerID))
                                    .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                    .foregroundStyle(isSelected ? NeiroTheme.textPrimary : NeiroTheme.textSecondary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .frame(height: 32)
                                    .overlay(alignment: .bottom) {
                                        if isSelected {
                                            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                                .fill(NeiroTheme.accent)
                                                .frame(height: 2.5)
                                        }
                                    }
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(ExternalSourceID.displayName(for: providerID))
                            .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                            .id(providerID)
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .onAppear { proxy.scrollTo(vm.selectedProviderID, anchor: .center) }
                .onChange(of: vm.selectedProviderID) { _, providerID in
                    proxy.scrollTo(providerID, anchor: .center)
                }
            }
            .overlay(alignment: .bottom) {
                Divider().opacity(0.25)
            }
            .disabled(!settings.isEnabled)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("外部音源")
            .accessibilityHint("保留当前关键词并搜索所选来源")
        }

        // MARK: - 已挂载筛选条件

        /// 与主站搜索框下方芯片保持一致的尺寸与占位；从详情点标签/社团/声优跳入时按顺序追加挂载并去重。
        private var externalFilterChips: some View {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if let entity = vm.selectedEntity {
                        externalFilterChip(
                            title: String(format: NeiroLocalization.string("%@：%@"),
                                          NeiroLocalization.string(entity.taxonomy == .circle ? "社团" : "声优"),
                                          entity.name),
                            accessibilityRemoveLabel: "清除实体筛选"
                        ) {
                            let query = keyword
                            performNavigation {
                                await vm.selectEntity(nil, keyword: query, preserveKeywordFilters: true)
                                return nil
                            }
                        }
                    }
                    ForEach(vm.selectedKeywordFilters, id: \.self) { filter in
                        externalFilterChip(
                            title: String(format: NeiroLocalization.string("%@：%@"),
                                          NeiroLocalization.string(filter.kind.labelKey),
                                          filter.term),
                            accessibilityRemoveLabel: "移除筛选"
                        ) {
                            let query = keyword
                            performNavigation {
                                await vm.removeKeywordFilter(filter, keyword: query)
                                return nil
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
            }
            .padding(.top, 8)
        }

        private func externalFilterChip(
            title: String,
            accessibilityRemoveLabel: LocalizedStringKey,
            onRemove: @escaping () -> Void
        ) -> some View {
            HStack(spacing: 4) {
                Text(title)
                    .lineLimit(1)
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .padding(2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canSearch)
                .accessibilityLabel(accessibilityRemoveLabel)
            }
            .neiroSelection(isSelected: true, compact: true)
            .accessibilityElement(children: .contain)
        }

        private func selectEntity(_ entity: SourceEntityRef) {
            selectedWork = nil
            keyword = ""
            performNavigation {
                await vm.selectEntity(entity, keyword: "", preserveKeywordFilters: true)
                return nil
            }
        }

        private func searchExternalKeyword(_ filter: ExternalKeywordFilter) {
            let trimmed = filter.term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            selectedWork = nil
            keyword = ""
            let normalized = ExternalKeywordFilter(term: trimmed, kind: filter.kind)
            performNavigation {
                await vm.appendKeywordFilter(normalized, keyword: "", preserveEntity: true)
                return nil
            }
        }

        private var sortFilterOrders: [ExternalSourceSortOrder] {
            switch vm.selectedProviderID {
            case ExternalSourceID.jasmr:
                return [.relevance, .latest, .mostViewed, .topRated]
            case ExternalSourceID.hentaiAsmr:
                return [.latest, .mostViewed, .longest, .random]
            case ExternalSourceID.asmrHentai:
                return [.latestRelease, .latestUpload]
            case ExternalSourceID.asmr18Fans:
                return [.latest, .popular, .trending, .topRated]
            case ExternalSourceID.japaneseAsmr:
                return [.latest, .oldestRelease, .mostViewed, .mostCommented, .titleAsc, .titleDesc]
            default:
                return []
            }
        }

        private func sortOrderTitle(_ order: ExternalSourceSortOrder) -> String {
            if vm.selectedProviderID == ExternalSourceID.japaneseAsmr && order == .latest {
                return "最新发布"
            }
            if vm.selectedProviderID == ExternalSourceID.hentaiAsmr {
                if order == .latest { return "最新上传" }
                if order == .longest { return "时长最长" }
                if order == .random { return "随机作品" }
            }
            if vm.selectedProviderID == ExternalSourceID.jasmr {
                if order == .latest { return "最新上传" }
                if order == .topRated { return "最多点赞" }
            }
            return order.displayName
        }

        private func externalSortFilterBar(options: [ExternalSourceSortOrder]) -> some View {
            HStack(spacing: 12) {
                if let totalCount = vm.totalCount, !(vm.isLoading && vm.works.isEmpty) {
                    Text("\(totalCount) 部")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                        .fixedSize()
                }

                NeiroCompactMenu {
                    ForEach(options, id: \.self) { order in
                        let selected = vm.selectedSortOrder == order
                            && (vm.selectedProviderID != ExternalSourceID.asmr18Fans || order != .latest || vm.selectedCategory == nil)
                        let title = sortOrderTitle(order)
                        NeiroMenuButton(LocalizedStringKey(title),
                                        isSelected: selected) {
                            guard !selected else { return }
                            let query = keyword
                            performNavigation {
                                await vm.selectSortOrder(order, keyword: query)
                                return nil
                            }
                        }
                        if order != options.last {
                            Divider().padding(.horizontal, 14)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(LocalizedStringKey(sortOrderTitle(vm.selectedSortOrder)))
                            .font(.footnote.weight(.medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .frame(minHeight: 34)
                }
                .accessibilityLabel(String(format: NeiroLocalization.string("排序字段：%@"),
                                           NeiroLocalization.string(sortOrderTitle(vm.selectedSortOrder))))

                let timeRanges = vm.availableSortTimeRanges
                if !timeRanges.isEmpty {
                    NeiroCompactMenu {
                        ForEach(timeRanges, id: \.self) { range in
                            let selected = vm.selectedSortTimeRange == range
                            NeiroMenuButton(LocalizedStringKey(range.displayName), isSelected: selected) {
                                guard !selected else { return }
                                let query = keyword
                                performNavigation {
                                    await vm.selectSortTimeRange(range, keyword: query)
                                    return nil
                                }
                            }
                            if range != timeRanges.last {
                                Divider().padding(.horizontal, 14)
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(LocalizedStringKey(vm.selectedSortTimeRange.displayName))
                                .font(.footnote.weight(.medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(vm.selectedSortTimeRange != .all ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                        .frame(minHeight: 34)
                    }
                    .accessibilityLabel(String(format: NeiroLocalization.string("时间范围：%@"),
                                               NeiroLocalization.string(vm.selectedSortTimeRange.displayName)))
                }

                if vm.showsJapaneseAsmrFilters {
                    Button {
                        showsArchiveMonthSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            if let archive = vm.selectedArchiveMonth {
                                Text(archive.shortLabel)
                                    .font(.footnote.weight(.medium).monospacedDigit())
                            } else {
                                Text("年月")
                                    .font(.footnote.weight(.medium))
                            }
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(vm.selectedArchiveMonth != nil ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                        .frame(minHeight: 34)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("按年月浏览")
                }

                Spacer(minLength: 0)

                if vm.showsAudienceFilter {
                    audienceFilterMenu
                } else if vm.showsJapaneseAsmrFilters {
                    japaneseAsmrCategoryMenu
                } else if vm.showsJasmrFilters {
                    Button {
                        showsJasmrFilterSheet = true
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(
                                vm.selectedJasmrFilters != .defaultFilter
                                    ? NeiroTheme.accentText
                                    : NeiroTheme.textSecondary
                            )
                            .frame(minWidth: 34, minHeight: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("高级筛选")
                } else if vm.selectedSortOrder.supportsSortDirection {
                    Button {
                        let next: ExternalSourceSortDirection = vm.selectedSortDirection == .desc ? .asc : .desc
                        let query = keyword
                        performNavigation {
                            await vm.selectSortDirection(next, keyword: query)
                            return nil
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(vm.selectedSortDirection == .asc ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(vm.selectedSortDirection == .desc ? "降序" : "升序")
                    .accessibilityHint("点击切换排序方向")
                }
            }
            .frame(minHeight: 32)
            .padding(.horizontal, 20)
            .padding(.top, 6)
            .padding(.bottom, 2)
            .disabled(!canSearch)
        }

        private var selectedJapaneseAsmrCategoryTitle: String {
            guard let slug = vm.selectedCategory?.slug,
                  let matched = JapaneseAsmrSourceProvider.categoryDefinitions.first(where: { $0.slug == slug }) else {
                return "全部"
            }
            return matched.name
        }

        private var japaneseAsmrCategoryMenu: some View {
            NeiroCompactMenu {
                NeiroMenuButton("全部", isSelected: vm.selectedCategory == nil) {
                    guard vm.selectedCategory != nil else { return }
                    let cleared = ""
                    keyword = cleared
                    performNavigation {
                        await vm.selectJapaneseAsmrCategory(nil, keyword: cleared)
                        return nil
                    }
                }
                ForEach(JapaneseAsmrSourceProvider.categoryDefinitions, id: \.slug) { item in
                    Divider().padding(.horizontal, 14)
                    let isSelected = vm.selectedCategory?.slug == item.slug
                    NeiroMenuButton(LocalizedStringKey(item.name), isSelected: isSelected) {
                        guard !isSelected else { return }
                        let cleared = ""
                        keyword = cleared
                        performNavigation {
                            await vm.selectJapaneseAsmrCategory(item, keyword: cleared)
                            return nil
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(LocalizedStringKey(selectedJapaneseAsmrCategoryTitle))
                        .font(.footnote.weight(.medium))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(vm.selectedCategory != nil ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                .frame(minHeight: 34)
            }
            .accessibilityLabel("作品分类与榜单，单选")
        }

        private var selectedAudienceTitle: String {
            guard let slug = vm.selectedCategory?.slug,
                  let audience = ExternalSourcesViewModel.Audience(rawValue: slug) else {
                return "全部"
            }
            return audience.title
        }

        private var audienceFilterMenu: some View {
            NeiroCompactMenu {
                NeiroMenuButton("全部", isSelected: vm.selectedCategory == nil) {
                    guard vm.selectedCategory != nil else { return }
                    let query = keyword
                    performNavigation {
                        await vm.selectAudience(nil, keyword: query)
                        return nil
                    }
                }
                ForEach(ExternalSourcesViewModel.Audience.allCases, id: \.self) { audience in
                    Divider().padding(.horizontal, 14)
                    let isSelected = vm.selectedCategory?.slug == audience.rawValue
                    NeiroMenuButton(LocalizedStringKey(audience.title), isSelected: isSelected) {
                        guard !isSelected else { return }
                        let query = keyword
                        performNavigation {
                            await vm.selectAudience(audience, keyword: query)
                            return nil
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(LocalizedStringKey(selectedAudienceTitle))
                        .font(.footnote.weight(.medium))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(vm.selectedCategory != nil ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                .frame(minHeight: 34)
            }
            .accessibilityLabel("作品分类与榜单，单选")
        }

        private func handleContextAction(_ work: Work, _ action: WorkContextAction) {
            switch action {
            case .copyTitle:
                ClipboardFeedback.copy(work.title, message: "已复制标题")
            case .copyRJ:
                if let sid = work.sourceId?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !sid.isEmpty,
                   sid.range(of: #"^RJ\d{6,8}$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                    ClipboardFeedback.copy(sid.uppercased(), message: "已复制 RJ 号")
                }
            case .favourite, .mark, .addToPlaylist:
                break
            }
        }

        // MARK: - 目录导航

        /// 完整路径横向滚动，每一段都指向真实祖先目录。
        private var directoryBar: some View {
            ExternalDirectoryBreadcrumb(rootTitle: vm.directoryRootLabel, path: vm.directoryPath) { target in
                performNavigation {
                    await vm.goToDirectory(target)
                    return nil
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 2)
        }

        // MARK: - 滚动吸附与快捷定位

        private var stickyExtraOffset: CGFloat {
            let chipsOffset: CGFloat = (vm.selectedEntity != nil || !vm.selectedKeywordFilters.isEmpty) ? 42 : 0
            let hasResume = allowsResumeBanner
                && selectedWork == nil
                && vm.lastViewedWork.map { vm.canOpen($0) && !blocklist.isBlocked($0) } == true
            return chipsOffset + (hasResume ? 52 : 0)
        }

        private func handleExternalScrollOffset(_ newOffset: CGFloat) {
            scrollTracker.offset = newOffset
            if newOffset > 68 {
                if !showsQuickScrollButtons { showsQuickScrollButtons = true }
                hideQuickButtonsTask?.cancel()
                hideQuickButtonsTask = Task {
                    try? await Task.sleep(nanoseconds: 1_800_000_000)
                    guard !Task.isCancelled else { return }
                    showsQuickScrollButtons = false
                }
            } else {
                hideQuickButtonsTask?.cancel()
                if showsQuickScrollButtons { showsQuickScrollButtons = false }
            }
        }

        private func compactStickyHeader(onScrollToTop: @escaping () -> Void) -> some View {
            HStack(spacing: 8) {
                NeiroCompactMenu(minHitWidth: 0, minHitHeight: 28) {
                    ForEach(ExternalSourceID.allProviderIDs, id: \.self) { providerID in
                        let isSelected = providerID == vm.selectedProviderID
                        NeiroMenuButton(LocalizedStringKey(ExternalSourceID.displayName(for: providerID)),
                                        isSelected: isSelected) {
                            guard !isSelected else { return }
                            let query = keyword
                            performNavigation {
                                await vm.selectProvider(providerID, keyword: query, forceReload: true)
                                return nil
                            }
                            var transaction = Transaction()
                            transaction.disablesAnimations = true
                            withTransaction(transaction) {
                                vm.beginProviderSwitch(providerID, keyword: query)
                            }
                        }
                        if providerID != ExternalSourceID.allProviderIDs.last {
                            Divider().padding(.horizontal, 14)
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(ExternalSourceID.displayName(for: vm.selectedProviderID))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(NeiroTheme.accentCrimson,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .contentShape(Rectangle())
                }

                if !sortFilterOrders.isEmpty {
                    NeiroCompactMenu(minHitWidth: 0, minHitHeight: 28) {
                        ForEach(sortFilterOrders, id: \.self) { order in
                            let selected = vm.selectedSortOrder == order
                                && (vm.selectedProviderID != ExternalSourceID.asmr18Fans || order != .latest || vm.selectedCategory == nil)
                            let title = sortOrderTitle(order)
                            NeiroMenuButton(LocalizedStringKey(title), isSelected: selected) {
                                guard !selected else { return }
                                let query = keyword
                                performNavigation {
                                    await vm.selectSortOrder(order, keyword: query)
                                    return nil
                                }
                            }
                            if order != sortFilterOrders.last {
                                Divider().padding(.horizontal, 14)
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(LocalizedStringKey(sortOrderTitle(vm.selectedSortOrder)))
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                        }
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .frame(height: 28)
                        .contentShape(Rectangle())
                    }
                }

                Spacer(minLength: 4)

                if let totalCount = vm.totalCount {
                    Text("\(totalCount) 部")
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                        .fixedSize()
                }

                Button(action: onScrollToTop) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回顶部")
            }
            .frame(height: 28)
            .padding(.horizontal, 16)
            .padding(.top, -14)
            .padding(.bottom, 4)
        }

        // MARK: - 结果

        @ViewBuilder
        private var results: some View {
            if !hasStarted || (vm.isLoading && vm.works.isEmpty && vm.visibleDirectoryWork == nil) {
                if vm.isDirectorySource {
                    DirectoryRowsSkeleton(count: 6, horizontalPadding: 16)
                        .padding(.top, 10)
                        .frame(minHeight: 300, alignment: .top)
                } else {
                    WorkGridSkeleton()
                        .padding(.horizontal, 20)
                        .frame(minHeight: 300, alignment: .top)
                }
            } else if let error = vm.error {
                errorState(error)
            } else if vm.works.isEmpty && vm.visibleDirectoryWork == nil {
                EmptyStateView(title: LocalizedStringKey(vm.isDirectoryRoot ? "没有可浏览的文件夹" : (vm.isBrowsing ? "没有可浏览的内容" : "没有找到作品")),
                               systemImage: vm.isBrowsing ? "folder" : "magnifyingglass",
                               message: LocalizedStringKey(vm.isDirectoryRoot ? "该来源根目录没有文件夹"
                                   : vm.isBrowsing
                                   ? "该来源没有返回目录或作品，可换个来源或输入关键字搜索"
                                   : "换个关键字或切换外部音源再试"))
            } else if vm.isLoading && !vm.isDirectorySource {
                WorkGridSkeleton()
                    .padding(.horizontal, 20)
                    .frame(minHeight: 300, alignment: .top)
            } else {
                if !vm.works.isEmpty {
                    if vm.works.allSatisfy(\.isSourceDirectory) {
                        directoryList
                            .opacity(vm.isLoading ? 0.5 : 1.0)
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: vm.isLoading)
                    } else {
                        // 作品沿用共享卡片；目录与作品的显示由模型身份决定。
                        MasonryWorkGrid(
                            works: vm.works,
                            coverURLs: vm.coverURLs,
                            onTapWork: open,
                            onContextAction: handleContextAction,
                            onRefreshWorkMetadata: { work in
                                Task { await vm.refreshWorkMetadata(for: work) }
                            },
                            appliesBlocklist: true,
                            hidesUnenrichedExternalTags: vm.isEnrichingMetadata,
                            hidesLegacyUpdatedDate: true,
                            isExternalWorkPendingEnrichment: { work in
                                vm.isPendingMetadataEnrichment(for: work)
                            },
                            viewportHeight: scrollViewportHeight,
                            viewportCoordinateSpaceName: "externalMasonryViewport",
                            onWorkVisibilityChanged: { work, isVisible in
                                if isVisible {
                                    vm.markWorkAppeared(work)
                                } else {
                                    vm.markWorkDisappeared(work)
                                }
                            }
                        )
                        .padding(.horizontal, 20)
                    }
                }
                if let directoryWork = vm.visibleDirectoryWork {
                    inlineDirectoryFilesSection(directoryWork)
                }
                // 由 NumericPaginationBar 按真实条数决定显隐，确保调大每页条数后仍可切换回小页长。
                NumericPaginationBar(
                    page: $vm.page,
                    totalPages: vm.totalPages,
                    pageSize: $vm.pageSize,
                    totalCount: vm.totalCount,
                    onApply: {
                        let requestedPage = vm.page
                        performNavigation {
                            await vm.load(page: requestedPage)
                            return nil
                        }
                    },
                    allowsPageSizeSelection: vm.allowsPageSizeSelection
                )
                .padding(.horizontal, 20)
            }
        }

        private func open(_ work: Work) {
            guard vm.canOpen(work) else { return }
            if vm.isDirectorySource, let path = work.sourceMount?.rawWorkKey {
                keyword = ""
                performNavigation {
                    await vm.openDirectoryInline(path)
                    return nil
                }
            } else {
                openDetail(work)
            }
        }

        private func openDetail(_ work: Work) {
            guard vm.canOpen(work) else { return }
            invalidateNavigation()
            allowsResumeBanner = false
            vm.recordOpenedWork(work)
            selectedWork = work
        }

        private func resumeWorkBanner(_ work: Work) -> some View {
            HStack(spacing: 10) {
                resumeWorkText(work)
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button("打开") {
                    openDetail(work)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(NeiroTheme.accentText)
                .frame(minHeight: 30)
                .contentShape(Rectangle())
                .buttonStyle(.plain)

                Button(NeiroLocalization.string("关闭提示")) {
                    allowsResumeBanner = false
                    vm.clearLastViewedWork()
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(NeiroTheme.textTertiary)
                .frame(minHeight: 30)
                .contentShape(Rectangle())
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .neiroCardSurface(cornerRadius: 12)
            .padding(.horizontal, 20)
            .padding(.top, 8)
        }

        private func resumeWorkText(_ work: Work) -> Text {
            let pattern = NeiroLocalization.string("继续查看：%@")
            if let range = pattern.range(of: "%@") {
                let prefix = String(pattern[..<range.lowerBound])
                let suffix = String(pattern[range.upperBound...])
                return Text(prefix).foregroundStyle(NeiroTheme.accentText)
                    + Text(work.title).foregroundStyle(NeiroTheme.textPrimary)
                    + Text(suffix).foregroundStyle(NeiroTheme.textPrimary)
            }
            return Text(String(format: pattern, work.title))
                .foregroundStyle(NeiroTheme.textPrimary)
        }

        private func playInlineTrack(_ node: TrackNode) {
            guard let queue = vm.inlinePlaybackQueue(for: node) else { return }
            player.cacheWork(queue.work)
            player.playQueue(queue.tracks, from: queue.startIndex)
        }

        private func openInlineFile(_ node: TrackNode) {
            if node.isAudio {
                playInlineTrack(node)
            } else {
                previewFileItem = DirectoryPreviewItem(node: node)
            }
        }

        @ViewBuilder
        private func inlineDirectoryFilesSection(_ directoryWork: Work) -> some View {
            let files = hideSubtitlesInFileBrowser
                ? vm.inlineDirectoryFiles.filter { !$0.isSubtitleFile }
                : vm.inlineDirectoryFiles
            if vm.isLoadingDirectoryNodes && files.isEmpty {
                DirectoryRowsSkeleton(count: 5, horizontalPadding: 16)
                    .padding(.top, 6)
                    .transition(.opacity)
            } else if let dirError = vm.directoryNodesError {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 36, weight: .regular))
                        .foregroundStyle(NeiroTheme.dangerText)
                    Text(dirError)
                        .font(.subheadline)
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .multilineTextAlignment(.center)
                    Button("重试") {
                        performNavigation {
                            await vm.reloadInlineDirectoryNodesIfNeeded()
                            return nil
                        }
                    }
                    .buttonStyle(NeiroTextActionStyle())
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
                .padding(.vertical, 28)
            } else if files.isEmpty {
                if vm.works.isEmpty {
                    InlineEmptyState(title: "该目录暂无文件", systemImage: "folder")
                        .padding(.vertical, 24)
                }
            } else {
                LazyVStack(spacing: 5) {
                    ForEach(files) { node in
                        inlineDirectoryFileRow(node)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, vm.works.isEmpty ? 6 : 4)
                .opacity(vm.isLoadingDirectoryNodes ? 0.55 : 1.0)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: vm.isLoadingDirectoryNodes)
            }
        }

        private func inlineDirectoryFileRow(_ node: TrackNode) -> some View {
            let isPlayingCurrent = node.isAudio
                && node.sourceTrackMount?.rawTrackKey != nil
                && player.currentTrack?.hash == node.sourceTrackMount?.rawTrackKey
            return Button {
                openInlineFile(node)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: TrackNodeFileStyle.iconName(for: node))
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(isPlayingCurrent ? NeiroTheme.accentText : TrackNodeFileStyle.iconColor(for: node, colorScheme: colorScheme))
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2.5) {
                        Text(TrackNodeFileStyle.displayTitle(for: node))
                            .font(.system(size: 12.5, weight: isPlayingCurrent ? .semibold : .medium))
                            .foregroundStyle(isPlayingCurrent ? NeiroTheme.accentText : NeiroTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        let meta = inlineNodeMetaText(for: node)
                        if !meta.isEmpty {
                            Text(meta)
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(NeiroTheme.textTertiary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if isPlayingCurrent {
                        if player.isPlaying {
                            NowPlayingWaveform(color: NeiroTheme.accentText)
                        } else {
                            Image(systemName: "pause.fill")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(NeiroTheme.accentText)
                                .frame(width: 20)
                        }
                    } else if !node.isAudio {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textTertiary)
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .frame(minHeight: 42)
                .neiroCardSurface(cornerRadius: 9)
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.16 : 0.04), radius: 3.5, y: 1.5)
                .overlay {
                    if isPlayingCurrent {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(NeiroTheme.accentText.opacity(0.88), lineWidth: 0.7)
                            .shadow(color: NeiroTheme.accentText.opacity(0.36), radius: 4)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }

        private func inlineNodeMetaText(for node: TrackNode) -> String {
            var parts: [String] = []
            let ext = node.fileExtension.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if !ext.isEmpty { parts.append(ext) }
            if let size = node.size {
                let bytes = Double(size)
                if bytes >= 1_000_000 {
                    parts.append(String(format: "%.1f MB", bytes / 1_000_000))
                } else if bytes >= 1_000 {
                    parts.append(String(format: "%.1f KB", bytes / 1_000))
                } else {
                    parts.append("\(size) B")
                }
            }
            return parts.joined(separator: " · ")
        }

        private var directoryList: some View {
            LazyVStack(spacing: 5) {
                ForEach(vm.works) { work in
                    Button { open(work) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "folder.fill")
                                .font(.system(size: 17, weight: .medium))
                                .foregroundStyle(TrackNodeFileStyle.folderColor(colorScheme: colorScheme))
                                .frame(width: 22)
                            VStack(alignment: .leading, spacing: 2.5) {
                                Text(work.title)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(NeiroTheme.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                if let modifiedAt = work.externalMetadata?.sourceModifiedAt {
                                    ExternalSourceModificationTime(date: modifiedAt)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(NeiroTheme.textTertiary)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .frame(minHeight: 38)
                        .neiroCardSurface(cornerRadius: 9)
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0.16 : 0.04), radius: 3.5, y: 1.5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("打开文件夹")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 5)
        }

        /// 权限限制指向原站；请求失败保留原目标的重试入口。
        private func errorState(_ message: String) -> some View {
            let requiresVerification = vm.browserVerificationURL != nil
            return VStack(spacing: 14) {
                Image(systemName: requiresVerification ? "lock.shield" : "exclamationmark.triangle")
                    .font(.system(size: 36, weight: .regular))
                    .foregroundStyle(NeiroTheme.textSecondary)
                Text(vm.errorTitle)
                    .font(.headline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                Text(requiresVerification
                     ? String(format: NeiroLocalization.string("请完成 %@ 的网页验证后重试。"),
                              ExternalSourceID.displayName(for: vm.selectedProviderID))
                     : message)
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 280)
                if let verificationURL = vm.browserVerificationURL {
                    Button("打开验证") {
                        pendingVerificationRetryURL = nil
                        verificationPage = VerificationPage(url: verificationURL)
                    }
                    .buttonStyle(CompactPrimaryActionStyle())
                    .padding(.top, 4)
                    .accessibilityHint("在站内浏览页完成 \(ExternalSourceID.displayName(for: vm.selectedProviderID)) 验证后，重试原请求")
                } else if let sourcePageURL = vm.errorSourcePageURL {
                    Link("在源站查看", destination: sourcePageURL)
                        .buttonStyle(NeiroTextActionStyle())
                        .padding(.top, 4)
                        .accessibilityHint("打开此内容的原始网页")
                } else {
                    Button("重试") {
                        performNavigation { await vm.retry() }
                    }
                    .buttonStyle(NeiroTextActionStyle())
                    .padding(.top, 4)
                    .accessibilityHint("重新请求当前外部音源")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        }
    }
}

/// 源站的修改时间按设备时区显示，与作品发布日期分开。
@MainActor
struct ExternalSourceModificationTime: View {
    let date: Date
    @Environment(\.timeZone) private var timeZone

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    var body: some View {
        Text("更新于 \(formattedDate)")
            .font(.system(size: 10).monospacedDigit())
            .foregroundStyle(NeiroTheme.textTertiary)
            .lineLimit(1)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var formattedDate: String {
        if Self.formatter.timeZone != timeZone { Self.formatter.timeZone = timeZone }
        return Self.formatter.string(from: date)
    }
}

struct ExternalDirectoryBreadcrumb: View {
    var rootTitle: String = "ROOT"
    let path: [String]
    let onSelect: (String) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    let isRootCurrent = path.isEmpty
                    Button {
                        guard !isRootCurrent else { return }
                        onSelect("")
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "folder")
                                .font(.system(size: 11, weight: .semibold))
                            Text(rootTitle)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .modifier(NeiroBreadcrumbSegmentModifier(isHighlighted: isRootCurrent, isCurrent: isRootCurrent))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("来源根目录")
                    .accessibilityAddTraits(isRootCurrent ? [.isSelected] : [])
                    .id(0)

                    ForEach(Array(path.enumerated()), id: \.offset) { index, directory in
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(NeiroTheme.textTertiary.opacity(0.65))
                            .accessibilityHidden(true)
                        let isCurrent = index == path.count - 1
                        Button {
                            guard !isCurrent else { return }
                            onSelect(directory)
                        } label: {
                            HStack(spacing: 4) {
                                if isCurrent {
                                    Image(systemName: "folder.fill")
                                        .font(.system(size: 11, weight: .semibold))
                                }
                                Text(AListDisplayName.presented(rawName: AListPaths.lastComponent(directory)))
                                    .lineLimit(1)
                                    .truncationMode(isCurrent ? .middle : .tail)
                                    .frame(maxWidth: isCurrent ? 148 : 82, alignment: .leading)
                            }
                            .modifier(NeiroBreadcrumbSegmentModifier(isHighlighted: isCurrent, isCurrent: isCurrent))
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(isCurrent ? "当前目录" : "上级目录")
                        .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
                        .id(index + 1)
                    }
                }
            }
            .modifier(NeiroBreadcrumbTrackModifier())
            .onAppear { proxy.scrollTo(path.count, anchor: .trailing) }
            .onChange(of: path) { _, path in
                proxy.scrollTo(path.count, anchor: .trailing)
            }
        }
    }
}

/// JapaneseASMR 年度与月份高级归档筛选弹窗（对应站点 `extended-search` 年月榜单）。
@MainActor
private struct JapaneseAsmrArchiveMonthSheet: View {
    let initialSelection: ExternalSourceArchiveMonth?
    let onApply: (ExternalSourceArchiveMonth?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draftYear: Int?
    @State private var draftMonth: Int?

    private static let earliestYear = 2018
    private static let monthColumns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

    init(initialSelection: ExternalSourceArchiveMonth?,
         onApply: @escaping (ExternalSourceArchiveMonth?) -> Void) {
        self.initialSelection = initialSelection
        self.onApply = onApply
        _draftYear = State(initialValue: initialSelection?.year)
        _draftMonth = State(initialValue: initialSelection?.month)
    }

    private var currentYear: Int {
        Calendar(identifier: .gregorian).component(.year, from: Date())
    }

    private var currentMonth: Int {
        Calendar(identifier: .gregorian).component(.month, from: Date())
    }

    private var availableYears: [Int] {
        let maxYear = max(2026, currentYear)
        return Array((Self.earliestYear...maxYear).reversed())
    }

    private var monthLabels: [String] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: NeiroLocalization.currentIdentifier)
        return formatter.shortMonthSymbols ?? (1...12).map { "\($0)" }
    }

    var body: some View {
        ExternalFilterSheetContainer(
            title: "按年月浏览",
            showsReset: draftYear != nil,
            onReset: {
                draftYear = nil
                draftMonth = nil
            },
            onDone: {
                let result = draftYear.flatMap { ExternalSourceArchiveMonth(year: $0, month: draftMonth) }
                onApply(result)
                dismiss()
            }
        ) {
            VStack(alignment: .leading, spacing: 20) {
                yearSection
                if let selectedYear = draftYear {
                    monthSection(for: selectedYear)
                }
            }
        }
    }

    private var yearSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("年份")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
            LazyVGrid(columns: Self.monthColumns, spacing: 8) {
                gridChip(label: Text("全部"), isSelected: draftYear == nil, isDisabled: false) {
                    draftYear = nil
                    draftMonth = nil
                }
                ForEach(availableYears, id: \.self) { year in
                    gridChip(label: Text(String(year)), isSelected: draftYear == year, isDisabled: false) {
                        draftYear = year
                        if year == currentYear, let m = draftMonth, m > currentMonth {
                            draftMonth = nil
                        }
                    }
                }
            }
        }
    }

    private func monthSection(for year: Int) -> some View {
        let symbols = monthLabels
        return VStack(alignment: .leading, spacing: 10) {
            Text("月份")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
            LazyVGrid(columns: Self.monthColumns, spacing: 8) {
                gridChip(label: Text("全年"), isSelected: draftMonth == nil, isDisabled: false) {
                    draftMonth = nil
                }
                ForEach(1...12, id: \.self) { month in
                    let isFuture = (year == currentYear && month > currentMonth)
                    let label = (month - 1) < symbols.count ? symbols[month - 1] : "\(month)"
                    gridChip(label: Text(verbatim: label), isSelected: draftMonth == month, isDisabled: isFuture) {
                        draftMonth = month
                    }
                }
            }
        }
    }

    private func gridChip(label: Text, isSelected: Bool, isDisabled: Bool, action: @escaping () -> Void) -> some View {
        ExternalFilterChipButton(label: label, isSelected: isSelected, isDisabled: isDisabled, action: action)
    }
}

/// 外源筛选半屏容器：无底板居中纯文字顶栏 + 自适应滚动内容，避免 iOS 26 工具栏胶囊背景。
@MainActor
private struct ExternalFilterSheetContainer<Content: View>: View {
    let title: String
    let showsReset: Bool
    let onReset: () -> Void
    let onDone: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            content()
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .background(NeiroTheme.background)
        .neiroSheetHeader(
            title: title,
            leading: {
                if showsReset {
                    Button("重置", action: onReset)
                        .buttonStyle(NeiroTextActionStyle())
                }
            },
            trailing: {
                Button("完成", action: onDone)
                    .buttonStyle(NeiroTextActionStyle())
            }
        )
        .neiroSheetSurface()
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

/// JASMR 多维筛选弹窗（上传日期、时长区间、年龄分级与搜索曲目开关）。
@MainActor
private struct JasmrFilterSheet: View {
    let initialFilters: ExternalJasmrFilterOptions
    let onApply: (ExternalJasmrFilterOptions) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: ExternalJasmrFilterOptions

    private static let fourColumns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)
    private static let threeColumns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)

    init(initialFilters: ExternalJasmrFilterOptions,
         onApply: @escaping (ExternalJasmrFilterOptions) -> Void) {
        self.initialFilters = initialFilters
        self.onApply = onApply
        _draft = State(initialValue: initialFilters)
    }

    var body: some View {
        ExternalFilterSheetContainer(
            title: "高级筛选",
            showsReset: draft != .defaultFilter,
            onReset: { draft = .defaultFilter },
            onDone: {
                onApply(draft)
                dismiss()
            }
        ) {
            VStack(alignment: .leading, spacing: 20) {
                uploadDateSection
                minDurationSection
                maxDurationSection
                ageRatingSection
                extraSection
            }
        }
    }

    private var uploadDateSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("上传日期")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
            LazyVGrid(columns: Self.fourColumns, spacing: 8) {
                ForEach(ExternalJasmrFilterOptions.UploadDate.allCases, id: \.self) { option in
                    ExternalFilterChipButton(
                        label: Text(LocalizedStringKey(option.displayName)),
                        isSelected: draft.uploadDate == option,
                        isDisabled: false
                    ) {
                        draft.uploadDate = option
                    }
                }
            }
        }
    }

    private var minDurationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("最短时长")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
            LazyVGrid(columns: Self.fourColumns, spacing: 8) {
                ForEach(ExternalJasmrFilterOptions.minDurationPresets, id: \.self) { minutes in
                    let label = ExternalJasmrFilterOptions.durationPresetLabel(minutes: minutes)
                    ExternalFilterChipButton(
                        label: Text(LocalizedStringKey(label)),
                        isSelected: draft.minDurationMinutes == minutes,
                        isDisabled: false
                    ) {
                        draft.minDurationMinutes = minutes
                        if draft.maxDurationMinutes < ExternalJasmrFilterOptions.unlimitedMaxDurationMinutes,
                           minutes > draft.maxDurationMinutes {
                            draft.maxDurationMinutes = ExternalJasmrFilterOptions.unlimitedMaxDurationMinutes
                        }
                    }
                }
            }
        }
    }

    private var maxDurationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("最长时长")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
            LazyVGrid(columns: Self.fourColumns, spacing: 8) {
                ForEach(ExternalJasmrFilterOptions.maxDurationPresets, id: \.self) { minutes in
                    let label = ExternalJasmrFilterOptions.durationPresetLabel(minutes: minutes, isMaxLimit: true)
                    ExternalFilterChipButton(
                        label: Text(LocalizedStringKey(label)),
                        isSelected: draft.maxDurationMinutes == minutes,
                        isDisabled: false
                    ) {
                        draft.maxDurationMinutes = minutes
                        if minutes < ExternalJasmrFilterOptions.unlimitedMaxDurationMinutes,
                           draft.minDurationMinutes > minutes {
                            draft.minDurationMinutes = minutes
                        }
                    }
                }
            }
        }
    }

    private var ageRatingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("年龄分级")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
            LazyVGrid(columns: Self.threeColumns, spacing: 8) {
                ExternalFilterChipButton(
                    label: Text("全年龄"),
                    isSelected: draft.includeAllAges,
                    isDisabled: draft.includeAllAges && !draft.includeR15 && !draft.includeR18
                ) {
                    draft.includeAllAges.toggle()
                }
                ExternalFilterChipButton(
                    label: Text("R15"),
                    isSelected: draft.includeR15,
                    isDisabled: !draft.includeAllAges && draft.includeR15 && !draft.includeR18
                ) {
                    draft.includeR15.toggle()
                }
                ExternalFilterChipButton(
                    label: Text("R18"),
                    isSelected: draft.includeR18,
                    isDisabled: !draft.includeAllAges && !draft.includeR15 && draft.includeR18
                ) {
                    draft.includeR18.toggle()
                }
            }
        }
    }

    private var extraSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("额外选项")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
            LazyVGrid(columns: Self.threeColumns, spacing: 8) {
                ExternalFilterChipButton(
                    label: Text("搜索曲目"),
                    isSelected: draft.searchTracks,
                    isDisabled: false
                ) {
                    draft.searchTracks.toggle()
                }
            }
        }
    }
}

private struct ExternalFilterChipButton: View {
    let label: Text
    let isSelected: Bool
    let isDisabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            label
                .font(.subheadline.weight(isSelected ? .semibold : .medium).monospacedDigit())
                .foregroundStyle(
                    isSelected ? .white : (isDisabled ? NeiroTheme.textTertiary.opacity(0.45) : NeiroTheme.textPrimary)
                )
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(
                    RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                        .fill(isSelected ? NeiroTheme.accent : NeiroTheme.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                        .strokeBorder(isSelected ? NeiroTheme.accent : NeiroTheme.hairline, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
    }
}
