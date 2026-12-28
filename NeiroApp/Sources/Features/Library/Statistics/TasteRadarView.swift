import SwiftUI

// MARK: - 传统和色与维度扩展

extension TasteQuadrant {
    /// 四象限传统和色
    var traditionalColor: Color {
        switch self {
        case .acoustic:   return Color(red: 0x33/255.0, green: 0xA6/255.0, blue: 0xB8/255.0) // 浅葱
        case .functional: return Color(red: 0xFF/255.0, green: 0xB1/255.0, blue: 0x1B/255.0) // 山吹
        case .dynamic:    return Color(red: 0x8A/255.0, green: 0x6B/255.0, blue: 0xBE/255.0) // 藤紫
        case .archetype:  return Color(red: 0xE8/255.0, green: 0x7A/255.0, blue: 0x90/255.0) // 薄红
        }
    }
}

extension TasteDimension {
    /// 18 维度短标题（用于多语言键）
    var axisTitle: String {
        NeiroLocalization.string(nameKey)
    }

    /// 18 维度和色（用于华夫饼图）
    var traditionalColor: Color {
        switch self {
        // 声学 4 维
        case .earCleaning:        return Color(red: 0x2E/255.0, green: 0xA9/255.0, blue: 0xDF/255.0) // 露草
        case .earLicking:         return Color(red: 0x33/255.0, green: 0xA6/255.0, blue: 0xB8/255.0) // 浅葱
        case .whisperBreath:      return Color(red: 0x66/255.0, green: 0xBA/255.0, blue: 0xB7/255.0) // 水浅葱
        case .manipulation:       return Color(red: 0x51/255.0, green: 0x71/255.0, blue: 0xA5/255.0) // 群青
        // 功能 4 维
        case .guidance:           return Color(red: 0xFF/255.0, green: 0xB1/255.0, blue: 0x1B/255.0) // 山吹
        case .hypnosisMind:       return Color(red: 0xF3/255.0, green: 0xC1/255.0, blue: 0x3A/255.0) // 黄檗
        case .tabooImmoral:       return Color(red: 0xCA/255.0, green: 0x69/255.0, blue: 0x24/255.0) // 琥珀
        case .yuriAffection:      return Color(red: 0xFC/255.0, green: 0x9F/255.0, blue: 0x4D/255.0) // 萱草
        // 攻防 4 维
        case .femaleSubmission:   return Color(red: 0x8F/255.0, green: 0x77/255.0, blue: 0xB5/255.0) // 紫苑
        case .verbalMasochism:    return Color(red: 0x6F/255.0, green: 0x33/255.0, blue: 0x81/255.0) // 菖蒲
        case .forcedDrain:        return Color(red: 0x89/255.0, green: 0x5B/255.0, blue: 0x8A/255.0) // 古代紫
        case .yandereObsession:   return Color(red: 0x8A/255.0, green: 0x6B/255.0, blue: 0xBE/255.0) // 藤紫
        // 人设 6 维
        case .pureLove:           return Color(red: 0xF4/255.0, green: 0xA7/255.0, blue: 0xB9/255.0) // 桜色 (调谐)
        case .gentleHealing:      return Color(red: 0xDC/255.0, green: 0x9F/255.0, blue: 0xB4/255.0) // 抚子
        case .maternalAffection:  return Color(red: 0xE1/255.0, green: 0x6B/255.0, blue: 0x8C/255.0) // 红梅
        case .childhoodMaiden:    return Color(red: 0xE8/255.0, green: 0x7A/255.0, blue: 0x90/255.0) // 薄红
        case .devotedServant:     return Color(red: 0xF4/255.0, green: 0xA7/255.0, blue: 0xB9/255.0) // 一斥染
        case .nobleLady:          return Color(red: 0xBF/255.0, green: 0x67/255.0, blue: 0x66/255.0) // 长春
        }
    }

    /// 适配浅/深色背景的可读和色（浅色白底适度加深明度，深色背景保留通透传统和色）。
    func traditionalTextColor(for colorScheme: ColorScheme) -> Color {
        guard colorScheme == .light else { return traditionalColor }
        switch self {
        case .earCleaning:        return Color(red: 0x18/255.0, green: 0x7A/255.0, blue: 0xA8/255.0)
        case .earLicking:         return Color(red: 0x1B/255.0, green: 0x72/255.0, blue: 0x80/255.0)
        case .whisperBreath:      return Color(red: 0x25/255.0, green: 0x7D/255.0, blue: 0x73/255.0)
        case .manipulation:       return Color(red: 0x38/255.0, green: 0x54/255.0, blue: 0x84/255.0)
        case .guidance:           return Color(red: 0xB3/255.0, green: 0x71/255.0, blue: 0x00/255.0)
        case .hypnosisMind:       return Color(red: 0xA6/255.0, green: 0x79/255.0, blue: 0x0A/255.0)
        case .tabooImmoral:       return Color(red: 0x9E/255.0, green: 0x4E/255.0, blue: 0x14/255.0)
        case .yuriAffection:      return Color(red: 0xBE/255.0, green: 0x67/255.0, blue: 0x18/255.0)
        case .femaleSubmission:   return Color(red: 0x65/255.0, green: 0x4E/255.0, blue: 0x8D/255.0)
        case .verbalMasochism:    return Color(red: 0x5B/255.0, green: 0x26/255.0, blue: 0x6C/255.0)
        case .forcedDrain:        return Color(red: 0x6D/255.0, green: 0x42/255.0, blue: 0x6F/255.0)
        case .yandereObsession:   return Color(red: 0x62/255.0, green: 0x46/255.0, blue: 0x99/255.0)
        case .pureLove:           return Color(red: 0xB5/255.0, green: 0x47/255.0, blue: 0x66/255.0)
        case .gentleHealing:      return Color(red: 0xA6/255.0, green: 0x54/255.0, blue: 0x70/255.0)
        case .maternalAffection:  return Color(red: 0xB2/255.0, green: 0x3D/255.0, blue: 0x5D/255.0)
        case .childhoodMaiden:    return Color(red: 0xB5/255.0, green: 0x45/255.0, blue: 0x5D/255.0)
        case .devotedServant:     return Color(red: 0xB5/255.0, green: 0x47/255.0, blue: 0x66/255.0)
        case .nobleLady:          return Color(red: 0x94/255.0, green: 0x44/255.0, blue: 0x44/255.0)
        }
    }

    /// 入口卡 Top 3 维度进度条填充比例：保留未填满留白，避免如 `18%` 的低占比被视觉拉伸成 `100%` 满条。
    static func entryBarFraction(_ intensity: Double, topIntensity: Double) -> Double {
        guard intensity.isFinite, intensity > 0, topIntensity.isFinite, topIntensity > 0 else { return 0 }
        let ceiling = max(topIntensity / 0.68, 0.34)
        return min(0.84, max(0.08, intensity / ceiling))
    }
}

// MARK: - 癖好雷达图谱视图

struct TasteRadarView: View {
    var initialSessions: [ListeningSessionRecord] = []
    var initialMetadata: [WorkTasteMetadata] = []
    var targetYear: Int? = nil

    @Environment(\.playbackPersistenceStore) private var persistenceStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.asmrAPI) private var api
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(AppearanceSettings.self) private var appearance

    @State private var sessions: [ListeningSessionRecord] = []
    @State private var metadata: [WorkTasteMetadata] = []
    @State private var didReceiveClear = false
    /// 标记当前已持有来自存储、账户切换或删除通知的权威数据；结果为空时保持空态而不回退初始参数。
    @State private var hasAuthoritativeStoreData = false
    @State private var loadGeneration: UInt64 = 0
    @State private var selectedDimension: TasteDimension = .earCleaning
    @State private var selectedTag: TasteTagScore?
    @State private var selectedVa: TasteEntityScore?
    @State private var selectedCircle: TasteEntityScore?
    @State private var selectedWorkID: Int?
    /// 画像聚合快照；nil 表示尚未计算或已失效。
    @State private var snapshot: ProfileSnapshot?

    /// 视图模式：玉玦罗盘与华夫饼图
    enum ChartViewMode: Int {
        case arc = 0
        case waffle = 1
    }
    @State private var chartMode: ChartViewMode = .arc

    /// 华夫饼矩阵总格数（20 列 × 20 行）
    private static let waffleTotalBlocks: Int = 400
    /// 华夫饼列数；与 `waffleTotalBlocks` 必须同为「列 × 行」的完全平方关系。
    private static let waffleColumnCount: Int = 20

    /// 计算玉玦相对峰值阶梯比例，结合幅值权重与名次几何衰减。
    nonisolated static func ladderFraction(_ intensity: Double, topIntensity: Double, rank: Int = 1) -> Double {
        guard topIntensity > 0, intensity > 0 else { return Self.ladderFloorFraction }
        if rank <= 1 { return 1.0 }
        let relative = min(1.0, intensity / topIntensity)
        let rankDecay = pow(Self.ladderRankDecayBase, Double(rank - 1))
        let amplitudeWeight = 0.5 + 0.5 * relative
        return max(Self.ladderFloorFraction, rankDecay * amplitudeWeight)
    }

    /// 弧长可视下限：任何被统计到的维度都保有一段起始弧，避免退化成完全没有弧。
    nonisolated private static let ladderFloorFraction: Double = 0.06

    /// 相邻名次之间的几何衰减基数。
    nonisolated private static let ladderRankDecayBase: Double = 0.86

    private var effectiveSessions: [ListeningSessionRecord] {
        if didReceiveClear { return [] }
        if hasAuthoritativeStoreData { return sessions }
        return sessions.isEmpty ? initialSessions : sessions
    }

    private var effectiveMetadata: [WorkTasteMetadata] {
        if didReceiveClear { return [] }
        if hasAuthoritativeStoreData { return metadata }
        return metadata.isEmpty ? initialMetadata : metadata
    }

    private var weightedSeconds: [Int: Double] { profile.weightedSeconds }

    private var hasRadarData: Bool {
        dimensionScores.contains { $0.totalSeconds > 0 }
            || !topVas.isEmpty
            || !topCircles.isEmpty
            || !topTags.isEmpty
    }

    /// 新鲜度衰减的参照时刻；固定到「今天零点」，避免同一会话内的秒级漂移。
    private var referenceDate: Date {
        Calendar.current.startOfDay(for: Date())
    }

    /// 画像聚合快照，缓存画像计算结果以避免重复计算。
    struct ProfileSnapshot: Sendable {
        let referenceDate: Date
        let inputSignature: Int
        let weightedSeconds: [Int: Double]
        let activeDaysByWork: [Int: Int]
        let dimensionScores: [TasteDimensionScore]
        let dimensionScoreMap: [TasteDimension: TasteDimensionScore]
        let coveredDimensionCount: Int
        let coveredWorkCount: Int
        let topVas: [TasteEntityScore]
        let topCircles: [TasteEntityScore]
        let topTags: [TasteTagScore]

        private static func computeSignature(
            sessions: [ListeningSessionRecord],
            metadata: [WorkTasteMetadata]
        ) -> Int {
            var hasher = Hasher()
            hasher.combine(sessions.count)
            for s in sessions {
                hasher.combine(s.sessionID)
                hasher.combine(s.listenSeconds.bitPattern)
            }
            hasher.combine(metadata.count)
            for m in metadata {
                hasher.combine(m.workID)
                hasher.combine(m.title)
                hasher.combine(m.tags.count)
            }
            return hasher.finalize()
        }

        init(sessions: [ListeningSessionRecord],
             metadata: [WorkTasteMetadata],
             referenceDate: Date) {
            self.referenceDate = referenceDate
            inputSignature = Self.computeSignature(sessions: sessions, metadata: metadata)
            // 应用新鲜度时间衰减加权
            let weighted = TasteProfileScore.weightedSecondsByWork(
                sessions: sessions,
                minimumWorkSeconds: TasteProfileWeights.radarMinimumWorkListeningSeconds,
                referenceDate: referenceDate
            )
            let activeDays = TasteProfileScore.activeDaysByWork(sessions: sessions)
            let dimensions = TasteProfileScore.dimensionScores(weightedSeconds: weighted,
                                                               metadata: metadata)
            weightedSeconds = weighted
            activeDaysByWork = activeDays
            dimensionScores = dimensions
            dimensionScoreMap = Dictionary(uniqueKeysWithValues: dimensions.map { ($0.dimension, $0) })
            coveredDimensionCount = dimensions.filter { $0.totalSeconds > 0 }.count
            // 统计覆盖任一维度的作品总数
            coveredWorkCount = metadata.filter { record in
                guard (weighted[record.workID] ?? 0) > 0, !record.tags.isEmpty else { return false }
                return record.tags.contains { TasteProfileScore.matchesAnyDimension(tagName: $0.name) }
            }.count
            topVas = Array(TasteProfileScore.vaScores(weightedSeconds: weighted,
                                                      metadata: metadata,
                                                      activeDaysByWork: activeDays).prefix(10))
            // 社团与声优共用同一套复合多因子口径（时长 × 广度 × 粘性），
            // 因此两个榜的"占比"是可横向比较的。
            topCircles = Array(TasteProfileScore.circleScores(weightedSeconds: weighted,
                                                              metadata: metadata,
                                                              activeDaysByWork: activeDays).prefix(10))
            topTags = TasteProfileScore.tagScores(
                weightedSeconds: weighted,
                metadata: metadata,
                limit: 20,
                filterStopWords: true,
                onlyTasteDimensions: true,
                activeDaysByWork: activeDays
            )
        }

        /// 快照是否仍覆盖当前输入；内容签名变化说明输入已更新，需要重建。
        func coversInput(sessions: [ListeningSessionRecord], metadata: [WorkTasteMetadata]) -> Bool {
            inputSignature == Self.computeSignature(sessions: sessions, metadata: metadata)
        }
    }

    /// 当前快照；优先使用后台聚合写入 `@State` 的结果，仅在未缓存或输入已变时兜底计算。
    private var profile: ProfileSnapshot {
        if let snapshot,
           snapshot.referenceDate == referenceDate,
           snapshot.coversInput(sessions: effectiveSessions, metadata: effectiveMetadata) {
            return snapshot
        }
        return ProfileSnapshot(sessions: effectiveSessions,
                               metadata: effectiveMetadata,
                               referenceDate: referenceDate)
    }

    /// 把重建结果固化进 `@State`，避免每帧重算。
    private func refreshSnapshot() {
        snapshot = ProfileSnapshot(sessions: effectiveSessions,
                                   metadata: effectiveMetadata,
                                   referenceDate: referenceDate)
    }

    private var dimensionScores: [TasteDimensionScore] { profile.dimensionScores }

    private var dimensionScoreMap: [TasteDimension: TasteDimensionScore] { profile.dimensionScoreMap }

    private var dimensionTotalCount: Int { profile.dimensionScores.count }

    private var coveredDimensionCount: Int { profile.coveredDimensionCount }

    private var coveredWorkCount: Int { profile.coveredWorkCount }

    private var topVas: [TasteEntityScore] { profile.topVas }
    private var topCircles: [TasteEntityScore] { profile.topCircles }

    private var topTags: [TasteTagScore] { profile.topTags }

    private var worksForSelectedDimension: [WorkTasteMetadata] {
        effectiveMetadata.filter { record in
            guard (weightedSeconds[record.workID] ?? 0) > 0 else { return false }
            return record.tags.contains { TasteProfileScore.matches(selectedDimension, tagName: $0.name) }
        }
        .sorted { lhs, rhs in
            (weightedSeconds[lhs.workID] ?? 0) > (weightedSeconds[rhs.workID] ?? 0)
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)

                NeiroSkeletonCrossfade(isLoading: snapshot == nil) {
                    TasteRadarSkeleton(showsWaffle: chartMode == .waffle)
                } content: {
                    if snapshot != nil {
                        if hasRadarData {
                            VStack(spacing: 24) {
                                chartCard

                                dimensionTopWorksSection

                                vaRankingSection

                                circleRankingSection

                                xpTagChipsSection
                            }
                        } else {
                            emptyRadarView
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
            }
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .transparentHeader(.secondary, NeiroLocalization.string("癖好雷达")) { dismiss() }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .navigationDestination(item: $selectedWorkID) { workID in
            let meta = effectiveMetadata.first(where: { $0.workID == workID })
            PlaybackHistoryWorkDestination(
                workID: workID,
                snapshot: meta.map {
                    PlaybackWorkSnapshot(
                        workID: $0.workID,
                        title: $0.title,
                        circle: $0.circleName.isEmpty ? nil : $0.circleName,
                        artworkURL: $0.workID > 0 ? api?.coverURL(workId: $0.workID, type: "main") : nil
                    )
                }
            )
        }
        .task {
            await loadDataIfNeeded()
        }
        // 区分单作品隐私清理与全局清空；前者仅剔除对应作品记录，后者整体清空画像。
        .onReceive(NotificationCenter.default.publisher(for: WorkMetadataSnapshotStore.clearedNotification)) { note in
            loadGeneration &+= 1
            if let clearedWorkID = note.userInfo?["workID"] as? Int {
                let remainingSessions = effectiveSessions.filter { $0.workID != clearedWorkID }
                let remainingMetadata = effectiveMetadata.filter { $0.workID != clearedWorkID }
                hasAuthoritativeStoreData = true
                sessions = remainingSessions
                metadata = remainingMetadata
                refreshSnapshot()
                selectDominantDimension()
            } else {
                didReceiveClear = true
                hasAuthoritativeStoreData = true
                sessions = []
                metadata = []
                refreshSnapshot()
                selectDominantDimension()
            }
        }
        // 收听记录逐条或整组删除后实时从持久化库重算画像，保证被删作品立刻离开雷达。
        .onReceive(NotificationCenter.default.publisher(for: .listeningSessionDeleted)) { note in
            if persistenceStore != nil {
                Task { await loadDataIfNeeded(forceStoreReload: true) }
            } else if let deletedIDs = note.userInfo?["sessionIDs"] as? [String] {
                let removed = Set(deletedIDs)
                let remainingSessions = effectiveSessions.filter { !removed.contains($0.sessionID) }
                let activeIDs = Set(TasteProfileScore.weightedSecondsByWork(
                    sessions: remainingSessions,
                    minimumWorkSeconds: TasteProfileWeights.radarMinimumWorkListeningSeconds,
                    referenceDate: referenceDate
                ).keys)
                hasAuthoritativeStoreData = true
                sessions = remainingSessions
                metadata = effectiveMetadata.filter { activeIDs.contains($0.workID) }
                refreshSnapshot()
                selectDominantDimension()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AccountStorageScope.didSwitchNotification)) { _ in
            loadGeneration &+= 1
            didReceiveClear = false
            hasAuthoritativeStoreData = true
            sessions = []
            metadata = []
            snapshot = nil
            Task { await loadDataIfNeeded(forceStoreReload: true) }
        }
        .sheet(item: $selectedTag) { tag in
            NavigationStack {
                TagWorksSheet(
                    tag: tag,
                    metadata: effectiveMetadata,
                    weightedSeconds: weightedSeconds,
                    api: api
                )
            }
            .neiroSheetSurface()
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $selectedVa) { va in
            NavigationStack {
                VaWorksSheet(
                    va: va,
                    metadata: effectiveMetadata,
                    sessions: effectiveSessions,
                    weightedSeconds: weightedSeconds,
                    api: api
                )
            }
            .neiroSheetSurface()
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $selectedCircle) { circle in
            NavigationStack {
                CircleWorksSheet(
                    circle: circle,
                    metadata: effectiveMetadata,
                    sessions: effectiveSessions,
                    weightedSeconds: weightedSeconds,
                    api: api
                )
            }
            .neiroSheetSurface()
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
    }

    // MARK: - 数据加载与快照补偿

    private func loadDataIfNeeded(forceStoreReload: Bool = false) async {
        loadGeneration &+= 1
        let generation = loadGeneration
        if let store = persistenceStore, !didReceiveClear,
           (forceStoreReload || hasAuthoritativeStoreData || initialSessions.isEmpty || targetYear != nil) {
            let yearToFetch: Int?
            if let targetYear {
                yearToFetch = targetYear
            } else if case .success(let years) = await store.availableSessionYears(referenceDate: Date(), calendar: .current) {
                yearToFetch = years.first
            } else {
                yearToFetch = nil
            }
            guard !Task.isCancelled, generation == loadGeneration, !didReceiveClear else { return }
            var loadedSessions: [ListeningSessionRecord] = []
            if let yearToFetch {
                let result = await ListeningStatisticsLoader.fetchAllSessionsForYear(yearToFetch) { yr, offset, limit in
                    await store.fetchSessions(statisticalDayPrefix: "\(yr)-", offset: offset, limit: limit)
                }
                guard !Task.isCancelled, generation == loadGeneration, !didReceiveClear else { return }
                if case .success(let records) = result {
                    loadedSessions = records
                }
            }
            hasAuthoritativeStoreData = true
            self.sessions = loadedSessions
            let projectedIDs = Set(ListeningStatistics.projected(loadedSessions).map(\.workID))
            self.metadata = WorkMetadataSnapshotStore.shared.metadata(forWorkIDs: projectedIDs)
        }

        // 将快照计算移至后台线程，确保页面秒开并先呈现专用骨架。
        let currentSessions = effectiveSessions
        let currentMetadata = effectiveMetadata
        let refDate = referenceDate
        let initialComputed = await Task.detached(priority: .userInitiated) {
            ProfileSnapshot(sessions: currentSessions,
                            metadata: currentMetadata,
                            referenceDate: refDate)
        }.value
        guard !Task.isCancelled, generation == loadGeneration, !didReceiveClear else { return }
        withAnimation(.easeOut(duration: 0.18)) {
            self.snapshot = initialComputed
        }
        selectDominantDimension()

        guard let api else { return }
        let qualifiedWorkIDs = Set(initialComputed.weightedSeconds.keys)
        let missing = WorkMetadataSnapshotStore.shared.missingWorkIDs(in: qualifiedWorkIDs, limit: 100)
            .filter { $0 > 0 }
        if !missing.isEmpty {
            await withTaskGroup(of: Work?.self) { group in
                for workID in missing.prefix(6) {
                    group.addTask { @MainActor in try? await api.getWork(id: workID) }
                }
                var nextIndex = min(6, missing.count)
                while let work = await group.next() {
                    if let work {
                        WorkMetadataSnapshotStore.shared.record(mainSiteWork: work)
                    }
                    if nextIndex < missing.count, !Task.isCancelled, generation == loadGeneration {
                        let id = missing[nextIndex]
                        nextIndex += 1
                        group.addTask { @MainActor in try? await api.getWork(id: id) }
                    }
                }
            }
            guard !Task.isCancelled, generation == loadGeneration, !didReceiveClear else { return }
            let updatedMetadata = WorkMetadataSnapshotStore.shared.metadata(forWorkIDs: qualifiedWorkIDs)
            if !updatedMetadata.isEmpty {
                self.metadata = updatedMetadata
                let latestSessions = effectiveSessions
                let refreshed = await Task.detached(priority: .userInitiated) {
                    ProfileSnapshot(sessions: latestSessions,
                                    metadata: updatedMetadata,
                                    referenceDate: refDate)
                }.value
                guard !Task.isCancelled, generation == loadGeneration, !didReceiveClear else { return }
                self.snapshot = refreshed
                selectDominantDimension()
            }
        }
    }

    private func selectDominantDimension() {
        if let maxDim = dimensionScores.max(by: { $0.intensity < $1.intensity })?.dimension,
           dimensionScoreMap[maxDim]?.intensity ?? 0 > 0 {
            selectedDimension = maxDim
        }
    }

    // MARK: - 主可视化卡片

    private var chartCard: some View {
        VStack(spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(chartMode == .arc ? NeiroLocalization.string("玉玦罗盘") : NeiroLocalization.string("华夫饼图"))
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                    Text(String(format: NeiroLocalization.string("已归类 %d/%d 维 · 覆盖 %d 部作品"),
                                coveredDimensionCount,
                                dimensionTotalCount,
                                coveredWorkCount))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
                Spacer()

                viewModeToggleCapsule
            }

            ZStack {
                if chartMode == .arc {
                    concentricJadeArcView
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                } else {
                    waffleDistributionMatrixView
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: chartMode)

            smartHudBanner

            dimensionSelectorRow
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 12)
    }

    /// 图表模式切换器：[ 玉玦罗盘 | 华夫饼图 ]
    private var viewModeToggleCapsule: some View {
        HStack(spacing: 2) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { chartMode = .arc }
            } label: {
                Text(NeiroLocalization.string("玉玦罗盘"))
                    .font(.system(size: 11, weight: chartMode == .arc ? .bold : .medium))
                    .foregroundStyle(chartMode == .arc ? Color.white : NeiroTheme.textSecondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        chartMode == .arc ? NeiroTheme.accentCrimson : Color.clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
            }
            .buttonStyle(.plain)

            Button {
                withAnimation(.easeInOut(duration: 0.2)) { chartMode = .waffle }
            } label: {
                Text(NeiroLocalization.string("华夫饼图"))
                    .font(.system(size: 11, weight: chartMode == .waffle ? .bold : .medium))
                    .foregroundStyle(chartMode == .waffle ? Color.white : NeiroTheme.textSecondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        chartMode == .waffle ? NeiroTheme.accentCrimson : Color.clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(NeiroTheme.controlFill)
        )
    }

    // MARK: - 玉玦罗盘图表

    private var concentricJadeArcView: some View {
        GeometryReader { geo in
            let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            let baseR: CGFloat = 32.0
            let trackW: CGFloat = 5.2
            let gap: CGFloat = 1.3
            // 玉玦最大弧长：260°（约 1.444π），保留开口缺口
            let maxSweep: Double = Double.pi * 1.444
            // 相对峰值阶梯：以综合得分最高项为满环基准，其余按比例逐级缩进。
            let rankedDimensions = dimensionScores.sorted { $0.intensity > $1.intensity }
            let topIntensity = rankedDimensions.first?.intensity ?? 0
            let rankByDimension: [TasteDimension: Int] = rankedDimensions.enumerated()
                .reduce(into: [:]) { result, entry in
                    result[entry.element.dimension] = entry.offset + 1
                }

            ZStack {
                // 18 层同心圆弧底轨与数据弧
                ForEach(Array(dimensionScores.enumerated()), id: \.element.dimension) { i, score in
                    let dim = score.dimension
                    let r = baseR + CGFloat(i) * (trackW + gap)
                    let isSelected = (dim == selectedDimension)
                    let qColor = dim.quadrant.traditionalColor
                    let sweep = Angle.radians(
                        Self.ladderFraction(score.intensity,
                                            topIntensity: topIntensity,
                                            rank: rankByDimension[dim] ?? dimensionScores.count) * maxSweep)
                    let currentTrackW: CGFloat = isSelected ? 6.8 : trackW
                    let opacity: Double = isSelected ? 1.0 : 0.22

                    Circle()
                        .stroke(NeiroTheme.hairline.opacity(0.45), lineWidth: trackW)
                        .frame(width: r * 2, height: r * 2)

                    // 数据弧：展示各维度相对强度
                    JadeArcPath(sweepAngle: sweep, radius: r)
                        .stroke(
                            qColor,
                            style: StrokeStyle(lineWidth: currentTrackW, lineCap: .round)
                        )
                        .opacity(score.intensity > 0 ? opacity : opacity * 0.55)
                        .shadow(color: isSelected && score.intensity > 0 ? qColor.opacity(0.6) : .clear,
                                radius: 4)
                        .animation(.spring(response: 0.35, dampingFraction: 0.75), value: sweep)
                        .animation(.easeInOut(duration: 0.2), value: isSelected)
                }

                // 中心指示圆盘：展示当前选中维度的占比与累计时长
                if let currentScore = dimensionScoreMap[selectedDimension] {
                    let curColor = selectedDimension.quadrant.traditionalColor
                    let isUncollected = currentScore.totalSeconds <= 0
                    let pct = Int((currentScore.intensity * 100).rounded())

                    VStack(spacing: 2) {
                        Text("\(pct)%")
                            .font(.system(size: 17, weight: .black, design: .monospaced))
                            .foregroundStyle(isUncollected ? NeiroTheme.textTertiary : curColor)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        Text(formatDurationCompact(currentScore.totalSeconds))
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .frame(width: (baseR - 4) * 2, height: (baseR - 4) * 2)
                    .background(
                        Circle()
                            .fill(NeiroTheme.surface)
                            .overlay(
                                Circle()
                                    .strokeBorder(curColor.opacity(isUncollected ? 0.25 : 0.85),
                                                  lineWidth: 1.8)
                                    .shadow(color: curColor.opacity(isUncollected ? 0 : 0.35), radius: 5)
                            )
                    )
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture()
                    .onEnded { value in
                        let dx = value.location.x - center.x
                        let dy = value.location.y - center.y
                        let dist = sqrt(dx * dx + dy * dy)
                        for (i, score) in dimensionScores.enumerated() {
                            let r = baseR + CGFloat(i) * (trackW + gap)
                            if abs(dist - r) <= (trackW + gap) / 2 + 2.0 {
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.75)) {
                                    selectedDimension = score.dimension
                                }
                                break
                            }
                        }
                    }
            )
        }
        .frame(height: 310)
    }

    // MARK: - 华夫饼图 (20×20 共 400 格矩阵)

    private var waffleDistributionMatrixView: some View {
        let blocks = calculateWaffleBlocks()
        let cols = Self.waffleColumnCount
        let spacing: CGFloat = 2
        let canvasSide: CGFloat = 240
        let cellSize = (canvasSide - spacing * CGFloat(cols - 1)) / CGFloat(cols)
        let stride = cellSize + spacing
        let dimmedOpacity: Double = colorScheme == .dark ? 0.22 : 0.28

        return VStack(spacing: 8) {
            Canvas { context, size in
                let side = min(size.width, size.height)
                let tile = (side - spacing * CGFloat(cols - 1)) / CGFloat(cols)
                let step = tile + spacing
                let count = min(blocks.count, Self.waffleTotalBlocks)

                // 先绘制非选中格，再绘制选中格以保证高亮层级清晰
                for idx in 0..<count {
                    let dim = blocks[idx]
                    guard dim != selectedDimension else { continue }
                    let rect = CGRect(
                        x: CGFloat(idx % cols) * step,
                        y: CGFloat(idx / cols) * step,
                        width: tile,
                        height: tile
                    )
                    context.fill(
                        Path(roundedRect: rect, cornerRadius: 2, style: .continuous),
                        with: .color(dim.traditionalColor.opacity(dimmedOpacity))
                    )
                }

                for idx in 0..<count {
                    let dim = blocks[idx]
                    guard dim == selectedDimension else { continue }
                    let rect = CGRect(
                        x: CGFloat(idx % cols) * step,
                        y: CGFloat(idx / cols) * step,
                        width: tile,
                        height: tile
                    ).insetBy(dx: -0.5, dy: -0.5)
                    context.fill(
                        Path(roundedRect: rect, cornerRadius: 2.2, style: .continuous),
                        with: .color(dim.traditionalColor)
                    )
                }
            }
            .frame(width: canvasSide, height: canvasSide)
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture()
                    .onEnded { value in
                        let col = Int(floor(value.location.x / stride))
                        let row = Int(floor(value.location.y / stride))
                        guard col >= 0, col < cols, row >= 0, row < cols else { return }
                        let idx = row * cols + col
                        guard idx < blocks.count else { return }
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.7)) {
                            selectedDimension = blocks[idx]
                        }
                    }
            )
            .padding(6)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    private var emptyRadarView: some View {
        VStack(spacing: 20) {
            VStack(spacing: 16) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(chartMode == .arc ? NeiroLocalization.string("玉玦罗盘") : NeiroLocalization.string("华夫饼图"))
                            .font(.headline)
                            .foregroundStyle(NeiroTheme.textPrimary)
                        Text(String(format: NeiroLocalization.string("已归类 %d/%d 维 · 覆盖 %d 部作品"),
                                    0,
                                    dimensionTotalCount,
                                    0))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(NeiroTheme.textTertiary)
                    }
                    Spacer()

                    viewModeToggleCapsule
                }

                if chartMode == .arc {
                    emptyArcCanvas
                } else {
                    emptyWaffleCanvas
                }
            }
            .padding(16)
            .neiroCardSurface(cornerRadius: 12)

            VStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.title2.weight(.light))
                    .foregroundStyle(NeiroTheme.textTertiary)

                Text("暂无偏好画像")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)

                Text("单部带标签作品累计收听满 5 分钟后将自动绘制")
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.vertical, 20)
            .neiroCardSurface(cornerRadius: 12)
        }
    }

    private var emptyArcCanvas: some View {
        ZStack {
            ForEach(0..<dimensionTotalCount, id: \.self) { i in
                let r: CGFloat = 32.0 + CGFloat(i) * (5.2 + 1.3)
                Circle()
                    .stroke(NeiroTheme.hairline.opacity(0.45), lineWidth: 5.2)
                    .frame(width: r * 2, height: r * 2)
            }

            VStack(spacing: 2) {
                Text("0%")
                    .font(.subheadline.weight(.bold).monospacedDigit())
                    .foregroundStyle(NeiroTheme.textTertiary)
                Text("0m")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .frame(width: 56, height: 56)
            .background(
                Circle()
                    .fill(NeiroTheme.surface)
                    .overlay(
                        Circle()
                            .strokeBorder(NeiroTheme.hairline, lineWidth: 1)
                    )
            )
        }
        .frame(height: 310)
        .frame(maxWidth: .infinity)
    }

    private var emptyWaffleCanvas: some View {
        let cols = Self.waffleColumnCount
        let spacing: CGFloat = 2
        let canvasSide: CGFloat = 240
        return Canvas { context, size in
            let side = min(size.width, size.height)
            let tile = (side - spacing * CGFloat(cols - 1)) / CGFloat(cols)
            let step = tile + spacing
            let total = Self.waffleTotalBlocks
            for idx in 0..<total {
                let rect = CGRect(
                    x: CGFloat(idx % cols) * step,
                    y: CGFloat(idx / cols) * step,
                    width: tile,
                    height: tile
                )
                context.fill(
                    Path(roundedRect: rect, cornerRadius: 2, style: .continuous),
                    with: .color(NeiroTheme.controlFill)
                )
            }
        }
        .frame(width: canvasSide, height: canvasSide)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    /// 按当前维度得分生成华夫饼矩阵：同一维度的格子连续成块。
    private func calculateWaffleBlocks() -> [TasteDimension] {
        let validScores = dimensionScores.filter { $0.totalSeconds > 0 }
        guard !validScores.isEmpty else {
            return Array(repeating: selectedDimension, count: Self.waffleTotalBlocks)
        }
        let counts = Self.waffleAllocation(weights: validScores.map(\.totalSeconds))
        guard counts.count == validScores.count else {
            return Array(repeating: selectedDimension, count: Self.waffleTotalBlocks)
        }
        var blocks: [TasteDimension] = []
        blocks.reserveCapacity(Self.waffleTotalBlocks)
        for (score, count) in zip(validScores, counts) {
            blocks.append(contentsOf: Array(repeating: score.dimension, count: count))
        }
        if blocks.count < Self.waffleTotalBlocks {
            let fallback = validScores.last?.dimension ?? selectedDimension
            blocks.append(contentsOf: Array(repeating: fallback,
                                            count: Self.waffleTotalBlocks - blocks.count))
        }
        return Array(blocks.prefix(Self.waffleTotalBlocks))
    }

    /// 按 Hamilton 最大余额法分配华夫饼矩阵格数。
    nonisolated static func waffleAllocation(weights: [Double], totalBlocks: Int = 400) -> [Int] {
        let positive = weights.filter { $0 > 0 }
        guard !positive.isEmpty, totalBlocks > 0 else { return [] }
        let compressed = positive.map { pow($0, 0.45) }
        let total = compressed.reduce(0, +)
        guard total > 0 else { return [] }

        var counts = compressed.map { max(1, Int(($0 / total * Double(totalBlocks)).rounded(.down))) }
        var remainder = compressed.enumerated().map { index, value in
            (index, value / total * Double(totalBlocks) - Double(counts[index]))
        }
        // Hamilton：先按余数降序补足，再按余数升序回收，保证总数恰为 totalBlocks。
        remainder.sort { $0.1 > $1.1 }
        var index = 0
        while counts.reduce(0, +) < totalBlocks {
            counts[remainder[index % remainder.count].0] += 1
            index += 1
        }
        remainder.sort { $0.1 < $1.1 }
        index = 0
        var guardCounter = 0
        while counts.reduce(0, +) > totalBlocks, guardCounter < totalBlocks * 4 {
            let target = remainder[index % remainder.count].0
            if counts[target] > 1 {
                counts[target] -= 1
            }
            index += 1
            guardCounter += 1
        }
        return counts
    }

    // MARK: - 维度信息摘要条

    /// 选中维度的状态摘要条。
    private var smartHudBanner: some View {
        let curColor = (chartMode == .arc)
            ? selectedDimension.quadrant.traditionalColor
            : selectedDimension.traditionalColor
        // 计算文本可读色
        let textColor = NeiroTheme.readableTextColor(
            curColor,
            on: [NeiroTheme.surface, NeiroTheme.background],
            isDark: colorScheme == .dark
        )
        let workCount = worksForSelectedDimension.count

        return HStack(spacing: 6) {
            Circle()
                .fill(curColor)
                .frame(width: 6, height: 6)

            Text(selectedDimension.axisTitle)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(textColor)

            Spacer(minLength: 8)

            Text(String(format: NeiroLocalization.string("%d 部作品"), workCount))
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(textColor)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .overlay(
                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        .strokeBorder(curColor.opacity(0.8), lineWidth: 0.8)
                )
        }
        .frame(height: 24)
        .frame(maxWidth: .infinity)
    }

    // MARK: - 18 维度水平选择栏

    private var dimensionSelectorRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(TasteDimension.allCases) { dim in
                    let isSelected = dim == selectedDimension
                    let score = dimensionScoreMap[dim]
                    let pct = Int(((score?.intensity ?? 0) * 100).rounded())
                    let color = (chartMode == .arc) ? dim.quadrant.traditionalColor : dim.traditionalColor

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selectedDimension = dim
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(color)
                                .frame(width: 5, height: 5)
                            Text(dim.axisTitle)
                                .font(.system(size: 12, weight: isSelected ? .bold : .regular))
                            if pct > 0 {
                                Text("\(pct)%")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                            }
                        }
                        .foregroundStyle(isSelected ? Color.white : NeiroTheme.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            isSelected ? NeiroTheme.accentCrimson : NeiroTheme.controlFill,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(isSelected ? NeiroTheme.accentCrimson : Color.clear, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 2)
        }
    }

    // MARK: - 维度代表作列表

    private var dimensionTopWorksSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(String(format: NeiroLocalization.string("%@ 代表作 Top 5"), selectedDimension.axisTitle))
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                if let sec = dimensionScoreMap[selectedDimension]?.totalSeconds, sec > 0 {
                    Text(formatDuration(sec) + " · " + String(format: NeiroLocalization.string("%d 部作品"), worksForSelectedDimension.count))
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
            }

            if worksForSelectedDimension.isEmpty {
                Text(NeiroLocalization.string("暂无该维度收听记录"))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 16)
                    .neiroCardSurface(cornerRadius: 12)
            } else {
                let topWorks = Array(worksForSelectedDimension.prefix(5))
                VStack(spacing: 0) {
                    ForEach(Array(topWorks.enumerated()), id: \.element.workID) { index, work in
                        dimensionWorkRow(rank: index + 1, work: work)
                        if index < topWorks.count - 1 {
                            Rectangle()
                                .fill(NeiroTheme.hairline)
                                .frame(height: 0.5)
                                .padding(.leading, 40)
                        }
                    }
                }
                .neiroCardSurface(cornerRadius: 12)
            }
        }
    }

    private func dimensionWorkRow(rank: Int, work: WorkTasteMetadata) -> some View {
        let sec = weightedSeconds[work.workID] ?? 0
        return Button {
            selectedWorkID = work.workID
        } label: {
            HStack(alignment: .center, spacing: 12) {
                rankNumber(rank)

                RemoteImage(
                    url: api?.coverURL(workId: work.workID, type: "240x240"),
                    contentMode: .fill,
                    targetPointSize: CGSize(width: 112, height: 112)
                )
                .frame(width: 56, height: 56)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(NeiroTheme.hairline, lineWidth: 0.5)
                )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(work.displayId)
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(NeiroTheme.textSecondary)
                        if !work.circleName.isEmpty {
                            Text(work.circleName)
                                .font(.caption2)
                                .foregroundStyle(NeiroTheme.textTertiary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if sec > 0 {
                            Text(formatDuration(sec))
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .foregroundStyle(NeiroTheme.accentText)
                        }
                    }

                    Text(work.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    let matchedTags = work.tags.filter { TasteProfileScore.matches(selectedDimension, tagName: $0.name) }
                    if !matchedTags.isEmpty {
                        // 计算标签文本可读色
                        let badgeColor = selectedDimension.quadrant.traditionalColor
                        let badgeTextColor = NeiroTheme.readableTextColor(
                            badgeColor,
                            on: [NeiroTheme.surface, NeiroTheme.background],
                            isDark: colorScheme == .dark
                        )
                        HStack(spacing: 4) {
                            ForEach(Array(matchedTags.prefix(3)), id: \.id) { tag in
                                Text(tag.name)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(badgeTextColor)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                            .strokeBorder(badgeColor.opacity(0.8), lineWidth: 0.8)
                                    )
                            }
                        }
                        .padding(.top, 2)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 声优偏好排行

    private var vaRankingSection: some View {
        entityRankingSection(title: "声优偏好 Top 10",
                             emptyText: "暂无声优收听数据",
                             scores: topVas,
                             onSelect: { selectedVa = $0 })
    }

    // MARK: - 社团偏好排行

    /// 社团偏好排行区块。
    private var circleRankingSection: some View {
        entityRankingSection(title: "社团偏好 Top 10",
                             emptyText: "暂无社团收听数据",
                             scores: topCircles,
                             onSelect: { selectedCircle = $0 })
    }

    /// 实体排行通用区块（声优 / 社团共用，避免两处样式漂移）。
    private func entityRankingSection(title: String,
                                      emptyText: String,
                                      scores: [TasteEntityScore],
                                      onSelect: ((TasteEntityScore) -> Void)? = nil) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(NeiroLocalization.string(title))
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(NeiroTheme.textPrimary)

            if scores.isEmpty {
                Text(NeiroLocalization.string(emptyText))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 16)
                    .neiroCardSurface(cornerRadius: 12)
            } else {
                // 比例基准取榜首的复合得分：首名约 88%，后续按 0.85 次幂压缩拉开梯度。
                let topComposite = scores.map(\.compositeScore).max() ?? 0
                VStack(spacing: 0) {
                    ForEach(Array(scores.enumerated()), id: \.element.id) { index, score in
                        entityRow(rank: index + 1,
                                  score: score,
                                  topComposite: topComposite,
                                  onSelect: onSelect)
                        if index < scores.count - 1 {
                            Rectangle()
                                .fill(NeiroTheme.hairline)
                                .frame(height: 0.5)
                                .padding(.leading, 48)
                        }
                    }
                }
                .neiroCardSurface(cornerRadius: 12)
            }
        }
    }

    // MARK: - 高频性癖标签排行

    private var xpTagChipsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(NeiroLocalization.string("高频性癖标签 Top 20"))
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(NeiroTheme.textPrimary)

            if topTags.isEmpty {
                Text(NeiroLocalization.string("暂无高频标签记录"))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 16)
                    .neiroCardSurface(cornerRadius: 12)
            } else {
                let columns = [GridItem(.adaptive(minimum: 140, maximum: 200), spacing: 8)]
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(Array(topTags.enumerated()), id: \.element.id) { index, tag in
                        Button {
                            selectedTag = tag
                        } label: {
                            HStack(spacing: 5) {
                                Text("#\(index + 1)")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(index < 3 ? NeiroTheme.accentText : NeiroTheme.textTertiary)
                                Text(tag.name)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(NeiroTheme.textPrimary)
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                Text(formatDuration(tag.totalSeconds))
                                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                                    .foregroundStyle(NeiroTheme.textTertiary)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(
                                NeiroTheme.controlFill,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(12)
                .neiroCardSurface(cornerRadius: 12)
            }
        }
    }

    /// 无框排版序数（01、02、03…）
    private func rankNumber(_ rank: Int) -> some View {
        let color: Color = {
            switch rank {
            case 1: return NeiroTheme.accentText
            case 2, 3: return NeiroTheme.textPrimary
            default: return NeiroTheme.textTertiary
            }
        }()

        return Text(String(format: "%02d", rank))
            .font(.system(size: 13, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .frame(width: 24, alignment: .leading)
    }

    private func entityRow(rank: Int,
                           score: TasteEntityScore,
                           topComposite: Double,
                           onSelect: ((TasteEntityScore) -> Void)? = nil) -> some View {
        let ratio = TasteProfileScore.saturatedRatio(score.compositeScore, topScore: topComposite)
        return Group {
            if let onSelect {
                Button { onSelect(score) } label: { entityRowBody(rank: rank, score: score, ratio: ratio) }
                    .buttonStyle(.plain)
            } else {
                entityRowBody(rank: rank, score: score, ratio: ratio)
            }
        }
    }

    private func entityRowBody(rank: Int, score: TasteEntityScore, ratio: Double) -> some View {
        let barColor: Color = {
            switch rank {
            case 1: return NeiroTheme.accentCrimson
            case 2, 3: return NeiroTheme.textPrimary
            default: return NeiroTheme.textTertiary
            }
        }()

        return HStack(alignment: .center, spacing: 10) {
            rankNumber(rank)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(score.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Text(String(format: NeiroLocalization.string("%d 部作品"), score.workCount))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)

                    Text(formatDuration(score.totalSeconds))
                        .font(.system(size: 12, weight: .bold).monospacedDigit())
                        .foregroundStyle(NeiroTheme.accentText)
                        .frame(minWidth: 56, alignment: .trailing)
                }

                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(NeiroTheme.controlFill)
                            .frame(height: 3)
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(barColor)
                            .frame(width: g.size.width * CGFloat(ratio), height: 3)
                    }
                }
                .frame(height: 3)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
    }

    private func formatDuration(_ seconds: Double) -> String {
        let s = seconds.isFinite ? seconds : 0
        let m = Int(s / 60)
        if m < 60 {
            return String(format: NeiroLocalization.string("%d分钟"), max(1, m))
        }
        let h = m / 60
        let rem = m % 60
        if rem == 0 {
            return String(format: NeiroLocalization.string("%d小时"), h)
        }
        return String(format: NeiroLocalization.string("%d时%d分"), h, rem)
    }

    private func formatDurationCompact(_ seconds: Double) -> String {
        let m = Int(seconds / 60)
        return m < 60 ? "\(m)m" : "\(m/60)h\(m%60)m"
    }
}

// MARK: - 玉玦圆弧 Shape

struct JadeArcPath: Shape {
    var startAngle: Angle = .radians(-Double.pi / 2)
    var sweepAngle: Angle
    var radius: CGFloat

    var animatableData: Double {
        get { sweepAngle.radians }
        set { sweepAngle = .radians(newValue) }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let endAngle = startAngle + sweepAngle
        path.addArc(
            center: center,
            radius: radius,
            startAngle: startAngle,
            endAngle: endAngle,
            clockwise: false
        )
        return path
    }
}
