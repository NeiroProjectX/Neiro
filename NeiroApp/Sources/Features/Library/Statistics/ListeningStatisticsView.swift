import SwiftUI


/// 汇总收听指标、年度热力图与可删除的会话时间轴。
/// 合并仅用于展示，删除使用选中原始会话的唯一标识；刷新后保留年份和日期选择。
/// 摘要作品仅从当前统计窗口选择，上一年的记录只用于比较。
struct ListeningStatisticsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// 应用内语言由 `RootView` 注入 `\.locale`；`DateFormatter` 不读环境值，
    /// 只能显式写进日历的 `locale`，否则日期模板跟随进程语言。
    @Environment(\.locale) private var locale
    @Environment(\.playbackPersistenceStore) private var store
    @Environment(\.asmrAPI) private var api

    @State private var loader = ListeningStatisticsLoader()
    @State private var backfillCoordinator: MetadataBackfillCoordinator?

    @State private var storeYears: [Int] = []
    @State private var initializationGeneration = 0
    /// 年份选择与重试共用的请求年份。
    @State private var requestedYear: Int?
    @State private var selectedDayDate: Date?
    @State private var selectedWorkID: Int?
    @State private var selectedWorkSnapshot: PlaybackWorkSnapshot?
    @State private var granularity: SummaryGranularity = .day
    @State private var reloadToken: Int = 0

    @State private var liveReferenceDate: Date
    @Environment(\.scenePhase) private var scenePhase
    @State private var pendingAdvanceSelectedDay: Date?

    @State private var pendingDeleteSessionIDs: [String]?
    @State private var showDeleteConfirm = false
    @State private var isDeleting = false
    @State private var deleteError: String?
    @State private var deleteRequestState: DeleteRequestState = .idle

    @State private var backfillInProgress = false

    private let activeRefreshIntervalSeconds: UInt64 = 10

    @State private var showClearAllConfirm = false
    @State private var isClearing = false
    @State private var clearError: String?
    @State private var showTasteRadarView = false
    @State private var selectedRhythmHour: Int?
    @State private var cachedTasteDigest: CachedTasteDigest?
    @State private var tasteMetadataRevision: Int = 0

    private let calendar: Calendar
    private let referenceDate: Date
    private let fixtureRecords: [ListeningSessionRecord]?

    /// 只用于日期展示的日历：把应用内语言写进 `locale`。
    ///
    /// 聚合与筛选仍使用注入的 `calendar`（口径不变），只有格式化喂给
    /// `DateFormatter` 的 `locale` 不同——否则模板会跟随进程语言输出中文年月日。
    private var displayCalendar: Calendar {
        var display = calendar
        display.locale = locale
        return display
    }

    init(calendar: Calendar = .current, referenceDate: Date = Date()) {
        self.calendar = calendar
        self.referenceDate = referenceDate
        self.fixtureRecords = nil
        self._liveReferenceDate = State(initialValue: referenceDate)
    }

    /// 注入固定记录供测试与预览使用，不读取 Store。
    init(records: [ListeningSessionRecord],
         referenceDate: Date = Date(timeIntervalSince1970: 0),
         calendar: Calendar = .current) {
        self.calendar = calendar
        self.referenceDate = referenceDate
        self.fixtureRecords = records
        self._liveReferenceDate = State(initialValue: referenceDate)
    }


    private var fetchStatus: FetchStatus {
        switch loader.state {
        case .idle: return .idle
        case .loading: return .loading
        case .loaded: return .content
        case .empty: return .empty
        case .error(let e): return .error(errorMessage(e))
        }
    }

    enum FetchStatus: Equatable {
        case idle, loading, content, empty, error(String)
    }

    /// 复用统计聚合与严格日期解析，避免热力图采用不同统计日口径。
    private var secondsByDay: [Date: Double] {
        let dayStats = ListeningStatistics.aggregate(loader.yearRecords, calendar: calendar)
        var dict: [Date: Double] = [:]
        for stat in dayStats {
            if let dayStart = dayComponentsToDate(stat.statisticalDay) {
                dict[calendar.startOfDay(for: dayStart)] = stat.durationSeconds
            }
        }
        return dict
    }

    private func dayComponentsToDate(_ statisticalDay: String) -> Date? {
        ListeningStatisticsLoader.statisticalDayToDate(statisticalDay, calendar: calendar)
    }

    /// 所有摘要指标共享同一时间窗口与参考日期，避免历史年或选中日的指标错位。
    private var currentWindowRecordsForSummary: [ListeningSessionRecord] {
        ListeningStatisticsLoader.currentWindowRecords(
            currentRecordsForSummary,
            granularity: statisticsGranularity,
            calendar: calendar,
            referenceDate: summaryReferenceDate)
    }

    /// 用加载状态与窗口记录区分加载、错误和空结果；缺少封面不代表仍在加载。
    private var summaryPhase: ListeningSummaryCards.Phase {
        if !currentWindowRecordsForSummary.isEmpty { return .content }
        switch fetchStatus {
        case .idle, .loading: return .loading
        case .error: return .error
        case .empty, .content: return .empty
        }
    }

    /// 摘要作品来自当前窗口，并通过统一选择策略保证结果稳定。
    private var summarySnapshot: ListeningSummarySnapshot {
        let stat = ListeningStatistics.summary(
            currentRecordsForSummary, granularity: statisticsGranularity,
            calendar: calendar, referenceDate: summaryReferenceDate)
        let windowRecords = currentWindowRecordsForSummary
        let workCount = Set(windowRecords.map { $0.workID }).count
        let featured = SummaryFeaturedSelector.select(from: windowRecords)
        let featuredMetadata = featured.workID.flatMap { WorkMetadataSnapshotStore.shared.metadata(forWorkID: $0) }
        let featuredSourceCode = SummaryFeaturedSelector.resolvedSourceCode(
            featuredWorkID: featured.workID,
            records: windowRecords,
            snapshotMetadata: featuredMetadata
        )
        let coverURL: URL?
        if let artwork = featured.artwork, !artwork.isEmpty {
            coverURL = URL(string: artwork)
        } else if let workID = featured.workID, workID > 0, let api {
            coverURL = api.coverURL(workId: workID, type: "240x240")
        } else {
            coverURL = nil
        }
        return ListeningSummarySnapshot(
            durationSeconds: stat.durationSeconds,
            workCount: workCount,
            trackCount: stat.trackCount,
            activeDayCount: stat.activeDayCount,
            coverURL: coverURL,
            featuredWorkID: featured.workID,
            featuredTitle: featured.title,
            featuredCircle: featured.circle,
            featuredSourceID: featuredSourceCode)
    }

    private var summaryReferenceDate: Date {
        ListeningStatisticsLoader.summaryReferenceDate(
            requestedYear: requestedYear,
            referenceDate: effectiveReferenceDate,
            calendar: calendar,
            records: loader.yearRecords,
            selectedDay: selectedDayDate)
    }

    private var effectiveReferenceDate: Date {
        fixtureRecords == nil ? liveReferenceDate : referenceDate
    }

    /// 场景活跃状态、请求年份或当前年份变化时，取消旧轮询并创建新任务。
    private var activeRefreshTaskKey: String {
        let y = requestedYear.map(String.init) ?? "nil"
        let cur = calendar.component(.year, from: effectiveReferenceDate)
        let active = scenePhase == .active ? "1" : "0"
        return "\(active)-\(y)-\(cur)"
    }

    static func shouldAdvanceReferenceDate(old: Date, new: Date, calendar: Calendar) -> Bool {
        !calendar.isDate(old, inSameDayAs: new)
    }

    /// 活动会话持续累计但不发送逐次更新通知，因此仅在前台查看当前年时低频刷新。
    /// 已有刷新在途或使用测试数据时不再发起请求。
    static func shouldPollActiveRefresh(
        isProduction: Bool,
        isViewVisible: Bool,
        isSceneActive: Bool,
        requestedYear: Int?,
        currentYear: Int,
        isReloadInFlight: Bool
    ) -> Bool {
        guard isProduction, isViewVisible, isSceneActive, !isReloadInFlight else { return false }
        return requestedYear == currentYear
    }

    /// 先公布新年份，使选择器无需等待异步加载。
    static func mergedYears(existing: [Int], newYear: Int) -> [Int] {
        var set = Set(existing)
        set.insert(newYear)
        return set.sorted(by: >)
    }

    /// 系统跨日通知与前台恢复共用的日期推进入口。
    private func advanceLiveReferenceDate(to now: Date) {
        let decision = ReferenceDateAdvanceDecision.resolve(
            old: liveReferenceDate, new: now,
            requestedYear: requestedYear,
            selectedDay: selectedDayDate, calendar: calendar)
        switch decision.action {
        case .noop:
            return
        case .switchYear(let newYear):
            liveReferenceDate = now
            reloadToken += 1
            storeYears = Self.mergedYears(existing: storeYears, newYear: newYear)
            requestedYear = newYear
            selectedDayDate = nil
            pendingAdvanceSelectedDay = nil
            loader.fetchYear(newYear, using: makeStoreFetch())
        case .advanceToday(let newToday):
            liveReferenceDate = now
            reloadToken += 1
            pendingAdvanceSelectedDay = newToday
            if let yr = requestedYear {
                loader.fetchYear(yr, using: makeStoreFetch())
            }
        case .refreshKeepingSelection:
            liveReferenceDate = now
            reloadToken += 1
            pendingAdvanceSelectedDay = selectedDayDate
            Task { await initializeFromStore(preserveRequestedYear: true) }
        }
    }

    private func latestValidStatisticalDay(in records: [ListeningSessionRecord]) -> String? {
        ListeningStatisticsLoader.latestValidStatisticalDay(in: records, calendar: calendar)
    }

    /// 加载完成后使用本年记录，否则保留加载器已有的记录。
    private var currentRecordsForSummary: [ListeningSessionRecord] {
        if case .loaded(let result) = loader.state {
            return result.currentRecords
        }
        return loader.yearRecords
    }

    private var statisticsGranularity: StatisticsGranularity {
        switch granularity {
        case .day: return .day
        case .week: return .week
        case .month: return .month
        case .year: return .year
        }
    }

    /// 同一天相邻同作品合并为卡片，保留每段原始会话供展开与精确删除。
    private var timelineSessions: [TimelineListeningSession] {
        ListeningSessionMerge.mergeAdjacent(loader.dayRecords, gapTolerance: .infinity) { record in
            if !record.artworkURL.isEmpty {
                return URL(string: record.artworkURL)
            } else if record.workID > 0, let api {
                return api.coverURL(workId: record.workID, type: "240x240")
            } else {
                return nil
            }
        }
    }

    private var selectedDayTitle: String? {
        if let selectedDayDate {
            return SelectedDayTitleFormatter.shared.string(date: selectedDayDate, calendar: displayCalendar)
        }
        if let first = loader.dayRecords.first, let d = dayComponentsToDate(first.statisticalDay) {
            return SelectedDayTitleFormatter.shared.string(date: d, calendar: displayCalendar)
        }
        return nil
    }


    private var statisticsContent: some View {
        ScrollView {
            VStack(spacing: 0) {
                // 预留至顶栏渐隐底幕末端之后，既避免顶部留白过大，也防止日/周/月/年选择器被半透明遮罩压暗。
                Color.clear.frame(height: TransparentHeaderStyle.secondary.visualHeight + 8)
                VStack(spacing: 30) {
                    summarySection
                    tasteRadarSection
                    heatmapSection
                    selectedDayHeader
                    if fetchStatus == .content || fetchStatus == .idle || fetchStatus == .loading {
                        timelineSection
                    }
                }
            }
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
    }

    @ViewBuilder
    private var selectedDayHeader: some View {
        if (fetchStatus == .content || fetchStatus == .empty), let title = selectedDayTitle {
            HStack {
                Text(title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
            }
            .padding(.horizontal, 20)
        }
    }

    var body: some View {
        // 分段拆解修饰符链，降低编译器类型推导复杂度
        statisticsConfirmations(
            statisticsSceneObservers(
                statisticsLifecycle(
                    statisticsDestinations(statisticsPage))))
    }

    /// 内容 + 透明头部 + 背景。
    private var statisticsPage: some View {
        statisticsContent
            .transparentHeader(.secondary, NeiroLocalization.string("收听统计"), onBack: { dismiss() }) {
                Button {
                    showClearAllConfirm = true
                } label: {
                    Image(systemName: "eraser")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(colorScheme == .dark ? .white : NeiroTheme.textPrimary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isClearing || isDeleting)
                .accessibilityLabel("清空本机数据")
            }
            .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
    }

    /// 注册作品详情与癖好雷达的导航目标。
    private func statisticsDestinations<Content: View>(_ content: Content) -> some View {
        content
            .navigationDestination(item: $selectedWorkID) { workID in
                PlaybackHistoryWorkDestination(workID: workID, snapshot: selectedWorkSnapshot)
            }
            .navigationDestination(isPresented: $showTasteRadarView) {
                TasteRadarView(initialSessions: loader.yearRecords,
                               initialMetadata: cachedMetadata,
                               targetYear: requestedYear)
            }
    }

    /// 首次加载与数据变更通知。
    private func statisticsLifecycle<Content: View>(_ content: Content) -> some View {
        content
        .task {
            guard case .idle = loader.state else { return }
            initBackfillCoordinator()
            if let fixture = fixtureRecords {
                let year = calendar.component(.year, from: referenceDate)
                loader.loadFixture(year: year, records: fixture)
                storeYears = ListeningStatistics.availableYears(fixture, calendar: calendar, referenceDate: referenceDate)
                requestedYear = storeYears.first
                selectDefaultCurrentDayIfNeeded()
            } else {
                await initializeFromStore(preserveRequestedYear: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .playbackDataCleared)) { _ in
            cachedTasteDigest = nil
            selectedRhythmHour = nil
            tasteMetadataRevision += 1
            if fixtureRecords == nil {
                loader.cancel()
                Task { await initializeFromStore(preserveRequestedYear: true) }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AccountStorageScope.didSwitchNotification)) { _ in
            cachedTasteDigest = nil
            selectedRhythmHour = nil
            tasteMetadataRevision += 1
            selectedDayDate = nil
            pendingAdvanceSelectedDay = nil
            if fixtureRecords == nil {
                loader.cancel()
                Task { await initializeFromStore(preserveRequestedYear: false) }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .listeningSessionDeleted)) { _ in
            if fixtureRecords == nil {
                loader.reloadCurrentYearPreservingDay(using: makeStoreFetch())
            }
        }
        .task(id: tasteDigestKey) {
            let key = tasteDigestKey
            guard !loader.yearRecords.isEmpty else {
                cachedTasteDigest = nil
                return
            }
            if cachedTasteDigest?.key == key { return }
            let sessions = loader.yearRecords
            let metadata = cachedMetadata
            let dayStart = calendar.startOfDay(for: effectiveReferenceDate)
            let digest = await Task.detached(priority: .userInitiated) {
                CachedTasteDigest.compute(
                    key: key,
                    sessions: sessions,
                    metadata: metadata,
                    referenceDay: dayStart
                )
            }.value
            guard !Task.isCancelled else { return }
            cachedTasteDigest = digest
        }
        .onChange(of: showTasteRadarView) { _, isPresented in
            if !isPresented {
                tasteMetadataRevision += 1
            }
        }
        .onChange(of: loader.state) { _, newState in
            switch newState {
            case .loaded(let result):
                requestedYear = result.year
                syncSelectedDayDateWithLoader()
                let currentYear = calendar.component(.year, from: effectiveReferenceDate)
                if result.year == currentYear {
                    selectDefaultCurrentDayIfNeeded()
                } else if selectedDayDate == nil {
                    if let latest = latestValidStatisticalDay(in: result.currentRecords) {
                        selectDay(latest)
                    }
                }
                triggerBackfill(for: result.currentRecords)
                if let target = pendingAdvanceSelectedDay {
                    pendingAdvanceSelectedDay = nil
                    let targetYear = calendar.component(.year, from: target)
                    if targetYear == result.year {
                        selectDay(statisticalDayString(from: target))
                    }
                }
            case .empty(let year):
                // 空结果保留日期选择，待重新有数据时恢复。
                requestedYear = year
            default: break
            }
        }
        // 进入详情不重置加载器；返回时恢复选中日记录，兼容视图任务未重新执行的情况。
    }

    /// 出现时校正选中日、场景激活与跨日通知、以及常驻页面的周期刷新。
    private func statisticsSceneObservers<Content: View>(_ content: Content) -> some View {
        content
        .onAppear {
            if let selectedDayDate {
                let dayStr = statisticalDayString(from: selectedDayDate)
                loader.selectDay(dayStr)
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active, fixtureRecords == nil else { return }
            advanceLiveReferenceDate(to: Date())
        }
        // 接收系统跨日通知，使前台常驻页面及时更新日期。
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            guard fixtureRecords == nil else { return }
            advanceLiveReferenceDate(to: Date())
        }
        .task(id: activeRefreshTaskKey) {
            guard fixtureRecords == nil else { return }
            guard scenePhase == .active,
                  requestedYear == calendar.component(.year, from: effectiveReferenceDate) else { return }
            let fetch = makeStoreFetch()
            // 轮询等待上一轮结束，任务取消即退出，避免后台或年份切换后继续刷新。
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: activeRefreshIntervalSeconds * 1_000_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                // 等待期间可能切换年份或退到后台，刷新前重新校验。
                guard scenePhase == .active,
                      requestedYear == calendar.component(.year, from: effectiveReferenceDate) else { return }
                loader.reloadCurrentYearPreservingDay(using: fetch)
                await loader.awaitFetchCompletion()
            }
        }
    }

    /// 删除与清空操作的确认浮层。
    private func statisticsConfirmations<Content: View>(_ content: Content) -> some View {
        content
        .floatingConfirmation(NeiroLocalization.string("删除收听记录？"),
                              isPresented: $showDeleteConfirm,
                              message: String(
                                format: NeiroLocalization.string("将删除选中的 %lld 段收听记录，不可恢复。"),
                                pendingDeleteSessionIDs?.count ?? 0),
                              confirmTitle: NeiroLocalization.string("删除")) {
            confirmDeleteSessions()
        }
        // 交互关闭确认框时只取消仍待确认的请求，避免清除已进入删除状态的操作。
        .onChange(of: showDeleteConfirm) { _, isShown in
            if DeleteRequestState.shouldCancelOnDismiss(state: deleteRequestState, isPresented: isShown) {
                cancelDeleteConfirmation()
            }
        }
        // 失败重试确认浮层
        .floatingConfirmation(NeiroLocalization.string("删除失败"),
                              isPresented: Binding(get: { deleteError != nil },
                                                   set: { if !$0 { deleteError = nil } }),
                              message: deleteError ?? NeiroLocalization.string("删除失败，请重试"),
                              confirmTitle: "重试") {
            retryDelete()
        }
        .floatingConfirmation(NeiroLocalization.string("清空本机数据？"),
                              isPresented: $showClearAllConfirm,
                              message: "将删除本机历史、收听会话与断点，不可恢复",
                              confirmTitle: "清空") {
            Task { await clearAllLocalData() }
        }
        .floatingConfirmation(NeiroLocalization.string("清空失败"),
                              isPresented: Binding(get: { clearError != nil },
                                                   set: { if !$0 { clearError = nil } }),
                              message: clearError ?? NeiroLocalization.string("清空失败，请重试"),
                              confirmTitle: "重试") {
            Task { await clearAllLocalData() }
        }
    }

    private var summarySection: some View {
        ListeningSummaryCards(snapshot: summarySnapshot, phase: summaryPhase, granularity: $granularity)
            .padding(.horizontal, 20)
    }

    // MARK: - 癖好雷达入口卡 & 开放背景收听作息

    /// 与 `tasteRadarSection` 同源的画像元数据快照，供雷达子页导航时透传；排除未达统计门槛的已删/试听残留。
    private var cachedMetadata: [WorkTasteMetadata] {
        let projectedWorkIDs = Set(ListeningStatistics.projected(loader.yearRecords).map(\.workID))
        return WorkMetadataSnapshotStore.shared.metadata(forWorkIDs: projectedWorkIDs)
    }

    /// 摘要计算输入键：仅在会话集合、时长、参考日或元数据修订变化时触发重建。
    private var tasteDigestKey: TasteDigestKey {
        let records = loader.yearRecords
        var totalSeconds: Double = 0
        var maxUpdated: TimeInterval = 0
        for record in records {
            totalSeconds += record.listenSeconds
            let ts = record.updatedAt.timeIntervalSinceReferenceDate
            if ts > maxUpdated { maxUpdated = ts }
        }
        return TasteDigestKey(
            sessionCount: records.count,
            totalListenSeconds: Int(totalSeconds.rounded()),
            latestUpdatedAt: maxUpdated,
            firstSessionID: records.first?.sessionID ?? "",
            lastSessionID: records.last?.sessionID ?? "",
            referenceDayStart: calendar.startOfDay(for: effectiveReferenceDate).timeIntervalSinceReferenceDate,
            metadataRevision: tasteMetadataRevision
        )
    }

    @ViewBuilder
    private var tasteRadarSection: some View {
        let isRadarLoading = fetchStatus == .idle || fetchStatus == .loading
            || (!loader.yearRecords.isEmpty && cachedTasteDigest == nil)
        NeiroSkeletonCrossfade(isLoading: isRadarLoading) {
            TasteDigestCardsSkeleton()
        } content: {
            if !loader.yearRecords.isEmpty, let digest = cachedTasteDigest {
                VStack(alignment: .leading, spacing: 30) {
                    tasteRadarCard(digest: digest)
                    listeningRhythmSection(report: digest.lateNight)
                }
                .padding(.horizontal, 20)
            }
        }
    }

    /// 癖好雷达区：标题外置到背景区，与「昼夜作息」「收听日历」及日期保持统一 `.callout.weight(.semibold)` 字阶。
    private func tasteRadarCard(digest: CachedTasteDigest) -> some View {
        let topDimensions = digest.topDimensions
        let topIntensity = topDimensions.first?.intensity ?? 0
        let topVa = digest.topVas.first
        let topCircle = digest.topCircles.first

        return VStack(alignment: .leading, spacing: 12) {
            Text(NeiroLocalization.string("癖好雷达"))
                .font(.callout.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)

            Button {
                showTasteRadarView = true
            } label: {
                let hasDigestContent = !topDimensions.isEmpty || topVa != nil || topCircle != nil
                VStack(alignment: .leading, spacing: 11) {
                    if !hasDigestContent {
                        HStack(spacing: 8) {
                            Text("单部带标签作品累计收听满 5 分钟后将自动绘制")
                                .font(.caption)
                                .foregroundStyle(NeiroTheme.textTertiary)
                                .lineLimit(2)
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(NeiroTheme.textTertiary)
                        }
                    } else {
                        if !topDimensions.isEmpty {
                        let cols = Array(
                            repeating: GridItem(.flexible(), spacing: 10, alignment: .top),
                            count: dynamicTypeSize >= .xLarge ? 1 : max(1, topDimensions.count)
                        )
                        LazyVGrid(columns: cols, spacing: 8) {
                            ForEach(topDimensions) { score in
                                let pct = Int((score.intensity * 100).rounded())
                                let barRatio = TasteDimension.entryBarFraction(score.intensity, topIntensity: topIntensity)
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                                        Text(score.dimension.axisTitle)
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(NeiroTheme.textPrimary)
                                            .lineLimit(1)
                                        Spacer(minLength: 2)
                                        Text("\(pct)%")
                                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                            .foregroundStyle(score.dimension.traditionalTextColor(for: colorScheme))
                                    }

                                    GeometryReader { geo in
                                        ZStack(alignment: .leading) {
                                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                                .fill(NeiroTheme.controlFill)
                                            if geo.size.width > 0, barRatio > 0 {
                                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                                    .fill(score.dimension.traditionalColor)
                                                    .frame(width: max(4, geo.size.width * barRatio))
                                            }
                                        }
                                    }
                                    .frame(height: 3.5)
                                }
                            }
                        }
                    }

                    if topVa != nil || topCircle != nil {
                        Rectangle()
                            .fill(NeiroTheme.hairline)
                            .frame(height: 0.5)

                        HStack(spacing: 0) {
                            if let topVa {
                                tasteMetaCell(label: NeiroLocalization.string("常听声优"), value: topVa.name)
                                    .padding(.trailing, topCircle != nil ? 10 : 0)
                            }
                            if topVa != nil && topCircle != nil {
                                Rectangle()
                                    .fill(NeiroTheme.hairline)
                                    .frame(width: 0.5, height: 14)
                            }
                            if let topCircle {
                                tasteMetaCell(label: NeiroLocalization.string("常听社团"), value: topCircle.name)
                                    .padding(.leading, topVa != nil ? 10 : 0)
                            }
                        }
                    }
                    }
                }
                .padding(14)
                .neiroCardSurface(cornerRadius: 12)
            }
            .buttonStyle(.plain)
        }
    }

    private func tasteMetaCell(label: String, value: String) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(NeiroTheme.textTertiary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(value)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    /// 开放背景上的昼夜作息视区：保留清晨/午后/傍晚/深夜四色与充足呼吸感，避免文字冗余。
    private func listeningRhythmSection(report: LateNightReport) -> some View {
        let fallbackPeak = report.peakHour
            ?? report.hourSeconds.enumerated().max(by: { $0.element < $1.element })?.offset
            ?? 2
        let activeHour = selectedRhythmHour ?? fallbackPeak
        let activeSeconds = (0..<report.hourSeconds.count).contains(activeHour)
            ? report.hourSeconds[activeHour]
            : 0
        let activePeriod = ListeningRhythmPeriod.period(for: activeHour)
        let shares = report.periodShares()

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(NeiroLocalization.string("昼夜作息"))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer(minLength: 6)
                Text(String(format: "%02d:00 · %@", activeHour, ListeningSummaryCards.localizedCompactDuration(activeSeconds)))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(rhythmAccentTextColor(for: activePeriod))
            }

            let maxHourSeconds = report.hourSeconds.max() ?? 0
            VStack(spacing: 6) {
                HStack(alignment: .bottom, spacing: 3) {
                    ForEach(TasteProfileScore.circadianDisplayHours, id: \.self) { hour in
                        let seconds = (0..<report.hourSeconds.count).contains(hour) ? report.hourSeconds[hour] : 0
                        let ratio = maxHourSeconds > 0 ? max(0.07, seconds / maxHourSeconds) : 0.07
                        let period = ListeningRhythmPeriod.period(for: hour)
                        let isSelected = hour == activeHour
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(rhythmBarColor(for: period))
                            .frame(maxWidth: .infinity)
                            .frame(height: 58 * ratio)
                            .overlay(
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .strokeBorder(isSelected ? NeiroTheme.textPrimary : .clear, lineWidth: 1.5)
                            )
                            .frame(height: 58, alignment: .bottom)
                            .contentShape(Rectangle())
                            .onTapGesture { selectedRhythmHour = hour }
                            .accessibilityLabel(Text(String(format: "%02d:00 · %@", hour, ListeningSummaryCards.localizedCompactDuration(seconds))))
                    }
                }
                .frame(height: 58)

                HStack {
                    ForEach(TasteProfileScore.circadianTickHours, id: \.self) { tick in
                        Text(String(format: "%02d:00", tick))
                            .font(.system(size: 10, weight: .regular, design: .monospaced))
                            .foregroundStyle(NeiroTheme.textTertiary)
                        if tick != TasteProfileScore.circadianTickHours.last {
                            Spacer(minLength: 2)
                        }
                    }
                }
            }

            VStack(spacing: 8) {
                GeometryReader { geo in
                    let nonZero = shares.filter { $0.percent > 0 }
                    if nonZero.isEmpty || geo.size.width <= 0 {
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(NeiroTheme.controlFill)
                    } else {
                        let gap: CGFloat = 2.5
                        let usableWidth = max(0, geo.size.width - gap * CGFloat(max(0, nonZero.count - 1)))
                        let rawWidths = nonZero.map { max(3.0, usableWidth * (Double($0.percent) / 100.0)) }
                        let rawSum = rawWidths.reduce(0, +)
                        let scale = rawSum > usableWidth && rawSum > 0 ? usableWidth / rawSum : 1.0
                        HStack(spacing: gap) {
                            ForEach(Array(nonZero.enumerated()), id: \.element.period) { idx, item in
                                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                    .fill(rhythmSegmentColor(for: item.period))
                                    .frame(width: max(0, rawWidths[idx] * scale), height: 5)
                            }
                        }
                    }
                }
                .frame(height: 5)

                let legendCols = Array(
                    repeating: GridItem(.flexible(), spacing: 6, alignment: .leading),
                    count: dynamicTypeSize >= .xLarge ? 2 : 4
                )
                LazyVGrid(columns: legendCols, spacing: 6) {
                    ForEach(shares, id: \.period) { item in
                        HStack(spacing: 5) {
                            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                .fill(rhythmSegmentColor(for: item.period))
                                .frame(width: 6, height: 6)
                            Text("\(NeiroLocalization.string(item.period.titleKey)) \(item.percent)%")
                                .font(.system(size: 10.5, weight: item.period == .lateNight ? .semibold : .regular).monospacedDigit())
                                .foregroundStyle(item.period == .lateNight ? NeiroTheme.accentText : NeiroTheme.textTertiary)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
    }

    private func rhythmSegmentColor(for period: ListeningRhythmPeriod) -> Color {
        switch period {
        case .morning:
            return colorScheme == .dark
                ? Color(red: 143 / 255, green: 163 / 255, blue: 173 / 255)
                : Color(red: 116 / 255, green: 133 / 255, blue: 144 / 255)
        case .afternoon:
            return colorScheme == .dark
                ? Color(red: 106 / 255, green: 174 / 255, blue: 217 / 255)
                : Color(red: 46 / 255, green: 114 / 255, blue: 163 / 255)
        case .evening:
            return colorScheme == .dark
                ? Color(red: 229 / 255, green: 152 / 255, blue: 114 / 255)
                : Color(red: 201 / 255, green: 100 / 255, blue: 59 / 255)
        case .lateNight:
            return NeiroTheme.accentCrimson
        }
    }

    private func rhythmBarColor(for period: ListeningRhythmPeriod) -> Color {
        switch period {
        case .morning: return rhythmSegmentColor(for: .morning).opacity(0.42)
        case .afternoon: return rhythmSegmentColor(for: .afternoon).opacity(0.56)
        case .evening: return rhythmSegmentColor(for: .evening).opacity(0.82)
        case .lateNight: return NeiroTheme.accentCrimson
        }
    }

    private func rhythmAccentTextColor(for period: ListeningRhythmPeriod) -> Color {
        period == .lateNight ? NeiroTheme.accentText : rhythmSegmentColor(for: period)
    }

    /// 空年份仍显示日历并保留日期选择，区分没有记录与加载失败。
    @ViewBuilder
    private var heatmapSection: some View {
        NeiroSkeletonCrossfade(isLoading: fetchStatus == .idle || fetchStatus == .loading) {
            heatmapLoading
        } content: {
            switch fetchStatus {
            case .idle, .loading:
                EmptyView()
            case .error(let msg):
                heatmapError(msg)
            case .empty, .content:
                VStack(spacing: 8) {
                    AnnualListeningHeatmap(
                        year: requestedYear ?? calendar.component(.year, from: effectiveReferenceDate),
                        secondsByDay: secondsByDay,
                        calendar: displayCalendar,
                        referenceDate: effectiveReferenceDate,
                        reloadToken: reloadToken,
                        availableYears: storeYears,
                        onSelectYear: { year in onSelectYear(year) },
                        selectedDay: Binding(
                            get: { selectedDayDate },
                            set: { newDate in
                                if let newDate {
                                    selectDay(statisticalDayString(from: newDate))
                                    selectedDayDate = newDate
                                } else {
                                    selectedDayDate = nil
                                    loader.selectDay(nil)
                                }
                            }
                        )
                    )
                    if fetchStatus == .empty {
                        // `map` 会合成新的 String；用格式键拼接才会查语言表。
                        Text(selectedDayTitle.map {
                            String(format: NeiroLocalization.string("%@ 没有收听记录"), $0)
                        } ?? NeiroLocalization.string("这一年没有收听记录"))
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.textTertiary)
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private var heatmapLoading: some View {
        StatsCardSkeleton(showHeatmapGrid: true)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
    }

    private func heatmapError(_ msg: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 36))
                .foregroundStyle(NeiroTheme.accentText)
            Text(msg)
                .font(.caption)
                .foregroundStyle(NeiroTheme.textTertiary)
                .multilineTextAlignment(.center)
            Button("重试") { retry() }
                .buttonStyle(NeiroTextActionStyle())
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 30)
    }

    @ViewBuilder
    private var timelineSection: some View {
        NeiroSkeletonCrossfade(isLoading: fetchStatus == .idle || fetchStatus == .loading) {
            ListeningTimelineSkeleton(count: 3, horizontalPadding: 20)
        } content: {
            if loader.dayRecords.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "music.note")
                        .font(.system(size: 28))
                        .foregroundStyle(NeiroTheme.textTertiary)
                    Text(selectedDayDate == nil
                         ? NeiroLocalization.string("选择上方热力图某一天查看记录")
                         : NeiroLocalization.string("这一天没有收听记录"))
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            } else {
                ListeningTimeline(
                    sessions: timelineSessions,
                    calendar: displayCalendar,
                    onTap: { session in
                        if session.workID < 0 {
                            if let server = SelfHostedServerStore.shared.activeServer {
                                let scope: ExternalLibraryScope = .selfHosted(server.id)
                                let tracks = ExternalPersonalLibraryStore.shared.allFileTreeTracks(scope: scope)
                                let targetKey = session.records.first?.trackHash
                                if let match = tracks.first(where: { tr in
                                    tr.trackIdentityKey == targetKey
                                        || LocalExternalWebWorkRecord.virtualWorkID(for: tr.trackIdentityKey) == session.workID
                                }), !match.isSourceRemoved {
                                    _ = ExternalLibraryPlaybackHelper.playSelfHostedTrack(match, api: api)
                                }
                            }
                            return
                        }
                        selectedWorkSnapshot = PlaybackWorkSnapshot(
                            workID: session.workID,
                            title: session.workTitle,
                            circle: session.circleName.isEmpty ? nil : session.circleName,
                            artworkURL: session.coverURL)
                        selectedWorkID = session.workID
                    },
                    onDelete: { sessionIDs in
                        beginDeleteConfirmation(sessionIDs)
                    }
                )
                .disabled(isDeleting || isClearing)
                .padding(.horizontal, 20)
            }
        }
    }

    // MARK: - 数据管理

    /// 清空本机播放数据，不中断音频；成功后由通知刷新页面，失败时保留重试入口。
    private func clearAllLocalData() async {
        guard !isClearing, !isDeleting else { return }
        isClearing = true
        defer { isClearing = false }
        let outcome = await AudioPlayerService.shared.privacyClearAll()
        if outcome.isFullySuccessful,
           let activeServer = SelfHostedServerStore.shared.activeServer {
            ExternalPersonalLibraryStore.shared.clearSelfHostedPlaybackProgress(scope: .selfHosted(activeServer.id))
        }
        clearError = Self.clearFailureMessage(
            isFullySuccessful: outcome.isFullySuccessful,
            diagnostics: outcome.diagnostics)
    }

    static func clearFailureMessage(isFullySuccessful: Bool, diagnostics: String?) -> String? {
        guard !isFullySuccessful else { return nil }
        return diagnostics ?? "清空失败，请重试"
    }

    // MARK: - 数据加载

    /// 首次加载最新年份；请求保留选择时，仅保留仍有记录的年份。
    private func initializeFromStore(preserveRequestedYear: Bool = false) async {
        initializationGeneration += 1
        let generation = initializationGeneration
        let preservedYear = preserveRequestedYear ? requestedYear : nil
        let yearsResult = await store?.availableSessionYears(referenceDate: effectiveReferenceDate, calendar: calendar)
                       ?? .failure(.unavailable)
        guard !Task.isCancelled, generation == initializationGeneration else { return }
        switch yearsResult {
        case .success(let years):
            storeYears = years
            if let firstYear = years.first {
                if let preservedYear, years.contains(preservedYear) {
                    requestedYear = preservedYear
                    loader.fetchYear(preservedYear, using: makeStoreFetch())
                } else {
                    requestedYear = firstYear
                    loader.fetchYear(firstYear, using: makeStoreFetch())
                }
            } else {
                let currentYear = calendar.component(.year, from: effectiveReferenceDate)
                storeYears = [currentYear]
                requestedYear = currentYear
                loader.markEmpty(currentYear)
            }
        case .failure(let err):
            loader.markError(err)
        }
    }

    /// 分页闭包仅捕获服务，避免跨并发边界传递视图。
    private func makeStoreFetch() -> ListeningStatisticsLoader.YearFetch {
        let store = self.store
        return { year, offset, limit in
            await store?.fetchSessions(statisticalDayPrefix: "\(year)-", offset: offset, limit: limit)
                ?? .failure(.unavailable)
        }
    }

    /// 正文经 `String` 通道渲染（`Text(msg)` 按原样显示），因此按语言表组装。
    private func errorMessage(_ err: PlaybackPersistenceError) -> String {
        switch err {
        case .unavailable: return NeiroLocalization.string("本地数据库不可用")
        case .fetchFailed(let msg):
            return String(format: NeiroLocalization.string("读取失败：%@"), msg)
        }
    }

    private func onSelectYear(_ year: Int) {
        initializationGeneration += 1
        pendingAdvanceSelectedDay = nil
        selectedDayDate = nil
        selectedRhythmHour = nil
        requestedYear = year
        loader.fetchYear(year, using: makeStoreFetch())
    }

    private func selectDay(_ day: String) {
        loader.selectDay(day)
        if let d = dayComponentsToDate(day) {
            selectedDayDate = d
        }
    }

    /// 同步加载器的日期选择；年份变化清空选择时，同时清除标题日期，避免标题与记录脱节。
    private func syncSelectedDayDateWithLoader() {
        if let day = loader.selectedDay, let d = dayComponentsToDate(day) {
            selectedDayDate = d
        } else {
            selectedDayDate = nil
        }
    }

    private func selectDefaultCurrentDayIfNeeded() {
        guard requestedYear == calendar.component(.year, from: effectiveReferenceDate),
              selectedDayDate == nil else { return }
        let todayStr = statisticalDayString(from: effectiveReferenceDate)
        selectDay(todayStr)
    }

    private func statisticalDayString(from date: Date) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }

    private func retry() {
        if let year = requestedYear {
            loader.fetchYear(year, using: makeStoreFetch())
        } else {
            Task { await initializeFromStore() }
        }
    }

    // MARK: - 会话删除

    /// 冻结本次选择，刷新或合并结果变化不能扩大用户确认的删除范围。
    private func beginDeleteConfirmation(_ sessionIDs: [String]) {
        guard !isDeleting, !isClearing else { return }
        let result = DeleteRequestState.beginConfirmation(forSessionIDs: sessionIDs)
        deleteRequestState = result.state
        if case .pendingConfirm(let ids) = result.state {
            pendingDeleteSessionIDs = ids
            showDeleteConfirm = true
        } else {
            pendingDeleteSessionIDs = nil
            deleteError = result.state.errorMessage
        }
    }

    private func cancelDeleteConfirmation() {
        pendingDeleteSessionIDs = nil
        deleteError = nil
        deleteRequestState = .idle
    }

    /// 确认目标必须与待删除会话标识一致，避免弹窗与实际操作脱节。
    private func confirmDeleteSessions() {
        guard let ids = pendingDeleteSessionIDs else { return }
        guard DeleteRequestState.confirmMatch(state: deleteRequestState, sessionIDs: ids) else { return }
        guard !isDeleting else { return }
        isDeleting = true
        deleteRequestState = .deleting(sessionIDs: ids)
        Task { await performDelete(sessionIDs: ids) }
    }

    private func retryDelete() {
        guard deleteRequestState.isRetryableError, let ids = pendingDeleteSessionIDs else { return }
        guard !isDeleting else { return }
        isDeleting = true
        deleteRequestState = .deleting(sessionIDs: ids)
        Task { await performDelete(sessionIDs: ids) }
    }

    private func performDelete(sessionIDs: [String]) async {
        defer { isDeleting = false }
        let outcome = await AudioPlayerService.shared.deleteListeningSessions(sessionIDs: sessionIDs)
        let terminal = DeleteRequestState.fromOutcome(sessionIDs: sessionIDs, outcome: outcome)
        deleteRequestState = terminal
        switch terminal {
        case .applied, .noop:
            pendingDeleteSessionIDs = nil
            deleteError = nil
            deleteRequestState = .idle
            // 删除后主动刷新以防通知丢失；重复通知由加载代次校验阻止过期结果覆盖。
            loader.reloadCurrentYearPreservingDay(using: makeStoreFetch())
        case .blocked, .failed:
            // 保留本次精确 ID 快照供重试，不从刷新后的卡片重新计算。
            deleteError = terminal.errorMessage
        default:
            break
        }
    }

    // MARK: - 元数据回填

    /// 在主 actor 上构造包含封面地址的可发送快照，供后台协调器持久化。
    private func initBackfillCoordinator() {
        guard backfillCoordinator == nil else { return }
        let api = self.api
        let store = self.store
        backfillCoordinator = MetadataBackfillCoordinator(
            fetchWork: { workID in
                guard workID > 0, let api else { return nil }
                let work: Work? = try? await api.getWork(id: workID)
                guard let work else { return nil }
                WorkMetadataSnapshotStore.shared.record(mainSiteWork: work)
                let coverURL = api.coverURL(workId: workID, type: "240x240").absoluteString
                return MetadataBackfillCoordinator.WorkMetadataSnapshot(
                    title: work.title,
                    circleName: work.circleName ?? work.circle?.title,
                    sourceID: work.sourceId,
                    artworkURL: coverURL)
            },
            backfill: { workID, workTitle, circleName, sourceID, artworkURL in
                await store?.backfillWorkMetadata(workID: workID, workTitle: workTitle,
                                                  circleName: circleName, sourceID: sourceID,
                                                  artworkURL: artworkURL) ?? .failed
            }
        )
    }

    /// 后台回填元数据，失败不重试；至少一项已持久化或被并行补全时才重载。
    private func triggerBackfill(for records: [ListeningSessionRecord]) {
        guard let coordinator = backfillCoordinator, !backfillInProgress else { return }
        backfillInProgress = true
        let fetch = makeStoreFetch()
        Task { @MainActor in
            let results = await coordinator.backfillMissing(for: records)
            backfillInProgress = false
            tasteMetadataRevision += 1
            let anyPersisted = results.contains { $0.persisted }
            if anyPersisted {
                loader.reloadCurrentYearPreservingDay(using: fetch)
            }
        }
    }
}


/// 按日历复用选中日期的格式化器；缓存访问与格式化共用一把锁。
private final class SelectedDayTitleFormatter: @unchecked Sendable {
    // SAFETY: 缓存读写与格式化均由同一把锁保护，实例状态不在锁外访问。
    static let shared = SelectedDayTitleFormatter()
    private var cache: [String: DateFormatter] = [:]
    private let lock = NSLock()

    func string(date: Date, calendar: Calendar) -> String {
        // 语言变化后不能复用旧格式化器。
        let key = "\(calendar.identifier)-\(calendar.timeZone.identifier)-\(calendar.locale?.identifier ?? "")"
        lock.lock(); defer { lock.unlock() }
        let df: DateFormatter
        if let existing = cache[key] {
            df = existing
        } else {
            df = DateFormatter()
            df.calendar = calendar
            df.locale = calendar.locale ?? .current
            // 使用本地化模板格式化日期
            df.setLocalizedDateFormatFromTemplate("yMMMd")
            cache[key] = df
        }
        return df.string(from: date)
    }
}

/// 跨日与跨年后的日期选择策略。
struct ReferenceDateAdvanceDecision: Equatable {
    enum Action: Equatable {
        case noop
        /// 查看当前年时跨年，切到新年并选中今天。
        case switchYear(Int)
        /// 同年跨日且仍选中旧的今天时，推进到新的今天。
        case advanceToday(Date)
        /// 浏览历史年份或手选日期时，刷新数据并恢复原选择。
        case refreshKeepingSelection
    }
    let action: Action

    /// 跨日时只推进仍在跟随“今天”的选择；浏览历史年份或手选日期时保留用户位置。
    static func resolve(
        old: Date, new: Date,
        requestedYear: Int?, selectedDay: Date?,
        calendar: Calendar
    ) -> ReferenceDateAdvanceDecision {
        if !ListeningStatisticsView.shouldAdvanceReferenceDate(old: old, new: new, calendar: calendar) {
            return .init(action: .noop)
        }
        let oldYear = calendar.component(.year, from: old)
        let newYear = calendar.component(.year, from: new)
        if requestedYear != oldYear {
            return .init(action: .refreshKeepingSelection)
        }
        if newYear != oldYear {
            return .init(action: .switchYear(newYear))
        }
        let followingToday = selectedDay.map { calendar.isDate($0, inSameDayAs: old) } ?? false
        if followingToday {
            return .init(action: .advanceToday(new))
        }
        return .init(action: .refreshKeepingSelection)
    }
}


/// 跟踪删除确认与执行结果，确保弹窗身份和实际删除的会话一致。
enum DeleteRequestState: Sendable, Equatable {
    case idle
    case pendingConfirm(sessionIDs: [String])
    case deleting(sessionIDs: [String])
    case applied(sessionIDs: [String])
    case noop(sessionIDs: [String])
    case blocked(message: String)     // 当前播放保护，可重试
    case failed(message: String)

    /// 将服务结果映射为终态；服务不可用时返回失败。
    static func fromOutcome(sessionIDs: [String], outcome: SessionDeletionOutcome?) -> DeleteRequestState {
        guard let outcome else { return .failed(message: "删除不可用，请稍后重试") }
        switch outcome.status {
        case .applied: return .applied(sessionIDs: sessionIDs)
        case .noop: return .noop(sessionIDs: sessionIDs)
        case .blocked: return .blocked(message: "所选记录中有当前播放会话，本次未删除任何记录。请结束当前播放后重试")
        case .failed: return .failed(message: outcome.diagnostics ?? "删除失败，请重试")
        }
    }

    /// 删除成功或记录已不存在时仍主动刷新，避免依赖通知及时到达。
    var shouldReload: Bool {
        switch self {
        case .applied, .noop: return true
        default: return false
        }
    }

    var errorMessage: String? {
        switch self {
        case .blocked(let m), .failed(let m): return m
        default: return nil
        }
    }

    /// 阻止或失败时保留本次选择，允许重试。
    var isRetryableError: Bool {
        switch self {
        case .blocked, .failed: return true
        default: return false
        }
    }


    /// 仅有效会话标识可进入删除确认。
    static func beginConfirmation(forSessionIDs sessionIDs: [String]?) -> (state: DeleteRequestState, shouldShowDialog: Bool) {
        guard let ids = sessionIDs, !ids.isEmpty,
              ids.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              Set(ids).count == ids.count else {
            return (.failed(message: "所选记录标识无效或重复，无法删除"), false)
        }
        return (.pendingConfirm(sessionIDs: ids.sorted()), true)
    }

    /// 确认目标必须与当前待确认会话一致。
    static func confirmMatch(state: DeleteRequestState, sessionIDs: [String]) -> Bool {
        guard case .pendingConfirm(let stateIDs) = state,
              !sessionIDs.isEmpty, Set(sessionIDs).count == sessionIDs.count,
              stateIDs == sessionIDs.sorted() else { return false }
        return true
    }

    /// 弹窗关闭只取消待确认请求，保留已开始的删除。
    static func shouldCancelOnDismiss(state: DeleteRequestState, isPresented: Bool) -> Bool {
        if !isPresented, case .pendingConfirm = state { return true }
        return false
    }
}


/// 选择窗口内最近活动的作品；同分时按开始时间、会话标识与作品标识稳定排序。
enum SummaryFeaturedSelector {
    /// - Returns: (workID, title, circle, artworkURL)，无记录全 nil；空字符串降级 nil。
    static func select(from records: [ListeningSessionRecord])
        -> (workID: Int?, title: String?, circle: String?, artwork: String?) {
        let sorted = records.sorted { a, b in
            if a.lastActiveAt != b.lastActiveAt {
                return a.lastActiveAt > b.lastActiveAt
            }
            if a.startedAt != b.startedAt {
                return a.startedAt > b.startedAt
            }
            let aNonEmpty = !a.sessionID.isEmpty
            let bNonEmpty = !b.sessionID.isEmpty
            if aNonEmpty != bNonEmpty {
                return aNonEmpty
            }
            if aNonEmpty, a.sessionID != b.sessionID {
                return a.sessionID < b.sessionID
            }
            return a.workID < b.workID
        }
        guard let featured = sorted.first else {
            return (nil, nil, nil, nil)
        }
        return (
            workID: featured.workID,
            title: featured.workTitle.isEmpty ? nil : featured.workTitle,
            circle: featured.circleName.isEmpty ? nil : featured.circleName,
            artwork: featured.artworkURL.isEmpty ? nil : featured.artworkURL
        )
    }

    /// 按代表作品解析完整 RJ 番号，依次检查会话记录 `sourceID`、元数据快照与 ID 兜底。
    static func resolvedSourceCode(
        featuredWorkID: Int?,
        records: [ListeningSessionRecord],
        snapshotMetadata: WorkTasteMetadata? = nil
    ) -> String? {
        guard let featuredWorkID else { return nil }
        let recordSource = records
            .first(where: { $0.workID == featuredWorkID && !$0.sourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?
            .sourceID
        let rawSource = recordSource ?? snapshotMetadata?.sourceID ?? ""
        if featuredWorkID < 0 && rawSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nil
        }
        return ContinueListeningSection.formattedSourceCode(workID: featuredWorkID, sourceID: rawSource)
    }
}

/// 画像摘要缓存键，用于过滤热力图点选与无变化轮询。
private struct TasteDigestKey: Equatable, Sendable {
    let sessionCount: Int
    let totalListenSeconds: Int
    let latestUpdatedAt: TimeInterval
    let firstSessionID: String
    let lastSessionID: String
    let referenceDayStart: TimeInterval
    let metadataRevision: Int
}

/// 缓存统计页画像与全天作息的聚合结果。
private struct CachedTasteDigest: Equatable, Sendable {
    let key: TasteDigestKey
    let topVas: [TasteEntityScore]
    let topCircles: [TasteEntityScore]
    let topDimensions: [TasteDimensionScore]
    let lateNight: LateNightReport

    static func compute(key: TasteDigestKey,
                        sessions: [ListeningSessionRecord],
                        metadata: [WorkTasteMetadata],
                        referenceDay: Date) -> CachedTasteDigest {
        let weighted = TasteProfileScore.weightedSecondsByWork(
            sessions: sessions,
            minimumWorkSeconds: TasteProfileWeights.radarMinimumWorkListeningSeconds,
            referenceDate: referenceDay
        )
        let activeDaysByWork = TasteProfileScore.activeDaysByWork(sessions: sessions)
        let topVas = Array(TasteProfileScore.vaScores(weightedSeconds: weighted,
                                                      metadata: metadata,
                                                      activeDaysByWork: activeDaysByWork).prefix(1))
        let topCircles = Array(TasteProfileScore.circleScores(weightedSeconds: weighted,
                                                              metadata: metadata,
                                                              activeDaysByWork: activeDaysByWork).prefix(1))
        let lateNight = TasteProfileScore.lateNightReport(sessions: sessions, metadata: metadata)
        let topDimensions = Array(
            TasteProfileScore.dimensionScores(weightedSeconds: weighted, metadata: metadata)
                .filter { $0.intensity > 0 }
                .sorted { lhs, rhs in
                    if lhs.intensity != rhs.intensity { return lhs.intensity > rhs.intensity }
                    return lhs.totalSeconds > rhs.totalSeconds
                }
                .prefix(3)
        )
        return CachedTasteDigest(
            key: key,
            topVas: topVas,
            topCircles: topCircles,
            topDimensions: topDimensions,
            lateNight: lateNight
        )
    }
}
