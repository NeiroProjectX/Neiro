import Foundation
import SwiftUI

/// 外部音源只读浏览页：按当前来源浏览或检索，作品详情在本页导航栈内打开。
/// 每次新进入默认浏览 HentaiASMR，详情返回保留当前来源与列表位置。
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
        @Environment(\.dismiss) private var dismiss
        @Environment(\.asmrAPI) private var api
        @Environment(ExternalSourceRegistry.self) private var registry
        @Environment(ExternalSourcesSettings.self) private var settings
        /// 网格组件从环境读取屏蔽规则；外源列表不参与屏蔽，但环境值必须存在。
        @Environment(BlocklistStore.self) private var blocklist

        private struct VerificationPage: Identifiable {
            let url: URL
            var id: String { url.absoluteString }
        }

        init(registry: ExternalSourceRegistry, settings: ExternalSourcesSettings, initialEntity: SourceEntityRef?) {
            _vm = State(initialValue: ExternalSourcesViewModel(registry: registry,
                                                               settings: settings,
                                                               initialProviderID: ExternalSourceID.hentaiAsmr,
                                                               initialEntity: initialEntity))
        }

        #if DEBUG
        init(registry: ExternalSourceRegistry, settings: ExternalSourcesSettings,
             initialEntity: SourceEntityRef?, viewModel: ExternalSourcesViewModel?) {
            self.init(registry: registry, settings: settings, initialEntity: initialEntity)
            if let viewModel { _vm = State(initialValue: viewModel) }
        }
        #endif

        var body: some View {
            // 与 PreferencesView 一致：在滚动内容内预留导航高度，避免重复顶部内边距。
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
                    Color.clear.frame(height: 12)
                    searchRow
                    Color.clear.frame(height: 8)
                    providerSelector
                    if vm.showsAudienceFilter {
                        browseSectionSelector
                    }
                    if let entity = vm.selectedEntity {
                        entityFilter(entity)
                    }
                    if vm.canGoUp {
                        directoryBar
                    }
                    results
                }
                .miniPlayerContentPadding()
            }
            .scrollIndicators(.hidden)
            .transparentHeader(.secondary, NeiroLocalization.string("外部音源")) { dismiss() }
            .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
            // 进入即列出默认内容，避免空白页要求用户先搜索。
            .task {
                guard !hasStarted else {
                    vm.resumeListMetadataEnrichment()
                    return
                }
                hasStarted = true
                invalidateNavigation()
                settings.activateForBrowsing()
                settings.setSelectedProviderID(vm.selectedProviderID)
                await vm.loadInitialContent()
            }
            .onDisappear { invalidateNavigation() }
            .onChange(of: vm.keyword) { _, value in keyword = value }
            .navigationDestination(item: $selectedWork) { work in
                if let api {
                    WorkDetailView(work: work, api: api, externalSources: registry,
                                   onExternalEntitySelected: selectEntity)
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
            // 外源子树不带 asmr.one 的 Referer，避免跨源泄漏。
            .environment(\.sourceRequestContext, .external)
            // 网格组件要求该环境值存在；外源作品不参与屏蔽判定。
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

        /// 来源名称保持可读；增加站点时横向滚动，不压缩成五个窄按钮。
        private var providerSelector: some View {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(ExternalSourceID.allProviderIDs, id: \.self) { providerID in
                            let isSelected = providerID == vm.selectedProviderID
                            Button {
                                guard !isSelected else { return }
                                let query = keyword
                                performNavigation {
                                    await vm.selectProvider(providerID, keyword: query)
                                    return nil
                                }
                            } label: {
                                Text(ExternalSourceID.displayName(for: providerID))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .neiroSelection(isSelected: isSelected)
                                    .frame(minHeight: 44)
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
            .disabled(!settings.isEnabled)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("外部音源")
            .accessibilityHint("保留当前关键词并搜索所选来源")
        }

        // MARK: - 受众与实体筛选

        private var browseSectionSelector: some View {
            ViewThatFits(in: .horizontal) {
                browseSectionOptions
                    .frame(maxWidth: .infinity)
                ScrollView(.horizontal, showsIndicators: false) {
                    browseSectionOptions
                }
            }
            .disabled(!canSearch)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("作品分类与榜单，单选")
        }

        private var browseSectionOptions: some View {
            HStack(spacing: 4) {
                audienceButton("全部", category: nil)
                ForEach(ExternalSourcesViewModel.Audience.allCases, id: \.self) { audience in
                    let category = vm.audienceCategories.first { $0.slug == audience.rawValue }
                    audienceButton(audience.title, category: category, isAvailable: category != nil)
                }
                ForEach([ExternalSourceSortOrder.trending, .topRated, .popular], id: \.self) { order in
                    let isSelected = vm.selectedSortOrder == order
                    Button {
                        guard !isSelected else { return }
                        let query = keyword
                        performNavigation {
                            await vm.selectSortOrder(order, keyword: query)
                            return nil
                        }
                    } label: {
                        browseOptionLabel(order.displayName, isSelected: isSelected)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 20)
        }

        private func audienceButton(_ title: String, category: SourceEntityRef?, isAvailable: Bool = true) -> some View {
            let isSelected = isAvailable && vm.selectedSortOrder == .latest && vm.selectedCategory?.id == category?.id
            return Button {
                guard isAvailable, !isSelected else { return }
                let query = keyword
                performNavigation {
                    await vm.selectCategory(category, keyword: query)
                    return nil
                }
            } label: {
                browseOptionLabel(title, isSelected: isSelected)
            }
            .buttonStyle(.plain)
            .disabled(!isAvailable)
            .accessibilityLabel(title.neiroLocalized)
            .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        }

        /// `title` 的形参是 `String`（部分来自枚举的 `displayName`），`Text` 的
        /// `String` 重载按原样显示，因此在这里查表。
        private func browseOptionLabel(_ title: String, isSelected: Bool) -> some View {
            Text(title.neiroLocalized)
                .font(.caption.weight(isSelected ? .bold : .semibold))
                .foregroundStyle(NeiroTheme.selectionForeground(isSelected))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 4)
                .padding(.vertical, 6)
                .frame(minWidth: title.count <= 2 ? 40 : 48)
                .background(NeiroTheme.selectionFill(isSelected),
                            in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }

        private func entityFilter(_ entity: SourceEntityRef) -> some View {
            HStack(spacing: 12) {
                Text(String(format: NeiroLocalization.string("%@：%@"),
                            NeiroLocalization.string(entity.taxonomy == .circle ? "社团" : "声优"),
                            entity.name))
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    let query = keyword
                    performNavigation {
                        await vm.selectEntity(nil, keyword: query)
                        return nil
                    }
                } label: {
                    Label("清除", systemImage: "xmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .fixedSize()
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除实体筛选")
            }
            .padding(.horizontal, 14)
            .neiroCardSurface(cornerRadius: 12)
            .padding(.horizontal, 20)
            .padding(.vertical, 6)
            .disabled(!canSearch)
        }

        private func selectEntity(_ entity: SourceEntityRef) {
            let query = keyword
            selectedWork = nil
            performNavigation {
                await vm.selectEntity(entity, keyword: query)
                return nil
            }
        }

        // MARK: - 目录导航

        /// 完整路径横向滚动，每一段都指向真实祖先目录。
        private var directoryBar: some View {
            ExternalDirectoryBreadcrumb(path: vm.directoryPath) { target in
                performNavigation {
                    await vm.goToDirectory(target)
                    return nil
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
        }

        // MARK: - 结果

        @ViewBuilder
        private var results: some View {
            if !hasStarted || (vm.isLoading && vm.works.isEmpty && vm.visibleDirectoryWork == nil) {
                LoadingView(text: vm.isBrowsing ? "加载中…" : "搜索中…")
                    .frame(minHeight: 300)
            } else if let error = vm.error {
                errorState(error)
            } else if vm.works.isEmpty && vm.visibleDirectoryWork == nil {
                EmptyStateView(title: LocalizedStringKey(vm.isDirectoryRoot ? "没有可浏览的文件夹" : (vm.isBrowsing ? "没有可浏览的内容" : "没有找到作品")),
                               systemImage: vm.isBrowsing ? "folder" : "magnifyingglass",
                               message: LocalizedStringKey(vm.isDirectoryRoot ? "该来源根目录没有文件夹"
                                   : vm.isBrowsing
                                   ? "该来源没有返回目录或作品，可换个来源或输入关键字搜索"
                                   : "换个关键字或切换外部音源再试"))
            } else {
                if vm.isLoading {
                    // 翻页时保留旧网格，避免内容闪空。
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                if let work = vm.visibleDirectoryWork {
                    directoryFilesEntry(work)
                }
                if !vm.works.isEmpty {
                    if vm.works.allSatisfy(\.isSourceDirectory) {
                        directoryList
                    } else {
                        // 作品沿用共享卡片；目录与作品的显示由模型身份决定。
                        MasonryWorkGrid(
                            works: vm.works,
                            coverURLs: vm.coverURLs,
                            onTapWork: open,
                            appliesBlocklist: false
                        )
                        .padding(.horizontal, 20)
                    }
                }
                // 是否出现交给分页栏按真实条数判定：这里再按页数挡一次，会把"每页调大后整条分页栏
                // 消失、再也回不到小页长"的故障原样复制到这个页面。页长不可选的来源由分页栏自行
                // 保持单页不出现。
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
            if work.isSourceDirectory, let path = work.sourceMount?.rawWorkKey {
                performNavigation { await vm.enterDirectory(path) }
            } else {
                openDetail(work)
            }
        }

        private func openDetail(_ work: Work) {
            guard vm.canOpen(work) else { return }
            invalidateNavigation()
            selectedWork = work
        }

        private var directoryList: some View {
            LazyVStack(spacing: 8) {
                ForEach(vm.works) { work in
                    Button { open(work) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "folder.fill")
                                .font(.system(size: 20))
                                .foregroundStyle(NeiroTheme.accentText)
                                .frame(width: 26)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(work.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(NeiroTheme.textPrimary)
                                    .lineLimit(2)
                                if let modifiedAt = work.externalMetadata?.sourceModifiedAt {
                                    ExternalSourceModificationTime(date: modifiedAt)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(NeiroTheme.textTertiary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .frame(minHeight: 52)
                        .neiroCardSurface(cornerRadius: 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("打开文件夹")
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
        }

        /// 主动回退的子目录保留文件入口，点击含文件的目录时直接进入详情。
        private func directoryFilesEntry(_ work: Work) -> some View {
            Button { openDetail(work) } label: {
                HStack(spacing: 12) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 22))
                        .foregroundStyle(NeiroTheme.accentText)
                        .frame(width: 26)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(work.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .lineLimit(2)
                        Text("查看此目录的文件")
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
                .padding(14)
                .neiroCardSurface(cornerRadius: 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 20)
            .padding(.vertical, 4)
        }

        /// 权限限制指向原站；请求失败保留原目标的重试入口。
        private func errorState(_ message: String) -> some View {
            let requiresVerification = vm.browserVerificationURL != nil
            return VStack(spacing: 16) {
                Image(systemName: requiresVerification ? "lock.shield" : "exclamationmark.triangle")
                    .font(.system(size: 34, weight: .regular))
                    .foregroundStyle(NeiroTheme.textSecondary)
                Text(vm.errorTitle)
                    .font(.headline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                Text(requiresVerification
                     ? String(format: NeiroLocalization.string("请完成 %@ 的网页验证后重试。"),
                              ExternalSourceID.displayName(for: vm.selectedProviderID))
                     : message)
                    .font(.footnote)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 280)
                if let verificationURL = vm.browserVerificationURL {
                    Button("打开验证") {
                        pendingVerificationRetryURL = nil
                        verificationPage = VerificationPage(url: verificationURL)
                    }
                    .buttonStyle(NeiroTextActionStyle())
                    .accessibilityHint("在站内浏览页完成 (ExternalSourceID.displayName(for: vm.selectedProviderID)) 验证后，重试原请求")
                } else if let sourcePageURL = vm.errorSourcePageURL {
                    Link("在源站查看", destination: sourcePageURL)
                        .buttonStyle(NeiroTextActionStyle())
                        .accessibilityHint("打开此内容的原始网页")
                } else {
                    Button("重试") {
                        performNavigation { await vm.retry() }
                    }
                    .buttonStyle(NeiroTextActionStyle())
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
            .font(.caption.monospacedDigit())
            .foregroundStyle(NeiroTheme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var formattedDate: String {
        if Self.formatter.timeZone != timeZone { Self.formatter.timeZone = timeZone }
        return Self.formatter.string(from: date)
    }
}

/// 约束外源当前目录颜色，跟随当前主题色。
enum ExternalDirectoryBreadcrumbStyle {
    @MainActor static var currentFill: Color { NeiroTheme.accentCrimson }
}

struct ExternalDirectoryBreadcrumb: View {
    let path: [String]
    let onSelect: (String) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    Button {
                        guard !path.isEmpty else { return }
                        onSelect("")
                    } label: {
                        Label("ROOT", systemImage: "folder")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .fixedSize()
                            .padding(.horizontal, 9)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("来源根目录")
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
                            Text(AListPaths.lastComponent(directory))
                                .lineLimit(1)
                                .font(.caption.weight(isCurrent ? .semibold : .medium))
                                .foregroundStyle(isCurrent ? .white : NeiroTheme.textSecondary)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .background(isCurrent ? ExternalDirectoryBreadcrumbStyle.currentFill : .clear,
                                            in: RoundedRectangle(cornerRadius: 7))
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(isCurrent ? "当前目录" : "上级目录")
                        .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
                        .id(index + 1)
                    }
                }
            }
            .onAppear { proxy.scrollTo(path.count, anchor: .trailing) }
            .onChange(of: path) { _, path in
                proxy.scrollTo(path.count, anchor: .trailing)
            }
        }
    }
}
