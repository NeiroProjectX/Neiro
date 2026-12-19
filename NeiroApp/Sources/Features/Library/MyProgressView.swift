import SwiftUI

/// 按评价进度筛选并分页展示作品，由 `UserReviewService` 驱动。
/// 评价进度独立于本地秒级续播位置；切换筛选时重置页码。
struct MyProgressView: View {
    @Environment(UserReviewService.self) private var review
    @Environment(AuthSession.self) private var auth
    @Environment(\.asmrAPI) private var api
    @Environment(\.dismiss) private var dismiss
    @Environment(UserLibraryService.self) private var library
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @State private var showLogin = false

    @State private var filter: ReviewProgress = .marked
    @State private var order: ReviewOrder = .markedAt
    @State private var sort: WorkSort = .desc
    @State private var page: Int = 1
    @State private var pageSize: Int = 20
    @State private var paginationContext = PaginationContext()
    @State private var selectedWork: Work?
    @State private var isManaging = false
    @State private var selection = ProgressManagementSelection()
    @State private var isSelectingAll = false
    @State private var isSubmittingBatch = false
    @State private var managementTask: Task<Void, Never>?
    @State private var managementGeneration = 0
    @State private var managementError: String?
    @State private var showSelectionMenu = false
    @State private var showProgressMenu = false
    @State private var batchFailures: [Int: String] = [:]
    @State private var scrollTracker = NeiroScrollOffsetTracker()

    private let filters: [ReviewProgress] = ReviewProgress.allCases

    var body: some View {
        PagedScrollView(
            page: [page, pageSize],
            showsQuickScrollButtons: true,
            topOverscrollPolicy: .bounded(maxDistance: 52),
            scrollTracker: scrollTracker
        ) {
            VStack(spacing: 0) {
                Color.clear.frame(height: (TransparentHeaderStyle.secondary.slotHeight
                                           + TransparentHeaderStyle.secondary.contentHeight) / 2)
                if !auth.isCloudAuthenticated {
                    notAuthenticatedView
                } else {
                    filterBar
                        .modifier(NeiroScrollFadeOutModifier(tracker: scrollTracker, fadeStart: 6, fadeEnd: 26))
                    sortBar
                        .modifier(NeiroScrollFadeOutModifier(tracker: scrollTracker, fadeStart: 30, fadeEnd: 50))
                    if isManaging { managementBar }
                    Color.clear.frame(height: 10)
                    contentList
                }
            }
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .transparentHeader(.secondary, NeiroLocalization.string("我的进度"), onBack: { dismiss() }) {
            if auth.isCloudAuthenticated {
                TransparentHeaderManageButton(isManaging: isManaging) {
                    isManaging.toggle()
                    if !isManaging { resetManagement() }
                }
                .disabled(managementBusy)
            }
        } subbar: {
            if auth.isCloudAuthenticated {
                NeiroDockedTransitionHost(
                    tracker: scrollTracker,
                    dockStart: 28,
                    dockEnd: 46
                ) {
                    stickyCompactBar
                }
            }
        }
        .background(NeiroTheme.background)
        .navigationDestination(item: $selectedWork) { work in
            if let api { WorkDetailView(work: work, api: api) }
        }
        .task(id: taskKey) {
            guard !Task.isCancelled else { return }
            let key = taskKey
            page = paginationContext.page(for: key, retaining: page)
            await review.ensureSynced()
            guard !Task.isCancelled, taskKey == key, auth.isCloudAuthenticated else { return }
            guard review.myListState != .loaded || review.myListStale
                    || review.myFilter != filter || review.myPage != page
                    || review.myPageSize != pageSize || review.myOrder != order || review.mySort != sort else { return }
            await review.loadMyProgress(filter: filter, page: page, pageSize: pageSize, order: order, sort: sort)
        }
        .onChange(of: review.myListStale) { _, stale in
            guard stale, !review.isBatchUpdating, !isSubmittingBatch, auth.isCloudAuthenticated else { return }
            Task { await review.loadMyProgress(filter: filter, page: page, pageSize: pageSize, order: order, sort: sort) }
        }
        .onChange(of: review.myTotalPages) { _, newTotal in
            guard !review.isBatchUpdating else { return }
            let clamped = max(1, newTotal)
            if page > newTotal, page != clamped {
                page = clamped
                Task { await review.loadMyProgress(filter: filter, page: clamped, pageSize: pageSize, order: order, sort: sort) }
            }
        }
        .onChange(of: isSubmittingBatch) { _, updating in
            guard !updating, review.myListStale, auth.isCloudAuthenticated else { return }
            page = min(page, max(1, review.myTotalPages))
            Task { await review.loadMyProgress(filter: filter, page: page, pageSize: pageSize, order: order, sort: sort) }
        }
        .onChange(of: auth.effectiveCloudSessionRevision) { _, _ in
            resetManagement()
            isManaging = false
        }
        .onChange(of: auth.isCloudAuthenticated) { _, ready in
            if !ready { resetManagement(); isManaging = false }
        }
        .onChange(of: selection.ids) { _, ids in
            managementError = nil
            batchFailures = batchFailures.filter { ids.contains($0.key) }
        }
        .onDisappear { managementTask?.cancel() }
        .sheet(isPresented: $showLogin) { LoginView() }
    }

    // MARK: - 长按菜单

    /// 写入操作要求登录，登录提示由当前页面呈现。
    private var contextRouter: WorkContextActionRouter {
        WorkContextActionRouter(
            auth: auth,
            library: library,
            floatingPanel: floatingPanel,
            onLogin: { showLogin = true }
        )
    }

    private func favouriteLabel(_ work: Work) -> (title: String, image: String, disabled: Bool) {
        let disabled = contextRouter.favouriteInProgress(for: work.id) || auth.isVerifyingAccount
        return (contextRouter.favouriteTitle(for: work.id),
                contextRouter.favouriteImage(for: work.id),
                disabled)
    }

    // MARK: - 列表

    private var filterBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                filterCapsules
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity, alignment: .center)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    filterCapsules
                }
                .padding(.horizontal, 14)
            }
        }
        .padding(.vertical, 8)
        .disabled(managementBusy)
    }

    private var sortBar: some View {
        HStack(spacing: 12) {
            NeiroCompactMenu {
                ForEach(ReviewOrder.allCases) { option in
                    NeiroMenuButton(LocalizedStringKey(option.label), isSelected: order == option) {
                        sort = option.sortOnSelection(from: sort)
                        order = option
                    }
                    if option != ReviewOrder.allCases.last {
                        Divider().padding(.horizontal, 14)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(LocalizedStringKey(order.label)).lineLimit(1).minimumScaleFactor(0.7)
                    Image(systemName: "chevron.down").font(.caption2)
                }
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textPrimary)
                .frame(minHeight: 44)
            }
            .accessibilityLabel(String(format: NeiroLocalization.string("排序字段：%@"),
                                       NeiroLocalization.string(order.label)))
            .accessibilityHint(order.isAgeOrder ? NeiroLocalization.string("按年龄分级优先排序，保留所有作品") : "")
            Spacer(minLength: 4)
            if isManaging {
                HStack(spacing: 4) {
                    if managementBusy { ProgressView().controlSize(.mini) }
                    Text("已选 \(selection.count) 部")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .accessibilityLabel("已选 \(selection.count) 部作品")
            }
            Button {
                sort = sort == .desc ? .asc : .desc
                if order.isAgeOrder { order = sort == .desc ? .r18 : .allAges }
            } label: {
                Group {
                    if isManaging {
                        Image(systemName: sort == .asc ? "arrow.up" : "arrow.down")
                    } else {
                        Label(LocalizedStringKey(sort.label), systemImage: sort == .asc ? "arrow.up" : "arrow.down")
                    }
                }
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(format: NeiroLocalization.string("当前%@，点击切换排序方向"),
                                       NeiroLocalization.string(sort.label)))
        }
        .padding(.horizontal, 16)
        .disabled(managementBusy)
    }

    @ViewBuilder
    private var filterCapsules: some View {
        ForEach(filters) { f in
            let selected = f == filter
            Button {
                guard !selected else { return }
                filter = f
            } label: {
                Text(f.localizedKey)
                    .neiroSelection(isSelected: selected)
            }
            .buttonStyle(.plain)
            .frame(height: 44)
            .contentShape(Rectangle())
            .accessibilityLabel(f.localizedDisplayName)
            .accessibilityValue(selected ? NeiroLocalization.string("已选中") : "")
        }
    }

    private var stickyCompactBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(filters) { f in
                        let selected = f == filter
                        Button {
                            guard !selected else { return }
                            filter = f
                        } label: {
                            Text(f.localizedKey)
                                .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? .white : NeiroTheme.textSecondary)
                                .padding(.horizontal, 7.5)
                                .padding(.vertical, 3)
                                .background(
                                    selected ? NeiroTheme.accentCrimson : NeiroTheme.controlFill,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(managementBusy)
                    }
                }
            }

            NeiroCompactMenu(minHitWidth: 0, minHitHeight: 28) {
                ForEach(ReviewOrder.allCases) { option in
                    NeiroMenuButton(LocalizedStringKey(option.label), isSelected: order == option) {
                        sort = option.sortOnSelection(from: sort)
                        order = option
                    }
                    if option != ReviewOrder.allCases.last {
                        Divider().padding(.horizontal, 14)
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(LocalizedStringKey(order.label))
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                        .fixedSize()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                }
                .foregroundStyle(NeiroTheme.textSecondary)
                .padding(.horizontal, 4)
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .fixedSize()
            .layoutPriority(1)
            .disabled(managementBusy)

            Button {
                sort = sort == .desc ? .asc : .desc
                if order.isAgeOrder { order = sort == .desc ? .r18 : .allAges }
            } label: {
                Image(systemName: sort == .asc ? "arrow.up" : "arrow.down")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .frame(width: 26, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(managementBusy)
        }
        .frame(height: 28)
        .padding(.horizontal, 14)
        .padding(.top, -14)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private var contentList: some View {
        let coverURLs = buildCoverURLs()
        let s = review.myListState
        let isEmpty = review.myWorks.isEmpty
        let isLoadingSkeleton: Bool = switch s {
        case .loading, .idle: isEmpty
        case .error, .loaded: false
        }
        NeiroSkeletonCrossfade(isLoading: isLoadingSkeleton) {
            WorkGridSkeleton()
                .padding(.horizontal, 16)
                .frame(minHeight: 300, alignment: .top)
        } content: {
            if isEmpty, case .error(let msg) = s {
                errorRetryView(message: msg)
            } else if isEmpty, case .loaded = s {
                emptyStateView
            } else {
                if isManaging {
                    VStack(spacing: 0) {
                        ProgressManagementGrid(works: review.myWorks, coverURLs: coverURLs,
                                               selectedIDs: selection.ids, onToggle: { selection.toggle($0) })
                            .disabled(managementBusy)
                            .opacity(s == .loading ? 0.55 : 1.0)
                        NumericPaginationBar(page: $page, totalPages: review.myTotalPages, pageSize: $pageSize,
                                             totalCount: review.myTotalCount,
                                             onApply: { Task { await review.loadMyProgress(filter: filter, page: page, pageSize: pageSize, order: order, sort: sort) } })
                            .padding(.horizontal, 14)
                            .disabled(managementBusy)
                    }
                } else {
                PaginatedWorkListContent(
                    works: review.myWorks,
                    coverURLs: coverURLs,
                    page: $page,
                    totalPages: review.myTotalPages,
                    pageSize: $pageSize,
                    totalCount: review.myTotalCount,
                    onTapWork: { work in selectedWork = work },
                    onContextAction: contextRouter.handle,
                    favouriteLabel: favouriteLabel,
                    onApply: { Task { await review.loadMyProgress(filter: filter, page: page, pageSize: pageSize, order: order, sort: sort) } },
                    showsEmptyState: false,
                    appliesBlocklist: false
                )
                .opacity(s == .loading ? 0.55 : 1.0)
                }
            }
        }
    }

    // MARK: - 批量管理

    private var managementBusy: Bool { isSelectingAll || isSubmittingBatch || review.isBatchUpdating }

    private var managementBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button(NeiroLocalization.string(isSelectingAll ? "取消加载" : "选择")) {
                    if isSelectingAll { managementTask?.cancel() }
                    else { showSelectionMenu = true }
                }
                .buttonStyle(ProgressManagementActionStyle())
                .disabled(!isSelectingAll && (managementBusy || review.myListState != .loaded))
                .neiroCompactPopover(isPresented: $showSelectionMenu) {
                    NeiroMenuButton("全选本页") { selection.selectPage(review.myWorks) }
                    NeiroMenuButton("全选当前进度") { selectAllProgress() }
                    NeiroMenuButton("取消全部选择") { selection.clear() }
                }

                Button("修改进度") { showProgressMenu = true }
                    .buttonStyle(ProgressManagementActionStyle())
                    .disabled(managementBusy || selection.count == 0)
                    .neiroCompactPopover(isPresented: $showProgressMenu) {
                        ForEach(ReviewProgress.allCases) { progress in
                            NeiroMenuButton(progress.localizedKey) { updateSelected(to: progress) }
                        }
                        Divider().padding(.horizontal, 14)
                        NeiroMenuButton("清除标记") { updateSelected(to: nil) }
                    }

                Button("加入列表") { addSelectedToPlaylist() }
                    .buttonStyle(ProgressManagementActionStyle())
                    .disabled(managementBusy || selection.count == 0)
            }
            if let managementError {
                Text(managementError).font(.caption).foregroundStyle(NeiroTheme.dangerText)
            }
            if !batchFailures.isEmpty {
                DisclosureGroup("\(batchFailures.count) 部未完成，已保留选择") {
                    ForEach(batchFailures.keys.sorted(), id: \.self) { id in
                        Text("\(selection.works[id]?.title ?? String(format: NeiroLocalization.string("作品 %lld"), id))：\(batchFailures[id] ?? "")")
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.dangerText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .font(.caption)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    private func resetManagement() {
        managementGeneration += 1
        managementTask?.cancel()
        managementTask = nil
        isSelectingAll = false
        isSubmittingBatch = false
        selection.clear()
        showSelectionMenu = false
        showProgressMenu = false
        managementError = nil
        batchFailures.removeAll()
    }

    private func selectAllProgress() {
        guard !managementBusy, let sessionKey = auth.effectiveCloudSessionKey else { return }
        let revision = auth.effectiveCloudSessionRevision
        managementGeneration += 1
        let generation = managementGeneration
        isSelectingAll = true
        managementError = nil
        batchFailures.removeAll()
        managementTask = Task {
            defer { if revision == auth.effectiveCloudSessionRevision, generation == managementGeneration { isSelectingAll = false } }
            do {
                let works = try await review.loadProgressSelection(filter: filter, order: order, sort: sort,
                                                                   expectedSessionKey: sessionKey)
                guard !Task.isCancelled, revision == auth.effectiveCloudSessionRevision, generation == managementGeneration else { return }
                selection.selectPage(works)
                managementError = nil
            } catch {
                guard revision == auth.effectiveCloudSessionRevision, generation == managementGeneration else { return }
                managementError = (Task.isCancelled || error is CancellationError)
                    ? nil : NetworkErrorText.message(for: error, fallback: "操作失败，请稍后重试")
            }
        }
    }

    private func updateSelected(to progress: ReviewProgress?) {
        guard !managementBusy, selection.count > 0, let sessionKey = auth.effectiveCloudSessionKey else { return }
        isSubmittingBatch = true
        let works = selection.selectedWorks
        let revision = auth.effectiveCloudSessionRevision
        managementGeneration += 1
        let generation = managementGeneration
        batchFailures.removeAll()
        managementError = nil
        managementTask = Task {
            defer { if revision == auth.effectiveCloudSessionRevision, generation == managementGeneration { isSubmittingBatch = false } }
            let result = await review.updateProgressBatch(works: works, to: progress, expectedSessionKey: sessionKey)
            guard revision == auth.effectiveCloudSessionRevision, generation == managementGeneration, auth.isCloudAuthenticated else { return }
            selection.remove(result.succeeded)
            batchFailures = result.failures
            managementError = nil
        }
    }

    private func addSelectedToPlaylist() {
        guard !managementBusy, selection.count > 0 else { return }
        let revision = auth.effectiveCloudSessionRevision
        let generation = managementGeneration
        floatingPanel.presentSheet(AddToPlaylistSheet(workIDs: selection.ids.sorted(), onCompleted: { ids in
            guard revision == auth.effectiveCloudSessionRevision, generation == managementGeneration, auth.isCloudAuthenticated else { return }
            selection.remove(Set(ids))
            for id in ids { batchFailures[id] = nil }
            managementError = nil
        }), detents: [.medium, .large])
    }

    private var taskKey: String {
        "\(filter.rawValue)|\(order.rawValue)|\(sort.rawValue)|\(auth.isCloudAuthenticated)|\(auth.effectiveCloudSessionRevision)"
    }

    private func buildCoverURLs() -> [Int: URL] {
        guard let api else { return [:] }
        var urls: [Int: URL] = [:]
        for work in review.myWorks where urls[work.id] == nil {
            urls[work.id] = api.coverURL(workId: work.id, type: "main")
        }
        return urls
    }

    // MARK: - 状态视图

    private var notAuthenticatedView: some View {
        VStack(spacing: 14) {
            Image(systemName: "person.crop.circle.badge.questionmark")
                .font(.system(size: 48))
                .foregroundStyle(NeiroTheme.textSecondary)
            Text(LocalizedStringKey(auth.isSelfHostedCloudSession ? "请登录当前自建服务器" : "请先登录 asmr.one 账户"))
                .font(.headline)
                .foregroundStyle(NeiroTheme.textPrimary)
            if !auth.isSelfHostedCloudSession {
                Text("登录后可查看你的作品状态")
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textSecondary)
            } else {
                Button("登录") { SelfHostedLoginPresenter.presentActiveServerEditor() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(NeiroTheme.accentCrimson))
            }
        }
        .frame(maxWidth: .infinity, minHeight: 260)
    }

    private var emptyStateView: some View {
        EmptyStateView(
            title: "暂无进度记录",
            systemImage: "checkmark.circle",
            message: "标记作品进度后即可查看"
        )
        .frame(minHeight: 320)
    }

    private func errorRetryView(message: String) -> some View {
        EmptyStateView(
            title: "加载失败",
            systemImage: "wifi.exclamationmark",
            message: LocalizedStringKey(message),
            actionTitle: "重试",
            action: { Task { await review.loadMyProgress(filter: filter, page: page, pageSize: pageSize, order: order, sort: sort) } }
        )
        .frame(minHeight: 280)
    }
}
