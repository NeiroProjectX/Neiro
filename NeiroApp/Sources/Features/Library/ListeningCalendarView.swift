import SwiftUI

/// 加载选中年份及上一年的收听会话，供日历与跨年比较使用。
/// 每次加载或取消均递增代次，并在异步返回后校验取消状态，防止旧结果覆盖当前年份。
@Observable @MainActor
final class CalendarSessionLoader {

    /// 隔离当前年展示记录与跨年比较记录，避免上一年的会话混入当前时间线。
    struct FetchResult: Equatable {
        let year: Int
        let currentRecords: [ListeningSessionRecord]
        let comparisonRecords: [ListeningSessionRecord]
    }

    /// 区分空结果与失败，并为无数据结果保留请求年份。
    enum LoadState: Equatable {
        case idle
        case loading
        case loaded(FetchResult)
        case empty(Int)
        case error(PlaybackPersistenceError)
    }

    typealias YearFetch = @Sendable (Int) async -> Result<[ListeningSessionRecord], PlaybackPersistenceError>

    private(set) var state: LoadState = .idle

    private(set) var generation: Int = 0

    private var fetchTask: Task<Void, Never>?

    /// 加载选中年及上一年，并使旧请求失效。
    func fetch(year: Int, using fetch: @escaping YearFetch) {
        fetchTask?.cancel()
        generation += 1
        let gen = generation
        state = .loading
        fetchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let cur = await fetch(year)
            guard !Task.isCancelled, gen == self.generation else { return }
            let prev = await fetch(year - 1)
            guard !Task.isCancelled, gen == self.generation else { return }
            switch (cur, prev) {
            case (.success(let c), .success(let p)):
                if c.isEmpty {
                    self.state = .empty(year)
                } else {
                    self.state = .loaded(.init(year: year, currentRecords: c, comparisonRecords: c + p))
                }
            case (.failure(let e), _):
                self.state = .error(e)
            case (.success, .failure(let e)):
                self.state = .error(e)
            }
        }
    }

    /// 取消并失效在途请求，避免页面离开后更新状态。
    func cancel(preservingCompletedState: Bool = false) {
        fetchTask?.cancel()
        generation += 1
        if !preservingCompletedState || state == .loading {
            state = .idle
        }
    }

    func awaitFetchCompletion() async {
        await fetchTask?.value
    }

    /// 将指定年份标记为空，保留该年份作为请求身份。
    func markEmpty(_ year: Int) {
        state = .empty(year)
    }

    func markError(_ error: PlaybackPersistenceError) {
        state = .error(error)
    }
}

/// 展示按年份组织的热力图、会话时间线与跨年比较。
/// 请求年份独立于已加载年份，保证加载中和空结果时仍能正确高亮与重试。
struct ListeningCalendarView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.playbackPersistenceStore) private var store

    @State private var viewModel: ListeningCalendarViewModel
    @State private var loader = CalendarSessionLoader()
    @State private var heatmapWidth: CGFloat = 0
    @State private var storeYears: [Int] = []
    @State private var initializationGeneration = 0
    @State private var didLoadFixture = false
    /// 用户请求年份（唯一请求身份），驱动年份选择器高亮 + retry。
    @State private var requestedYear: Int?
    @State private var currentRecords: [ListeningSessionRecord] = []
    @State private var comparisonRecords: [ListeningSessionRecord] = []
    private let fixtureRecords: [ListeningSessionRecord]?
    private let calendar: Calendar
    private let referenceDate: Date

    init(calendar: Calendar = .current, referenceDate: Date = Date()) {
        self.calendar = calendar
        self.referenceDate = referenceDate
        self.fixtureRecords = nil
        self._viewModel = State(initialValue: ListeningCalendarViewModel(calendar: calendar, referenceDate: referenceDate))
    }

    /// 使用固定参考日期与注入记录构建页面，使预览和测试不依赖存储或当前时间。
    init(viewModel: ListeningCalendarViewModel,
         records: [ListeningSessionRecord],
         referenceDate: Date = Date(timeIntervalSince1970: 0)) {
        self.calendar = viewModel.calendarForView
        self.referenceDate = referenceDate
        self.fixtureRecords = records
        self._viewModel = State(initialValue: viewModel)
    }

    private var fetchStatus: FetchStatus {
        switch loader.state {
        case .idle: return .idle
        case .loading: return .loading
        case .loaded: return .content
        case .empty(_): return .empty
        case .error(let e): return .error(errorMessage(e))
        }
    }

    enum FetchStatus: Equatable {
        case idle
        case loading
        case content
        case empty
        case error(String)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
                if !storeYears.isEmpty {
                    yearPicker
                }
                heatmapSection
                    .onPreferenceChange(HeatmapWidthKey.self) { heatmapWidth = $0 }
                if fetchStatus == .content {
                    comparisonSection
                    timelineSection
                }
            }
            .padding(.horizontal, 20)
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .transparentHeader(.secondary, NeiroLocalization.string("收听日历")) { dismiss() }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .task {
            guard case .idle = loader.state else { return }
            if let fixture = fixtureRecords {
                guard !didLoadFixture else { return }
                didLoadFixture = true
                currentRecords = fixture
                comparisonRecords = fixture
                viewModel.load(records: fixture)
                storeYears = viewModel.availableYears
                requestedYear = viewModel.selectedYear
            } else {
                await initializeFromStore()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .playbackDataCleared)) { _ in
            // 同步使旧请求失效后再异步初始化，避免旧结果回写。
            if fixtureRecords == nil {
                loader.cancel()
                Task { await initializeFromStore() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AccountStorageScope.didSwitchNotification)) { _ in
            if fixtureRecords == nil {
                loader.cancel()
                Task { await initializeFromStore() }
            }
        }
        .onChange(of: loader.state) { _, newState in
            switch newState {
            case .loaded(let result):
                currentRecords = result.currentRecords
                comparisonRecords = result.comparisonRecords
                viewModel.load(records: result.currentRecords)
                viewModel.selectYear(result.year, records: result.currentRecords)
                requestedYear = result.year
            case .empty(let year):
                // 无数据年份仍以 requestedYear 驱动高亮与热力图，避免回退到上一年内容。
                currentRecords = []
                comparisonRecords = []
                viewModel.load(records: [])
                viewModel.selectYear(year, records: [])
                requestedYear = year
            default:
                break
            }
        }
        .onDisappear {
            loader.cancel(preservingCompletedState: true)
        }
    }


    private func initializeFromStore() async {
        initializationGeneration += 1
        let generation = initializationGeneration
        let preservedYear = requestedYear
        let yearsResult = await store?.availableSessionYears(referenceDate: referenceDate, calendar: calendar) ?? .failure(.unavailable)
        guard !Task.isCancelled, generation == initializationGeneration else { return }
        switch yearsResult {
        case .success(let years):
            storeYears = years
            if let firstYear = years.first {
                let year = preservedYear.flatMap { years.contains($0) ? $0 : nil } ?? firstYear
                requestedYear = year
                loader.fetch(year: year, using: makeStoreFetch())
            } else {
                let currentYear = calendar.component(.year, from: referenceDate)
                storeYears = [currentYear]
                requestedYear = currentYear
                loader.markEmpty(currentYear)
            }
        case .failure(let err):
            loader.markError(err)
        }
    }

    /// 构造只捕获存储 actor 的可发送闭包，避免实例方法隐式捕获整个视图。
    private func makeStoreFetch() -> CalendarSessionLoader.YearFetch {
        let store = self.store
        return { year in
            await store?.fetchSessions(statisticalDayPrefix: "\(year)-", offset: 0, limit: 10000) ?? .failure(.unavailable)
        }
    }

    private func errorMessage(_ err: PlaybackPersistenceError) -> String {
        switch err {
        case .unavailable: return "本地数据库不可用"
        case .fetchFailed(let msg): return "读取失败：\(msg)"
        }
    }

    private func onSelectYear(_ year: Int) {
        initializationGeneration += 1
        requestedYear = year
        loader.fetch(year: year, using: makeStoreFetch())
    }

    /// 错误重试：重新 fetch 当前请求年（以 requestedYear 为准，非 ViewModel 旧 selectedYear）。
    private func retry() {
        if let year = requestedYear {
            loader.fetch(year: year, using: makeStoreFetch())
        } else {
            Task { await initializeFromStore() }
        }
    }


    private var heatmapColumns: Int {
        let width = heatmapWidth > 0 ? heatmapWidth : 350
        return dynamicTypeSize.isAccessibilitySize ? 1 : HeatMapGrid.columnCount(forAvailableWidth: width)
    }


    private var yearPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(storeYears, id: \.self) { year in
                    let selected = requestedYear == year
                    Button {
                        onSelectYear(year)
                    } label: {
                        Text(String(year) + "年")
                            .neiroSelection(isSelected: selected, compact: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(String(year) + "年"))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }


    @ViewBuilder
    private var heatmapSection: some View {
        let isHeatmapLoading: Bool = switch fetchStatus {
        case .idle, .loading: true
        case .empty, .error, .content: false
        }
        NeiroSkeletonCrossfade(isLoading: isHeatmapLoading) {
            heatmapLoading
        } content: {
            switch fetchStatus {
            case .idle, .loading:
                EmptyView()
            case .empty:
                heatmapEmpty
            case .error(let msg):
                heatmapError(msg)
            case .content:
                if let year = requestedYear ?? viewModel.selectedYear {
                    HeatMapGrid(
                        columns: heatmapColumns,
                        year: year,
                        dayStats: viewModel.dayStats,
                        calendar: viewModel.calendarForView,
                        selectedDay: viewModel.selectedDay,
                        onSelectDay: { day in viewModel.selectDay(day, records: comparisonRecords) }
                    )
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(key: HeatmapWidthKey.self, value: proxy.size.width)
                        }
                    )
                }
            }
        }
    }

    private var heatmapLoading: some View {
        VStack(spacing: 16) {
            StatsCardSkeleton(showHeatmapGrid: true)
            PlaybackHistorySkeleton(count: 3, horizontalPadding: 0)
        }
        .padding(.vertical, 8)
    }

    private var heatmapEmpty: some View {
        VStack(spacing: 12) {
            Image(systemName: "calendar.badge.exclamationmark")
                .font(.system(size: 40))
                .foregroundStyle(NeiroTheme.textTertiary)
            Text("本年无收听记录")
                .font(.body.weight(.medium))
                .foregroundStyle(NeiroTheme.textSecondary)
            Text("收听作品后，热力图会显示收听强度")
                .font(.caption)
                .foregroundStyle(NeiroTheme.textTertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    private func heatmapError(_ msg: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40))
                .foregroundStyle(NeiroTheme.accentText)
            Text("统计读取失败")
                .font(.body.weight(.medium))
                .foregroundStyle(NeiroTheme.textSecondary)
            Text(msg)
                .font(.caption)
                .foregroundStyle(NeiroTheme.textTertiary)
            Button("重试") {
                retry()
            }
            .buttonStyle(NeiroTextActionStyle())
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }


    private var comparisonSection: some View {
        ComparisonCard(
            comparison: viewModel.comparison,
            granularity: Binding(
                get: { viewModel.granularity },
                set: { viewModel.setGranularity($0, records: comparisonRecords) }
            )
        )
    }


    @ViewBuilder
    private var timelineSection: some View {
        if !viewModel.timeline.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("时间线")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .padding(.horizontal, 4)
                LazyVStack(spacing: 0) {
                    ForEach(Array(viewModel.timeline.enumerated()), id: \.offset) { idx, session in
                        TimelineRow(session: session)
                        if idx < viewModel.timeline.count - 1 {
                            Divider().padding(.leading, 60)
                        }
                    }
                }
                .neiroCardSurface(cornerRadius: 12)
            }
        }
    }
}


/// 用于 GeometryReader 将热力图容器宽度回传给父 View。
private struct HeatmapWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}


#if DEBUG
extension ListeningCalendarView {
    /// 仅供 DEBUG 预览使用的固定记录。
    static func makePreviewFixture() -> (ListeningCalendarViewModel, [ListeningSessionRecord]) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        cal.firstWeekday = 1
        let ref = Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 7, day: 15))!

        let records: [ListeningSessionRecord] = [
            .fixture(workID: 1, startedAt: dayDate(2026, 1, 15, 12), endedAt: dayDate(2026, 1, 15, 12, 35), listenSeconds: 2100, trackCount: 3, isClosed: true, statisticalDay: "2026-01-15", workTitle: "夜の祈り", circleName: "月の杜", trackTitle: "第3夜"),
            .fixture(workID: 1, startedAt: dayDate(2026, 1, 15, 13), endedAt: dayDate(2026, 1, 15, 13, 10), listenSeconds: 600, trackCount: 1, isClosed: true, statisticalDay: "2026-01-15"),
            .fixture(workID: 2, startedAt: dayDate(2026, 2, 20, 22), endedAt: dayDate(2026, 2, 20, 23), listenSeconds: 3600, trackCount: 5, isClosed: true, statisticalDay: "2026-02-20", workTitle: "雨音と本", circleName: "静かな夜に", trackTitle: "Chapter 5", completed: true),
            .fixture(workID: 3, startedAt: dayDate(2026, 3, 10, 9), endedAt: nil, listenSeconds: 900, trackCount: 2, isClosed: false, statisticalDay: "2026-03-10", workTitle: "朝の瞑想", circleName: "光の道", trackTitle: "Track 2"),
            .fixture(workID: 1, startedAt: dayDate(2026, 6, 1, 14), endedAt: dayDate(2026, 6, 1, 15, 30), listenSeconds: 5400, trackCount: 8, isClosed: true, statisticalDay: "2026-06-01", workTitle: "夜の祈り", circleName: "月の杜", trackTitle: "第8夜", completed: true),
        ]
        let vm = ListeningCalendarViewModel(calendar: cal, referenceDate: ref)
        return (vm, records)
    }

    private static func dayDate(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0) -> Date {
        var c = DateComponents()
        c.year = y; c.month = m; c.day = d; c.hour = h; c.minute = mi
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal.date(from: c)!
    }
}

private extension ListeningSessionRecord {
    static func fixture(workID: Int, startedAt: Date, endedAt: Date? = nil,
                        listenSeconds: Double = 0, trackCount: Int = 0,
                        isClosed: Bool = false, statisticalDay: String = "",
                        workTitle: String = "", circleName: String = "",
                        trackTitle: String = "", completed: Bool = false) -> Self {
        Self(sessionID: UUID().uuidString, workID: workID, trackHash: nil,
             trackTitle: trackTitle, startedAt: startedAt, endedAt: endedAt,
             listenSeconds: listenSeconds, isClosed: isClosed, revision: 0,
             createdAt: startedAt, updatedAt: endedAt ?? startedAt,
             workTitle: workTitle, circleName: circleName, sourceID: "",
             lastActiveAt: endedAt ?? startedAt, trackCount: trackCount,
             completed: completed, statisticalDay: statisticalDay, artworkURL: "")
    }

    private init(sessionID: String, workID: Int, trackHash: String?, trackTitle: String,
                 startedAt: Date, endedAt: Date?, listenSeconds: Double, isClosed: Bool,
                 revision: Int, createdAt: Date, updatedAt: Date, workTitle: String,
                 circleName: String, sourceID: String, lastActiveAt: Date, trackCount: Int,
                 completed: Bool, statisticalDay: String, artworkURL: String) {
        self.sessionID = sessionID; self.workID = workID; self.trackHash = trackHash
        self.trackTitle = trackTitle; self.startedAt = startedAt; self.endedAt = endedAt
        self.listenSeconds = listenSeconds; self.isClosed = isClosed; self.revision = revision
        self.createdAt = createdAt; self.updatedAt = updatedAt; self.workTitle = workTitle
        self.circleName = circleName; self.sourceID = sourceID; self.lastActiveAt = lastActiveAt
        self.trackCount = trackCount; self.completed = completed
        self.statisticalDay = statisticalDay; self.artworkURL = artworkURL
    }
}

#Preview {
    let (vm, records) = ListeningCalendarView.makePreviewFixture()
    NavigationStack {
        ListeningCalendarView(viewModel: vm, records: records)
    }
}
#endif
