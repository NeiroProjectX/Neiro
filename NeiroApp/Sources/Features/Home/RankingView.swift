import SwiftUI

/// 按日期展示官方音声榜，支持本地周期筛选与保留缓存的刷新。
/// 作品详情由本地选择驱动；登录请求等待榜单关闭后再交给父页面，避免导航竞争。
struct RankingView: View {
    let rankingService: RankingService
    let api: AsmrAPI
    let density: CardDensity
    var isSheetPresentation: Bool = false
    /// 榜单因登录请求关闭后调用的导航入口。
    let onLogin: () -> Void

    @Environment(BlocklistStore.self) private var blocklist
    @Environment(AuthSession.self) private var auth
    @Environment(UserLibraryService.self) private var library
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(\.dismiss) private var dismiss
    @AppStorage(InteractionPreferencesKeys.workCardLayoutMode) private var storedLayoutModeRaw = WorkCardLayoutMode.grid.rawValue

    private var effectiveLayoutMode: WorkCardLayoutMode {
        WorkCardLayoutMode(rawValue: storedLayoutModeRaw) ?? .grid
    }

    @State private var selectedWork: Work?
    @State private var scrollTracker = NeiroScrollOffsetTracker()

    /// 标记登录触发的关闭，避免普通返回或进入详情时误跳转登录。
    @State private var pendingLoginNavigation = false

    var body: some View {
        applyHeader(to: pagedScroll)
            .task { await rankingService.loadFirst() }
            .navigationDestination(item: $selectedWork) { work in
                WorkDetailView(work: work, api: api)
            }
            .onDisappear {
                if pendingLoginNavigation {
                    pendingLoginNavigation = false
                    onLogin()
                }
            }
    }

    @ViewBuilder
    private var pagedScroll: some View {
        let scroll = PagedScrollView(
            page: rankingService.selectedTerm,
            showsQuickScrollButtons: true,
            topOverscrollPolicy: .bounded(maxDistance: 52),
            scrollTracker: scrollTracker
        ) {
            VStack(spacing: 0) {
                if !isSheetPresentation {
                    Color.clear.frame(height: TransparentHeaderStyle.secondary.contentHeight + 12)
                } else {
                    Color.clear.frame(height: 6)
                }
                termSelector
                    .modifier(NeiroScrollFadeOutModifier(
                        tracker: scrollTracker,
                        fadeStart: isSheetPresentation ? 0 : 4,
                        fadeEnd: isSheetPresentation ? 12 : 18
                    ))
                refreshBanner
                contentSection
            }
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)

        // 弹窗容器内不能挂载 UIRefreshControl（否则会拦截顶部下滑，卡住半屏/整屏手势收起），入场时已自动刷新。
        if isSheetPresentation {
            scroll
        } else {
            scroll.neiroRefreshable { await rankingService.refresh() }
        }
    }

    @ViewBuilder
    private func applyHeader(to content: some View) -> some View {
        if isSheetPresentation {
            content
                .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
                .neiroSheetHeader(
                    title: NeiroLocalization.string("官方排名记录"),
                    trailing: {
                        EmptyView()
                    },
                    subbar: {
                        NeiroDockedTransitionHost(tracker: scrollTracker, dockStart: 4, dockEnd: 16) {
                            termSelector
                        }
                    }
                )
        } else {
            content
                .transparentHeader(
                    .secondary,
                    NeiroLocalization.string("官方排名记录"),
                    onBack: { dismiss() },
                    trailing: {
                        EmptyView()
                    },
                    subbar: {
                        NeiroDockedTransitionHost(tracker: scrollTracker, dockStart: 8, dockEnd: 24) {
                            termSelector
                        }
                    }
                )
                .background(Color.clear)
        }
    }

    private var termSelector: some View {
        HStack(spacing: 8) {
            ForEach(RankingService.Term.allCases) { term in
                Button {
                    rankingService.selectTerm(term)
                } label: {
                    Text(term.label)
                        .neiroSelection(isSelected: rankingService.selectedTerm == term)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(term.label))
                .accessibilityAddTraits(rankingService.selectedTerm == term ? .isSelected : [])
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }


    @ViewBuilder
    private var refreshBanner: some View {
        if let banner = rankingService.refreshError {
            HStack(spacing: 8) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.caption)
                Text(banner)
                    .font(.caption)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button("重试") { Task { await rankingService.refresh() } }
                    .buttonStyle(NeiroTextActionStyle())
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
    }


    @ViewBuilder
    private var contentSection: some View {
        let isRankingLoading: Bool = switch rankingService.state {
        case .idle, .loading, .refreshing: rankingService.pool == nil
        case .error, .empty, .loaded: false
        }
        NeiroSkeletonCrossfade(isLoading: isRankingLoading) {
            WorkGridSkeleton()
                .padding(.horizontal, 16)
                .frame(minHeight: 260, alignment: .top)
        } content: {
            switch rankingService.state {
            case .idle, .loading, .refreshing:
                if rankingService.pool != nil {
                    filterableGrid
                        .opacity(rankingService.state == .loading || rankingService.state == .refreshing ? 0.55 : 1.0)
                } else {
                    EmptyView()
                }
            case .error(let msg):
                EmptyStateView(title: "加载失败",
                               systemImage: "wifi.exclamationmark",
                               message: LocalizedStringKey(msg),
                               actionTitle: "重试",
                               action: { Task { await rankingService.loadFirst() } })
                    .frame(minHeight: 260)
            case .empty:
                EmptyStateView(title: "暂无榜单",
                               systemImage: "chart.bar.xaxis",
                               message: "稍后再来看看")
                    .frame(minHeight: 260)
            case .loaded:
                filterableGrid
            }
        }
    }


    /// 有缓存但当前周期无匹配时显示筛选空态，与整池为空或请求失败区分。
    @ViewBuilder
    private var filterableGrid: some View {
        if rankingService.isFilteredEmpty {
            EmptyStateView(title: "当前榜单暂无数据",
                           systemImage: "line.3.horizontal.decrease.circle",
                           message: "换个周期看看")
                .frame(minHeight: 260)
        } else {
            rankingSections
        }
    }


    /// 按官方排名日期分组，保持服务提供的组内顺序。
    private var rankingGroups: [RankDateGroup] {
        guard let pool = rankingService.pool else { return [] }
        return pool.groupedLeaderboard(for: rankingService.selectedTerm.rankingTerm,
                                       category: RankingCategory.voice)
    }

    @ViewBuilder
    private var rankingSections: some View {
        let groups = rankingGroups
        VStack(spacing: 16) {
            ForEach(groups, id: \.rankDate) { group in
                sectionHeader(group)
                let unblockedCount = group.entries.filter { !blocklist.isBlocked($0.work) }.count
                let hiddenCount = group.entries.count - unblockedCount
                let entries = blocklist.temporarilyRevealsBlocked
                    ? group.entries
                    : group.entries.filter { !blocklist.isBlocked($0.work) }
                BlockedWorksNotice(hiddenCount: hiddenCount, allHidden: unblockedCount == 0)
                    .padding(.horizontal, 14)
                if effectiveLayoutMode == .list {
                    LazyVStack(spacing: 16) {
                        ForEach(entries, id: \.work.id) { entry in
                            rankingWorkCard(entry, layoutMode: .list)
                        }
                    }
                    .padding(.horizontal, 14)
                } else {
                    DualColumnLazyMasonry(
                        items: entries,
                        id: \.work.id,
                        columns: 2,
                        spacing: 12,
                        estimatedHeightWeight: { entry in
                            DualColumnLazyMasonry<Work, Int, EmptyView>.estimatedWorkCardWeight(
                                for: entry.work,
                                density: density
                            )
                        }
                    ) { entry in
                        rankingWorkCard(entry, layoutMode: .grid)
                    }
                    .padding(.horizontal, 14)
                }
            }
        }
    }

    private func rankingWorkCard(_ entry: LeaderboardEntry, layoutMode: WorkCardLayoutMode) -> some View {
        WorkCard(
            work: entry.work,
            coverURL: rankingService.coverURLs[entry.work.id],
            density: density,
            layoutMode: layoutMode,
            onTap: { selectedWork = entry.work },
            onContextAction: handleContextAction,
            favouriteLabel: favouriteLabel,
            artworkBottomLeading: AnyView(rankBadge(entry.rank)),
            appliesBlocklistBadge: true
        )
        .frame(maxWidth: .infinity, alignment: .top)
    }

    /// 显示排名记录日期，与作品发售日期区分。
    private func sectionHeader(_ group: RankDateGroup) -> some View {
        HStack(spacing: 6) {
            Text(group.rankDate)
                .font(.headline.weight(.bold).monospacedDigit())
                .foregroundStyle(NeiroTheme.textPrimary)
            Text("· \(group.entries.count) 个作品")
                .font(.footnote)
                .foregroundStyle(NeiroTheme.textSecondary)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 16)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("排名记录日期 \(group.rankDate)，\(group.entries.count) 个作品")
    }


    private var contextRouter: WorkContextActionRouter {
        // 等关闭完成再通知父页面，避免并发导航操作。
        WorkContextActionRouter(
            auth: auth,
            library: library,
            floatingPanel: floatingPanel,
            onLogin: {
                pendingLoginNavigation = true
                dismiss()
            }
        )
    }

    /// 从收藏服务读取菜单状态；未登录时仍可点击，以进入登录流程。
    private func favouriteLabel(_ work: Work) -> (title: String, image: String, disabled: Bool) {
        let disabled = contextRouter.favouriteInProgress(for: work.id)
            || auth.isVerifyingCloudSession
        return (contextRouter.favouriteTitle(for: work.id),
                contextRouter.favouriteImage(for: work.id),
                disabled)
    }

    private func handleContextAction(_ work: Work, _ action: WorkContextAction) {
        contextRouter.handle(work, action)
    }


    /// 以奖牌颜色和 VoiceOver 文案共同表达名次，避免只依赖颜色。
    private func rankBadge(_ rank: Int) -> some View {
        let visual = badgeVisual(for: rank)
        return Circle()
            .fill(visual.color)
            .frame(width: 26, height: 26)
            .overlay(
                Text("\(rank)")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(NeiroTheme.mediaPrimary)
            )
            .overlay(Circle().stroke(NeiroTheme.hairline, lineWidth: 0.5))
            .padding(6)
            .accessibilityElement()
            .accessibilityLabel(visual.label)
            .accessibilityAddTraits(.isStaticText)
    }

    private func badgeVisual(for rank: Int) -> (color: Color, label: String) {
        switch rank {
        case 1:
            return (Self.goldColor, "第1名，金牌")
        case 2:
            return (Self.silverColor, "第2名，银牌")
        case 3:
            return (Self.bronzeColor, "第3名，铜牌")
        default:
            return (NeiroTheme.mediaScrim, "第\(rank)名")
        }
    }

    /// 加深奖牌底色，使白色排名文字在不同封面上保持可辨识。
    private static let goldColor = Color(red: 0.58, green: 0.42, blue: 0.05)
    private static let silverColor = Color(red: 0.42, green: 0.44, blue: 0.50)
    private static let bronzeColor = Color(red: 0.68, green: 0.38, blue: 0.24)
}

/// 大屏弹窗宿主：为官方排名记录提供独立导航栈、主题强调色、迷你播放器避让与浮层确认支持。
struct RankingSheetHost: View {
    let rankingService: RankingService
    let api: AsmrAPI
    let density: CardDensity
    let onLogin: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var sheetFloatingPanel = FloatingPanelCoordinator()

    var body: some View {
        NavigationStack {
            RankingView(
                rankingService: rankingService,
                api: api,
                density: density,
                isSheetPresentation: true,
                onLogin: onLogin
            )
        }
        .tint(NeiroTheme.accentText)
        .modalMiniPlayer()
        .overlay { FloatingPanelHost() }
        .environment(sheetFloatingPanel)
        .environment(\.transparentHeaderContext, .sheet)
        .neiroSheetSurface()
        .presentationDragIndicator(.visible)
        .onReceive(NotificationCenter.default.publisher(for: .searchRJCode)) { _ in
            dismiss()
        }
    }
}


#if DEBUG
private struct RankingViewPreview: View {
    private let api: AsmrAPI
    private let auth: AuthSession
    private let library: UserLibraryService
    private let floatingPanel: FloatingPanelCoordinator
    private let svc: RankingService
    private let blocklist: BlocklistStore
    private let previewDefaults: UserDefaults

    init() {
        guard let defaults = UserDefaults(suiteName: "com.neiro.preview.ranking") else {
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
        self.floatingPanel = FloatingPanelCoordinator()
        // mock fetchRanking 返回空池，预览展示空态（不触发真实网络）。
        self.svc = RankingService(api: api, fetchRanking: { _, _, _ in
            PopularRankingResponse(works: [],
                                    pagination: Pagination(currentPage: 1, pageSize: 100, totalCount: 0))
        })
    }

    var body: some View {
        NavigationStack {
            RankingView(rankingService: svc, api: api, density: .detail, onLogin: {})
                .environment(auth)
                .environment(library)
                .environment(floatingPanel)
                .environment(blocklist)
                .defaultAppStorage(previewDefaults)
        }
    }
}

#Preview {
    RankingViewPreview()
}
#endif
