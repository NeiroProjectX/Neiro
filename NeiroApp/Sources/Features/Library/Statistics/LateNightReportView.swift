import SwiftUI

// MARK: - 夜间节律统计视图

struct LateNightReportView: View {
    var initialReport: LateNightReport? = nil
    var initialMetadata: [WorkTasteMetadata] = []
    var initialSessions: [ListeningSessionRecord] = []

    @Environment(\.playbackPersistenceStore) private var persistenceStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppearanceSettings.self) private var appearance

    @State private var report: LateNightReport = .empty
    @State private var selectedHour: Int? = nil
    @State private var isLoading = false

    var effectiveReport: LateNightReport {
        report == .empty ? (initialReport ?? .empty) : report
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)

                VStack(spacing: 16) {
                    overviewCard
                    hourlyDistributionCard
                    lateNightMetricsCard
                    lateNightFocusCard
                    lateNightTagsCard
                }
                .padding(.horizontal, 20)
                .padding(.top, 4)
            }
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .transparentHeader(.secondary, NeiroLocalization.string("夜间节律")) { dismiss() }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .task {
            await loadReportIfNeeded()
        }
    }

    // MARK: - 数据加载

    private func loadReportIfNeeded() async {
        if let initial = initialReport, initial != .empty {
            self.report = initial
            self.selectedHour = initial.peakHour
            return
        }
        if !initialSessions.isEmpty {
            let computed = TasteProfileScore.lateNightReport(sessions: initialSessions, metadata: initialMetadata)
            self.report = computed
            self.selectedHour = computed.peakHour
            return
        }
        guard let persistenceStore else { return }
        isLoading = true
        let sessions = await persistenceStore.fetchRecentSessions(limit: 1000)
        let workIDs = Set(sessions.map(\.workID))
        let meta = WorkMetadataSnapshotStore.shared.metadata(forWorkIDs: workIDs)
        let computed = TasteProfileScore.lateNightReport(sessions: sessions, metadata: meta)
        self.report = computed
        self.selectedHour = computed.peakHour
        self.isLoading = false
    }

    // MARK: - 1. 核心指标概览

    private var overviewCard: some View {
        let rep = effectiveReport
        let sharePct = Int((rep.lateNightShare * 100).rounded())
        let totalSeconds = rep.hourSeconds.reduce(0, +)
        let lateNightHoursCount = TasteProfileScore.lateNightHours
            .filter { $0 >= 0 && $0 < rep.hourSeconds.count }
            .filter { rep.hourSeconds[$0] > 0 }
            .count

        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                overviewStat(
                    value: totalSeconds > 0 ? formatDuration(totalSeconds) : "--",
                    label: NeiroLocalization.string("总收听时长"),
                    tint: NeiroTheme.textPrimary
                )
                verticalDivider
                overviewStat(
                    value: rep.peakHour.map { String(format: "%02d:00", $0) } ?? "--",
                    label: NeiroLocalization.string("深夜高峰"),
                    tint: NeiroTheme.accentText
                )
            }
            .padding(.bottom, 14)

            horizontalDivider

            HStack(spacing: 0) {
                overviewStat(
                    value: "\(sharePct)%",
                    label: NeiroLocalization.string("深夜活跃占比"),
                    tint: NeiroTheme.accentText
                )
                verticalDivider
                overviewStat(
                    value: "\(lateNightHoursCount)",
                    label: NeiroLocalization.string("深夜活跃小时数"),
                    tint: NeiroTheme.textPrimary
                )
            }
            .padding(.top, 14)
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 12)
    }

    private func overviewStat(value: String, label: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value)
                .font(.system(size: 24, weight: .bold).monospacedDigit())
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(label)
                .font(.caption)
                .foregroundStyle(NeiroTheme.textTertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
    }

    // MARK: - 2. 24 小时收听节律柱状图

    private var hourlyDistributionCard: some View {
        let rep = effectiveReport
        let hours = rep.hourSeconds
        let maxSec = max(1.0, hours.max() ?? 1.0)

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(NeiroLocalization.string("24 小时收听节律"))
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                    Text("22:00 – 04:00")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(NeiroTheme.textTertiary)
                }

                Spacer(minLength: 8)

                if let sh = selectedHour, sh >= 0, sh < hours.count {
                    Text(String(format: "%02d:00 · %@", sh, formatDuration(hours[sh])))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(NeiroTheme.accentText)
                        .lineLimit(1)
                }
            }

            VStack(spacing: 6) {
                GeometryReader { geo in
                    let count = max(1, hours.count)
                    let slot = geo.size.width / CGFloat(count)
                    let barWidth = max(3, slot - 2.5)

                    HStack(alignment: .bottom, spacing: 2.5) {
                        ForEach(0..<count, id: \.self) { h in
                            let sec = hours[h]
                            let isLateNight = TasteProfileScore.lateNightHours.contains(h)
                            let ratio = max(0.04, min(1.0, sec / maxSec))
                            let isSelected = selectedHour == h

                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(barColor(isLateNight: isLateNight))
                                .frame(width: barWidth, height: geo.size.height * CGFloat(ratio))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                                        .strokeBorder(isSelected ? NeiroTheme.textPrimary.opacity(0.85) : .clear,
                                                      lineWidth: 1)
                                )
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        selectedHour = (selectedHour == h) ? nil : h
                                    }
                                }
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .bottomLeading)
                }
                .frame(height: 128)

                HStack(spacing: 0) {
                    ForEach([0, 6, 12, 18, 24], id: \.self) { mark in
                        Text(String(format: "%02d", mark))
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .frame(maxWidth: .infinity,
                                   alignment: mark == 0 ? .leading : (mark == 24 ? .trailing : .center))
                    }
                }
            }
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 12)
    }

    private func barColor(isLateNight: Bool) -> Color {
        if isLateNight {
            return NeiroTheme.accentCrimson
        }
        return colorScheme == .dark ? Color.white.opacity(0.28) : Color.black.opacity(0.20)
    }

    // MARK: - 3. 深夜三项指标条

    private var lateNightMetricsCard: some View {
        let rep = effectiveReport

        return Group {
            if rep.lateNightWorkCount > 0 || rep.lateNightSessionCount > 0 {
                HStack(spacing: 0) {
                    metricColumn(
                        value: "\(rep.lateNightWorkCount)",
                        unit: NeiroLocalization.string("部"),
                        caption: NeiroLocalization.string("深夜作品")
                    )
                    verticalDivider
                    metricColumn(
                        value: "\(rep.lateNightSessionCount)",
                        unit: NeiroLocalization.string("段"),
                        caption: NeiroLocalization.string("深夜时段")
                    )
                    verticalDivider
                    metricColumn(
                        value: formatDuration(nightAverageSeconds(rep)),
                        unit: nil,
                        caption: NeiroLocalization.string("每晚均值")
                    )
                }
                .padding(.vertical, 16)
                .padding(.horizontal, 8)
            } else {
                Text(NeiroLocalization.string("暂无深夜收听记录"))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 20)
            }
        }
        .neiroCardSurface(cornerRadius: 12)
    }

    private func metricColumn(value: String, unit: String?, caption: String) -> some View {
        VStack(spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.system(size: 20, weight: .bold).monospacedDigit())
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if let unit {
                    Text(unit)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(NeiroTheme.textSecondary)
                }
            }
            Text(caption)
                .font(.caption)
                .foregroundStyle(NeiroTheme.textTertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    private func nightAverageSeconds(_ rep: LateNightReport) -> Double {
        guard rep.lateNightSessionCount > 0 else { return 0 }
        return max(0, rep.lateNightShareSeconds / Double(rep.lateNightSessionCount))
    }

    // MARK: - 4. 深夜常伴（声优 / 社团）

    private var lateNightFocusCard: some View {
        let rep = effectiveReport

        return VStack(alignment: .leading, spacing: 0) {
            Text(NeiroLocalization.string("深夜常伴"))
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .padding(.bottom, 12)

            focusEntityRow(
                label: NeiroLocalization.string("深夜陪伴声优"),
                name: rep.topLateNightVa?.name,
                workCount: rep.topLateNightVa?.workCount,
                duration: rep.topLateNightVa?.totalSeconds,
                emptyText: NeiroLocalization.string("暂无深夜常听声优数据")
            )

            horizontalDivider.padding(.vertical, 12)

            focusEntityRow(
                label: NeiroLocalization.string("深夜陪伴社团"),
                name: rep.topLateNightCircle?.name,
                workCount: rep.topLateNightCircle?.workCount,
                duration: rep.topLateNightCircle?.totalSeconds,
                emptyText: NeiroLocalization.string("暂无深夜常听社团数据")
            )
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 12)
    }

    private func focusEntityRow(label: String,
                                name: String?,
                                workCount: Int?,
                                duration: Double?,
                                emptyText: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(NeiroTheme.textTertiary)

            if let name, let duration {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .lineLimit(1)
                        if let workCount, workCount > 0 {
                            Text(String(format: NeiroLocalization.string("共 %d 部作品"), workCount))
                                .font(.caption)
                                .foregroundStyle(NeiroTheme.textSecondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 8)

                    Text(formatDuration(duration))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(NeiroTheme.accentText)
                        .lineLimit(1)
                }
            } else {
                Text(emptyText)
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
        }
    }

    // MARK: - 5. 深夜高频标签

    private var lateNightTagsCard: some View {
        let rep = effectiveReport
        let tags = Array(rep.topLateNightTags.filter { !TasteProfileScore.isStopWord($0.name) }.prefix(10))
        let topComposite = tags.map(\.compositeScore).max() ?? 0

        return VStack(alignment: .leading, spacing: 12) {
            Text(NeiroLocalization.string("深夜高频标签"))
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(NeiroTheme.textPrimary)

            if tags.isEmpty {
                Text(NeiroLocalization.string("暂无深夜标签记录"))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 16)
            } else {
                VStack(spacing: 10) {
                    ForEach(Array(tags.enumerated()), id: \.element.id) { index, tag in
                        lateNightTagRow(rank: index + 1,
                                        score: tag,
                                        topComposite: topComposite)
                    }
                }
            }
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 12)
    }

    private func lateNightTagRow(rank: Int, score: TasteTagScore, topComposite: Double) -> some View {
        let ratio = TasteProfileScore.saturatedRatio(score.compositeScore, topScore: topComposite)

        return HStack(spacing: 10) {
            Text(String(format: "%02d", rank))
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(rank <= 3 ? NeiroTheme.accentText : NeiroTheme.textTertiary)
                .frame(width: 22, alignment: .leading)

            Text(score.name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)
                .frame(width: 86, alignment: .leading)

            GeometryReader { barGeo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(NeiroTheme.controlFill)
                        .frame(height: 4)
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(rank <= 3 ? NeiroTheme.accentCrimson : NeiroTheme.textTertiary.opacity(0.45))
                        .frame(width: barGeo.size.width * CGFloat(ratio), height: 4)
                }
                .frame(maxHeight: .infinity, alignment: .center)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 14)

            Text(formatPaddedDuration(score.totalSeconds))
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(NeiroTheme.textTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 64, alignment: .trailing)
        }
    }

    // MARK: - 共享分割线与时长格式化

    private var horizontalDivider: some View {
        Rectangle()
            .fill(NeiroTheme.hairline)
            .frame(height: 0.5)
    }

    private var verticalDivider: some View {
        Rectangle()
            .fill(NeiroTheme.hairline)
            .frame(width: 0.5, height: 32)
            .padding(.horizontal, 8)
    }

    private func formatDuration(_ seconds: Double) -> String {
        let s = seconds.isFinite && seconds > 0 ? seconds : 0
        let totalMinutes = Int((s / 60).rounded())
        if totalMinutes < 60 {
            return "\(totalMinutes)m"
        }
        let hours = totalMinutes / 60
        let mins = totalMinutes % 60
        if mins == 0 {
            return "\(hours)h"
        }
        return "\(hours)h \(mins)m"
    }

    private func formatPaddedDuration(_ seconds: Double) -> String {
        let s = seconds.isFinite && seconds > 0 ? seconds : 0
        let totalMinutes = max(0, Int((s / 60).rounded()))
        let hours = totalMinutes / 60
        let mins = totalMinutes % 60
        return String(format: "%02dh %02dm", hours, mins)
    }
}
