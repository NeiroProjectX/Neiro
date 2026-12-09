import SwiftUI

/// 展示宿主提供的相关作品与分页状态，通过回调处理业务操作。
/// 宿主保持分页真值；页大小变化与翻页回调互斥，避免反馈循环。
/// 注入详情目标时在弹窗内导航，不再触发作品点击回调。
/// 弹窗拥有本地悬浮层与登录入口，避免操作面板被独立窗口层级遮挡。
struct RelatedWorksListView: View {


    /// 独立展示状态（与服务无关，由宿主驱动）。
    enum DisplayState: Equatable {
        case idle
        case loading
        case loaded
        case error(String)
    }


    enum PaginationMode {
        case standard(
            page: Int,
            totalPages: Int,
            pageSize: Int,
            onPageChange: (Int) -> Void,
            onPageSizeChange: (Int) -> Void
        )
    }


    enum FilterConfiguration {
        case none
        case server(
            totalCount: Int,
            order: WorkOrder,
            sort: WorkSort,
            subtitle: Bool,
            onApply: (WorkOrder, WorkSort, Bool) -> Void
        )
        case local(totalCount: Int)
    }

    private struct FilterSnapshot: Equatable {
        let order: WorkOrder
        let sort: WorkSort
        let subtitle: Bool
    }


    let title: String
    let works: [Work]
    let coverURLs: [Int: URL]
    let displayState: DisplayState
    let pagination: PaginationMode
    var filterConfiguration: FilterConfiguration = .none
    var onRetry: (() -> Void)? = nil
    var onTapWork: ((Work) -> Void)? = nil
    /// 提供详情目标时在弹窗内导航，并跳过 onTapWork，避免重复触发。
    var destination: ((Work) -> AnyView)? = nil
    /// 长按回调携带弹窗本地协调器与登录绑定，确保操作面板和登录页在可见窗口内呈现。
    var onContextAction: ((Work, WorkContextAction, FloatingPanelCoordinator, Binding<Bool>) -> Void)? = nil
    var favouriteLabel: ((Work) -> (title: String, image: String, disabled: Bool))? = nil
    // 空状态与错误标题要用 LocalizedStringKey 才会查表，String 会原样显示中文。
    var emptyTitle: LocalizedStringKey = "暂无作品"
    var errorTitle: LocalizedStringKey = "加载失败"
    var voiceActorSources: [Va] = []
    var selectedSourceID: String? = nil
    var onSourceChange: ((String) -> Void)? = nil


    /// 分页控件的可写本地状态，用户操作通过回调通知宿主，不直接修改宿主值。
    @State private var localPage: Int = 1
    @State private var localPageSize: Int = 20

    /// 排序与字幕筛选条的本地绑定状态。
    @State private var localOrder: WorkOrder = .release
    @State private var localSort: WorkSort = .desc
    @State private var localSubtitle: Bool = false
    @State private var localFilterActive: Bool = false
    @State private var localRandomSeed: UInt64 = 1

    /// 弹窗覆盖根悬浮层，因此在本地提供协调器与宿主。
    @State private var localFloatingPanel = FloatingPanelCoordinator()

    @State private var showLogin = false

    @State private var selectedWork: Work? = nil
    @State private var scrollTracker = NeiroScrollOffsetTracker()
    @Environment(BlocklistStore.self) private var blocklist: BlocklistStore?


    init(
        title: String,
        works: [Work],
        coverURLs: [Int: URL],
        displayState: DisplayState,
        pagination: PaginationMode,
        filterConfiguration: FilterConfiguration = .none,
        onRetry: (() -> Void)? = nil,
        onTapWork: ((Work) -> Void)? = nil,
        destination: ((Work) -> AnyView)? = nil,
        onContextAction: ((Work, WorkContextAction, FloatingPanelCoordinator, Binding<Bool>) -> Void)? = nil,
        favouriteLabel: ((Work) -> (title: String, image: String, disabled: Bool))? = nil,
        emptyTitle: LocalizedStringKey = "暂无作品",
        errorTitle: LocalizedStringKey = "加载失败",
        voiceActorSources: [Va] = [],
        selectedSourceID: String? = nil,
        onSourceChange: ((String) -> Void)? = nil
    ) {
        self.title = title
        self.works = works
        self.coverURLs = coverURLs
        self.displayState = displayState
        self.pagination = pagination
        self.filterConfiguration = filterConfiguration
        self.onRetry = onRetry
        self.onTapWork = onTapWork
        self.destination = destination
        self.onContextAction = onContextAction
        self.favouriteLabel = favouriteLabel
        self.emptyTitle = emptyTitle
        self.errorTitle = errorTitle
        self.voiceActorSources = voiceActorSources
        self.selectedSourceID = selectedSourceID
        self.onSourceChange = onSourceChange
        // 用入参只读值播种本地 binding，避免首帧 page=1 或默认筛选闪烁。
        switch pagination {
        case .standard(let page, _, let pageSize, _, _):
            _localPage = State(initialValue: max(1, page))
            _localPageSize = State(initialValue: max(1, pageSize))
        }
        switch filterConfiguration {
        case .server(_, let order, let sort, let subtitle, _):
            _localOrder = State(initialValue: order)
            _localSort = State(initialValue: sort)
            _localSubtitle = State(initialValue: subtitle)
        case .none, .local:
            _localOrder = State(initialValue: .release)
            _localSort = State(initialValue: .desc)
            _localSubtitle = State(initialValue: false)
        }
    }


    /// 宿主已提交的分页值，用于请求成功、失败或取消后的绑定同步。
    private var incomingPage: Int {
        switch pagination {
        case .standard(let page, _, _, _, _): return page
        }
    }

    private var incomingPageSize: Int {
        switch pagination {
        case .standard(_, _, let pageSize, _, _): return pageSize
        }
    }

    private var incomingServerFilter: FilterSnapshot? {
        switch filterConfiguration {
        case .server(_, let order, let sort, let subtitle, _):
            return FilterSnapshot(order: order, sort: sort, subtitle: subtitle)
        case .none, .local:
            return nil
        }
    }

    private var isLoadingState: Bool {
        displayState == .idle || displayState == .loading
    }

    /// 本地筛选激活时按所选字段与字幕条件过滤排序；其余场景保持服务端顺序。
    private var displayedWorks: [Work] {
        guard case .local = filterConfiguration, localFilterActive else {
            return works
        }
        let filtered = localSubtitle ? works.filter { $0.hasSubtitle == true } : works
        let indexed = Array(filtered.enumerated())
        let ascending = localSort == .asc
        let seed = localRandomSeed

        let sorted = indexed.sorted { lhs, rhs in
            let a = lhs.element
            let b = rhs.element
            switch localOrder {
            case .id:
                if a.id != b.id { return ascending ? a.id < b.id : a.id > b.id }
            case .random:
                let ha = Self.seededHash(workID: a.id, seed: seed)
                let hb = Self.seededHash(workID: b.id, seed: seed)
                if ha != hb { return ha < hb }
            case .rating, .rateAverage2dp:
                let ra = a.rateAverage2dp ?? -1
                let rb = b.rateAverage2dp ?? -1
                if ra != rb { return ascending ? ra < rb : ra > rb }
            case .userRating:
                let ua = a.userRating ?? -1
                let ub = b.userRating ?? -1
                if ua != ub { return ascending ? ua < ub : ua > ub }
            case .dlCount:
                let da = a.dlCount ?? -1
                let db = b.dlCount ?? -1
                if da != db { return ascending ? da < db : da > db }
            case .price:
                let pa = a.price ?? -1
                let pb = b.price ?? -1
                if pa != pb { return ascending ? pa < pb : pa > pb }
            case .reviewCount:
                let ca = a.reviewCount ?? -1
                let cb = b.reviewCount ?? -1
                if ca != cb { return ascending ? ca < cb : ca > cb }
            case .nsfw:
                let na = Self.ageRank(of: a)
                let nb = Self.ageRank(of: b)
                if na != nb { return ascending ? na < nb : na > nb }
            case .release:
                let ra = a.release ?? ""
                let rb = b.release ?? ""
                if ra != rb { return ascending ? ra < rb : ra > rb }
            case .createdAt:
                let ca = a.updatedAt ?? a.release ?? ""
                let cb = b.updatedAt ?? b.release ?? ""
                if ca != cb { return ascending ? ca < cb : ca > cb }
                if a.id != b.id { return ascending ? a.id < b.id : a.id > b.id }
            }
            return lhs.offset < rhs.offset
        }
        return sorted.map(\.element)
    }

    private static func ageRank(of work: Work) -> Int {
        let lower = (work.age ?? "").lowercased()
        if lower.contains("adult") || lower.contains("r18") { return 2 }
        if lower.contains("r15") { return 1 }
        return 0
    }

    private static func seededHash(workID: Int, seed: UInt64) -> UInt64 {
        var x = UInt64(bitPattern: Int64(workID)) &+ (seed &* 0x9E37_79B9_7F4A_7C15)
        x = (x ^ (x >> 30)) &* 0xBF58_476D_1CE4_E5B9
        x = (x ^ (x >> 27)) &* 0x94D0_49BB_1331_11EB
        return x ^ (x >> 31)
    }

    /// 适配卡片回调时捕获本地协调器与登录绑定，避免捕获整个视图。
    private var contextActionAdapter: ((Work, WorkContextAction) -> Void)? {
        guard let cb = onContextAction else { return nil }
        let panel = localFloatingPanel
        let loginBinding = Binding(
            get: { showLogin },
            set: { showLogin = $0 }
        )
        return { work, action in cb(work, action, panel, loginBinding) }
    }


    var body: some View {
        NavigationStack {
            PagedScrollView(
                page: "\(selectedSourceID ?? "")-\(localPage)-\(localPageSize)",
                showsQuickScrollButtons: true,
                topOverscrollPolicy: .bounded(maxDistance: 28),
                scrollTracker: scrollTracker
            ) {
                VStack(spacing: 0) {
                    voiceActorSourcePicker
                        .modifier(NeiroScrollFadeOutModifier(tracker: scrollTracker, fadeStart: 4, fadeEnd: 20))
                    filterBar
                    contentView
                    paginationFooter
                }
                .miniPlayerContentPadding()
            }
            .scrollIndicators(.hidden)
            .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
            .neiroSheetHeader(title: title, onClose: nil) {
                if !displayedWorks.isEmpty, voiceActorSources.count > 1 || hasFilterConfiguration {
                    let hasSources = voiceActorSources.count > 1
                    NeiroDockedTransitionHost(
                        tracker: scrollTracker,
                        dockStart: hasSources ? 28 : 4,
                        dockEnd: hasSources ? 48 : 16
                    ) {
                        stickyControlsBar
                    }
                }
            }
            .navigationDestination(item: $selectedWork) { work in
                if let destination = destination {
                    destination(work)
                } else {
                    EmptyView()
                }
            }
        }
        .modalMiniPlayer()
        .overlay { FloatingPanelHost() }
        .environment(\.transparentHeaderContext, .sheet)
        // 在 overlay 之后注入本地协调器，使悬浮宿主与弹窗子视图共享同一环境。
        .environment(localFloatingPanel)
        .neiroSheetSurface()
        .presentationDragIndicator(.visible)
        .sheet(isPresented: $showLogin) {
            LoginView()
        }
        .task { syncFromIncoming() }
        .onChange(of: selectedSourceID) { _, _ in syncFromIncoming() }
        .onChange(of: displayState) { _, state in
            if state != .loading { syncFromIncoming() }
        }
        .onChange(of: incomingPage) { _, newPage in
            if localPage != newPage { localPage = newPage }
        }
        .onChange(of: incomingPageSize) { _, newPageSize in
            if localPageSize != newPageSize { localPageSize = newPageSize }
        }
        .onChange(of: incomingServerFilter) { _, newFilter in
            guard let f = newFilter else { return }
            if localOrder != f.order { localOrder = f.order }
            if localSort != f.sort { localSort = f.sort }
            if localSubtitle != f.subtitle { localSubtitle = f.subtitle }
        }
    }


    private var hasFilterConfiguration: Bool {
        if case .none = filterConfiguration { return false }
        return true
    }

    private var selectedVoiceActorName: String {
        voiceActorSources.first(where: { $0.id == selectedSourceID })?.name
            ?? voiceActorSources.first?.name
            ?? ""
    }

    @ViewBuilder
    private var stickyControlsBar: some View {
        if !displayedWorks.isEmpty {
            HStack(spacing: 8) {
                if voiceActorSources.count > 1 {
                    NeiroCompactMenu(minHitWidth: 0, minHitHeight: 28) {
                        ForEach(voiceActorSources, id: \.id) { source in
                            let selected = source.id == selectedSourceID
                            NeiroMenuButton(LocalizedStringKey(source.name), isSelected: selected) {
                                guard !selected else { return }
                                onSourceChange?(source.id)
                            }
                            if source.id != voiceActorSources.last?.id {
                                Divider().padding(.horizontal, 14)
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(selectedVoiceActorName)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                        }
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(NeiroTheme.accentCrimson,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .frame(minHeight: 28)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .layoutPriority(1)
                    .disabled(isLoadingState)
                }

                filterBarContent(showsCounts: false)
            }
            .padding(.horizontal, 16)
            .padding(.top, -4)
            .padding(.bottom, 4)
        }
    }

    @ViewBuilder
    private var filterBar: some View {
        let hasSources = voiceActorSources.count > 1
        filterBarContent(
            showsCounts: true,
            fadeTracker: scrollTracker,
            fadeStart: hasSources ? 26 : 2,
            fadeEnd: hasSources ? 46 : 14
        )
    }

    @ViewBuilder
    private func filterBarContent(
        showsCounts: Bool,
        fadeTracker: NeiroScrollOffsetTracker? = nil,
        fadeStart: CGFloat = 0,
        fadeEnd: CGFloat = 1
    ) -> some View {
        let items = displayedWorks
        let unblockedCount = (blocklist?.filter(items) ?? items).count
        let hiddenCount = items.count - unblockedCount
        switch filterConfiguration {
        case .none:
            EmptyView()
        case .server(let totalCount, _, _, _, let onApply):
            WorksFilterBar(
                order: $localOrder,
                sort: $localSort,
                subtitle: $localSubtitle,
                totalCount: totalCount,
                hiddenCount: hiddenCount,
                allHidden: unblockedCount == 0,
                showsCounts: showsCounts,
                fadeTracker: fadeTracker,
                fadeStart: fadeStart,
                fadeEnd: fadeEnd,
                onApply: {
                    onApply(localOrder, localSort, localSubtitle)
                }
            )
            .disabled(isLoadingState)
        case .local(let totalCount):
            WorksFilterBar(
                order: $localOrder,
                sort: $localSort,
                subtitle: $localSubtitle,
                totalCount: (localFilterActive && localSubtitle) ? displayedWorks.count : totalCount,
                hiddenCount: hiddenCount,
                allHidden: unblockedCount == 0,
                showsCounts: showsCounts,
                fadeTracker: fadeTracker,
                fadeStart: fadeStart,
                fadeEnd: fadeEnd,
                onApply: {
                    if localOrder == .random {
                        localRandomSeed &+= 1
                    }
                    localFilterActive = true
                }
            )
        }
    }


    @ViewBuilder
    private var contentView: some View {
        let items = displayedWorks
        switch displayState {
        case .idle, .loading:
            WorkGridSkeleton()
                .padding(.horizontal, 16)
                .frame(minHeight: 260, alignment: .top)
        case .error(let msg):
            if items.isEmpty {
                EmptyStateView(
                    title: errorTitle,
                    systemImage: "wifi.exclamationmark",
                    message: LocalizedStringKey(msg),
                    actionTitle: onRetry != nil ? "重试" : nil,
                    action: onRetry
                )
                .frame(minHeight: 260)
            } else {
                worksContent(items: items, errorBanner: msg)
            }
        case .loaded:
            if items.isEmpty {
                EmptyStateView(title: emptyTitle, systemImage: "sparkles")
                    .frame(minHeight: 260)
            } else {
                worksContent(items: items, errorBanner: nil)
            }
        }
    }

    /// 展示作品瀑布流与分页控件，错误提示叠加在已有列表上方。
    @ViewBuilder
    private func worksContent(items: [Work], errorBanner: String?) -> some View {
        let adapter = contextActionAdapter
        VStack(spacing: 0) {
            if let banner = errorBanner {
                errorBannerView(banner)
            }
            MasonryWorkGrid(
                works: items,
                coverURLs: coverURLs,
                density: .detail,
                onTapWork: { work in
                    if destination != nil {
                        selectedWork = work
                    } else {
                        onTapWork?(work)
                    }
                },
                onContextAction: adapter,
                favouriteLabel: favouriteLabel,
                showsBlockedNotice: false
            )
            .padding(.horizontal, 14)

        }
    }

    private var voiceActorSourcePicker: some View {
        Group {
            if voiceActorSources.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(voiceActorSources, id: \.id) { source in
                            Button { onSourceChange?(source.id) } label: {
                                Text(source.name)
                                    .font(.footnote.weight(.semibold))
                                    .lineLimit(1)
                                    .foregroundStyle(source.id == selectedSourceID ? Color.white : NeiroTheme.textSecondary)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 5)
                                    .background(source.id == selectedSourceID ? NeiroTheme.accentCrimson : NeiroTheme.controlFill,
                                                in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))
                                    .frame(minHeight: 34)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(source.id == selectedSourceID ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .disabled(isLoadingState)
                .padding(.top, 2)
                .padding(.bottom, 2)
            }
        }
    }


    @ViewBuilder
    private var paginationFooter: some View {
        Group {
            switch pagination {
            case .standard(let page, let totalPages, let pageSize, let onPageChange, let onPageSizeChange):
                // 分页控件写入本地绑定，再与宿主只读值比较触发回调；闭包读取最新状态而非旧快照。
                NumericPaginationBar(
                    page: $localPage,
                    totalPages: totalPages,
                    pageSize: $localPageSize,
                    onApply: {
                        let p = localPage
                        let ps = localPageSize
                        if ps != pageSize {
                            onPageSizeChange(ps)
                        } else if p != page {
                            onPageChange(p)
                        }
                    }
                )
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .disabled(isLoadingState)
            }
        }
    }


    private func errorBannerView(_ msg: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.exclamationmark")
                .font(.subheadline)
            Text(msg)
                .font(.caption)
                .lineLimit(2)
            Spacer(minLength: 4)
            if onRetry != nil {
                Button("重试") { onRetry?() }
                    .buttonStyle(NeiroTextActionStyle())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(NeiroTheme.controlFill)
        )
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }


    /// 来源切换或请求结束后，恢复宿主已提交的页码、页大小与服务端筛选状态。
    private func syncFromIncoming() {
        let p = incomingPage
        let ps = incomingPageSize
        if localPage != p { localPage = p }
        if localPageSize != ps { localPageSize = ps }
        if let f = incomingServerFilter {
            if localOrder != f.order { localOrder = f.order }
            if localSort != f.sort { localSort = f.sort }
            if localSubtitle != f.subtitle { localSubtitle = f.subtitle }
        }
    }
}
