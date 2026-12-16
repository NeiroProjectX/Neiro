import SwiftUI

// MARK: - 雷达子弹窗作品筛选辅助

/// 统一限定仅收听权重仍有效的作品进入各排行榜详情弹窗，避免已删记录或未达门槛作品因元数据缓存残留露出。
enum TasteRadarDetailSheetsFilter {
    static func qualifiedWorks(
        in metadata: [WorkTasteMetadata],
        weightedSeconds: [Int: Double],
        matching predicate: (WorkTasteMetadata) -> Bool
    ) -> [WorkTasteMetadata] {
        metadata.filter { record in
            guard (weightedSeconds[record.workID] ?? 0) > 0 else { return false }
            return predicate(record)
        }
        .sorted { lhs, rhs in
            (weightedSeconds[lhs.workID] ?? 0) > (weightedSeconds[rhs.workID] ?? 0)
        }
    }

    static func earliestListenDate(
        in sessions: [ListeningSessionRecord],
        workIDs: Set<Int>
    ) -> Date? {
        sessions
            .filter { workIDs.contains($0.workID) && ListeningStatistics.includeInProjection($0) }
            .map(\.startedAt)
            .min()
    }
}

// MARK: - 标签作品列表弹窗

struct TagWorksSheet: View {
    let tag: TasteTagScore
    let metadata: [WorkTasteMetadata]
    let weightedSeconds: [Int: Double]
    let api: AsmrAPI?

    @State private var selectedWorkID: Int? = nil

    private var matchedWorks: [WorkTasteMetadata] {
        TasteRadarDetailSheetsFilter.qualifiedWorks(in: metadata, weightedSeconds: weightedSeconds) { record in
            record.tags.contains { $0.id == tag.id || $0.name == tag.name }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Text(String(format: NeiroLocalization.string("累计收听 %@"), TasteRadarDurationFormatter.string(tag.totalSeconds)))
                        .foregroundStyle(NeiroTheme.accentText)
                    Text(verbatim: "·")
                        .foregroundStyle(NeiroTheme.textTertiary)
                    Text(String(format: NeiroLocalization.string("共 %d 部作品"), matchedWorks.count))
                        .foregroundStyle(NeiroTheme.textSecondary)
                }
                .font(.footnote.weight(.semibold).monospacedDigit())
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 20)
                .padding(.top, 12)

                VStack(alignment: .leading, spacing: 10) {
                    TasteRadarWorksSectionHeader(count: matchedWorks.count)

                    if matchedWorks.isEmpty {
                        Text(NeiroLocalization.string("暂无相关作品缓存"))
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 32)
                    } else {
                        LazyVStack(spacing: 8) {
                            ForEach(matchedWorks, id: \.workID) { work in
                                Button {
                                    selectedWorkID = work.workID
                                } label: {
                                    TasteRadarWorkRowCard(
                                        work: work,
                                        subtitle: work.circleName,
                                        durationSeconds: weightedSeconds[work.workID] ?? 0,
                                        coverURL: TasteRadarWorkArtworkResolver.coverURL(workID: work.workID, type: "240x240", api: api)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
            }
            .padding(.bottom, 24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .background(NeiroTheme.background)
        .neiroSheetHeader(title: tag.name)
        .navigationDestination(item: $selectedWorkID) { workID in
            let meta = matchedWorks.first(where: { $0.workID == workID })
            PlaybackHistoryWorkDestination(
                workID: workID,
                snapshot: meta.map {
                    PlaybackWorkSnapshot(
                        workID: $0.workID,
                        title: $0.title,
                        circle: $0.circleName.isEmpty ? nil : $0.circleName,
                        artworkURL: TasteRadarWorkArtworkResolver.coverURL(workID: $0.workID, type: "main", api: api)
                    )
                }
            )
        }
    }

}

// MARK: - 声优作品列表与深度洞察弹窗 (Top VA Insights Sheet)

struct VaWorksSheet: View {
    let va: TasteEntityScore
    let metadata: [WorkTasteMetadata]
    let sessions: [ListeningSessionRecord]
    let weightedSeconds: [Int: Double]
    let api: AsmrAPI?

    @State private var selectedWorkID: Int? = nil

    private var matchedWorks: [WorkTasteMetadata] {
        TasteRadarDetailSheetsFilter.qualifiedWorks(in: metadata, weightedSeconds: weightedSeconds) { record in
            record.vas.contains { $0.id == va.id || $0.name == va.name }
        }
    }

    private var firstListenDateText: String {
        let matchedWorkIDs = Set(matchedWorks.map(\.workID))
        return TasteRadarDurationFormatter.firstListenDate(
            TasteRadarDetailSheetsFilter.earliestListenDate(in: sessions, workIDs: matchedWorkIDs)
        )
    }

    private var topCircles: [String] {
        var counts: [String: Int] = [:]
        for w in matchedWorks where !w.circleName.isEmpty {
            counts[w.circleName, default: 0] += 1
        }
        return counts.sorted { $0.value > $1.value }.prefix(4).map(\.key)
    }

    private var topGenres: [String] {
        var counts: [String: Int] = [:]
        for w in matchedWorks {
            for tag in w.tags {
                counts[tag.name, default: 0] += 1
            }
        }
        return counts.sorted { $0.value > $1.value }.prefix(6).map(\.key)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // 声优标题与数据指标头
                vaHeaderSection

                // 合作社团与高频题材横向标签栏
                if !topCircles.isEmpty || !topGenres.isEmpty {
                    circleAndGenreMatrix
                }

                worksListSection
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .background(NeiroTheme.background)
        .neiroSheetHeader(title: va.name)
        .navigationDestination(item: $selectedWorkID) { workID in
            let meta = matchedWorks.first(where: { $0.workID == workID })
            PlaybackHistoryWorkDestination(
                workID: workID,
                snapshot: meta.map {
                    PlaybackWorkSnapshot(
                        workID: $0.workID,
                        title: $0.title,
                        circle: $0.circleName.isEmpty ? nil : $0.circleName,
                        artworkURL: TasteRadarWorkArtworkResolver.coverURL(workID: $0.workID, type: "main", api: api)
                    )
                }
            )
        }
    }

    private var vaHeaderSection: some View {
        TasteRadarCenteredStatsLine(
            totalSeconds: va.totalSeconds,
            firstListenDateText: firstListenDateText,
            workCount: matchedWorks.count
        )
    }

    private var circleAndGenreMatrix: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !topCircles.isEmpty {
                HStack(alignment: .center, spacing: 6) {
                    Text(NeiroLocalization.string("合作社团"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .frame(minWidth: 48, alignment: .leading)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(topCircles, id: \.self) { circle in
                                Text(circle)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(NeiroTheme.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(
                                        NeiroTheme.controlFill,
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    )
                            }
                        }
                    }
                }
            }

            if !topGenres.isEmpty {
                HStack(alignment: .center, spacing: 6) {
                    Text(NeiroLocalization.string("高频题材"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .frame(minWidth: 48, alignment: .leading)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(topGenres, id: \.self) { genre in
                                Text(genre)
                                    .font(.system(size: 11, weight: .regular))
                                    .foregroundStyle(NeiroTheme.textSecondary)
                                    .lineLimit(1)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(
                                        NeiroTheme.controlFill,
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    )
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .neiroCardSurface(cornerRadius: 12)
    }

    private var worksListSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            TasteRadarWorksSectionHeader(count: matchedWorks.count)
                .padding(.top, 4)

            if matchedWorks.isEmpty {
                Text(NeiroLocalization.string("暂无相关作品缓存"))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(matchedWorks, id: \.workID) { work in
                        Button {
                            selectedWorkID = work.workID
                        } label: {
                            TasteRadarWorkRowCard(
                                work: work,
                                subtitle: work.circleName,
                                durationSeconds: weightedSeconds[work.workID] ?? 0,
                                coverURL: TasteRadarWorkArtworkResolver.coverURL(workID: work.workID, type: "240x240", api: api)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

// MARK: - 社团作品列表与深度洞察弹窗 (Top Circle Insights Sheet)

struct CircleWorksSheet: View {
    let circle: TasteEntityScore
    let metadata: [WorkTasteMetadata]
    let sessions: [ListeningSessionRecord]
    let weightedSeconds: [Int: Double]
    let api: AsmrAPI?

    @State private var selectedWorkID: Int? = nil

    private var matchedWorks: [WorkTasteMetadata] {
        TasteRadarDetailSheetsFilter.qualifiedWorks(in: metadata, weightedSeconds: weightedSeconds) { record in
            let idString = record.circleID.map(String.init) ?? record.circleName
            return idString == circle.id || (!record.circleName.isEmpty && record.circleName == circle.name)
        }
    }

    private var firstListenDateText: String {
        let matchedWorkIDs = Set(matchedWorks.map(\.workID))
        return TasteRadarDurationFormatter.firstListenDate(
            TasteRadarDetailSheetsFilter.earliestListenDate(in: sessions, workIDs: matchedWorkIDs)
        )
    }

    private var topVas: [String] {
        var counts: [String: Int] = [:]
        for w in matchedWorks {
            for va in w.vas where !va.name.isEmpty {
                counts[va.name, default: 0] += 1
            }
        }
        return counts.sorted { $0.value > $1.value }.prefix(4).map(\.key)
    }

    private var topGenres: [String] {
        var counts: [String: Int] = [:]
        for w in matchedWorks {
            for tag in w.tags {
                counts[tag.name, default: 0] += 1
            }
        }
        return counts.sorted { $0.value > $1.value }.prefix(6).map(\.key)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // 社团标题与数据指标头
                circleHeaderSection

                // 合作声优与高频题材横向标签栏
                if !topVas.isEmpty || !topGenres.isEmpty {
                    vaAndGenreMatrix
                }

                worksListSection
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .background(NeiroTheme.background)
        .neiroSheetHeader(title: circle.name)
        .navigationDestination(item: $selectedWorkID) { workID in
            let meta = matchedWorks.first(where: { $0.workID == workID })
            PlaybackHistoryWorkDestination(
                workID: workID,
                snapshot: meta.map {
                    PlaybackWorkSnapshot(
                        workID: $0.workID,
                        title: $0.title,
                        circle: $0.circleName.isEmpty ? nil : $0.circleName,
                        artworkURL: TasteRadarWorkArtworkResolver.coverURL(workID: $0.workID, type: "main", api: api)
                    )
                }
            )
        }
    }

    private var circleHeaderSection: some View {
        TasteRadarCenteredStatsLine(
            totalSeconds: circle.totalSeconds,
            firstListenDateText: firstListenDateText,
            workCount: matchedWorks.count
        )
    }

    private var vaAndGenreMatrix: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !topVas.isEmpty {
                HStack(alignment: .center, spacing: 6) {
                    Text(NeiroLocalization.string("合作声优"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .frame(minWidth: 48, alignment: .leading)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(topVas, id: \.self) { va in
                                Text(va)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(NeiroTheme.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(
                                        NeiroTheme.controlFill,
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    )
                            }
                        }
                    }
                }
            }

            if !topGenres.isEmpty {
                HStack(alignment: .center, spacing: 6) {
                    Text(NeiroLocalization.string("高频题材"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .frame(minWidth: 48, alignment: .leading)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(topGenres, id: \.self) { genre in
                                Text(genre)
                                    .font(.system(size: 11, weight: .regular))
                                    .foregroundStyle(NeiroTheme.textSecondary)
                                    .lineLimit(1)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(
                                        NeiroTheme.controlFill,
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    )
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .neiroCardSurface(cornerRadius: 12)
    }

    private var worksListSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            TasteRadarWorksSectionHeader(count: matchedWorks.count)
                .padding(.top, 4)

            if matchedWorks.isEmpty {
                Text(NeiroLocalization.string("暂无相关作品缓存"))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(matchedWorks, id: \.workID) { work in
                        let vas = work.vas.map(\.name).filter { !$0.isEmpty }
                        let vaText = vas.isEmpty ? "" : vas.joined(separator: " / ")
                        Button {
                            selectedWorkID = work.workID
                        } label: {
                            TasteRadarWorkRowCard(
                                work: work,
                                subtitle: vaText,
                                durationSeconds: weightedSeconds[work.workID] ?? 0,
                                coverURL: TasteRadarWorkArtworkResolver.coverURL(workID: work.workID, type: "240x240", api: api)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

// MARK: - 雷达详情共享视觉组件

private enum TasteRadarDurationFormatter {
    private static let firstListenFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy.MM.dd"
        return formatter
    }()

    static func firstListenDate(_ earliest: Date?) -> String {
        guard let earliest else {
            return NeiroLocalization.string("初遇")
        }
        return String(format: NeiroLocalization.string("初遇 %@"), firstListenFormatter.string(from: earliest))
    }

    static func string(_ seconds: Double) -> String {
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
}

private struct TasteRadarCenteredStatsLine: View {
    let totalSeconds: Double
    let firstListenDateText: String
    let workCount: Int

    var body: some View {
        HStack(spacing: 7) {
            Text(String(format: NeiroLocalization.string("累计收听 %@"), TasteRadarDurationFormatter.string(totalSeconds)))
                .foregroundStyle(NeiroTheme.accentText)
            Text(verbatim: "·")
                .foregroundStyle(NeiroTheme.textTertiary)
            Text(firstListenDateText)
                .foregroundStyle(NeiroTheme.textSecondary)
            Text(verbatim: "·")
                .foregroundStyle(NeiroTheme.textTertiary)
            Text(String(format: NeiroLocalization.string("共 %d 部作品"), workCount))
                .foregroundStyle(NeiroTheme.textSecondary)
        }
        .font(.footnote.weight(.semibold).monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, 2)
    }
}

private struct TasteRadarWorksSectionHeader: View {
    let count: Int

    var body: some View {
        HStack(spacing: 0) {
            Text(NeiroLocalization.string("收听作品"))
                .font(.subheadline.weight(.bold))
                .foregroundStyle(NeiroTheme.textPrimary)
            Text(verbatim: " · \(count)")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(NeiroTheme.textSecondary)
            Spacer()
        }
    }
}

private enum TasteRadarWorkArtworkResolver {
    @MainActor
    static func coverURL(workID: Int, type: String, api: AsmrAPI?) -> URL? {
        guard workID > 0 else { return nil }
        return api?.coverURL(workId: workID, type: type)
    }
}

/// 雷达详情作品卡片：保留 7pt 安全内缩留白与早段柔和渐隐封面，标题与 RJ 号自然跨越渐隐带。
private struct TasteRadarWorkRowCard: View {
    let work: WorkTasteMetadata
    let subtitle: String
    let durationSeconds: Double
    let coverURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(work.displayId)
                    .font(.caption2.weight(.bold).monospaced())
                    .foregroundStyle(NeiroTheme.accentText)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                if durationSeconds > 0 {
                    Text(TasteRadarDurationFormatter.string(durationSeconds))
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(NeiroTheme.accentText)
                }
            }

            Text(work.title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        }
        .padding(.leading, 72)
        .padding(.trailing, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
        .background {
            NeiroInsetGradientArtworkLayer(
                url: coverURL,
                targetPointSize: CGSize(width: 240, height: 180),
                inset: 7,
                cornerRadius: 6,
                maxArtworkWidth: 96,
                widthRatio: 0.44
            )
        }
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .neiroCardSurface(cornerRadius: 13)
    }
}
