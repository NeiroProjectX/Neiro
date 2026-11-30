import SwiftUI

/// 展示当前与上一统计窗口的收听差异。
/// 消费外部聚合结果，并用文字与无障碍朗读表达趋势，避免仅依赖颜色。
struct ComparisonCard: View {
    let comparison: ListeningComparison?
    @Binding var granularity: StatisticsGranularity

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("对比")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                Spacer()
                granularityPicker
            }

            if let comparison {
                content(comparison)
            } else {
                emptyHint
            }
        }
        .padding(14)
        .neiroCardSurface(cornerRadius: 12)
    }

    // MARK: - 粒度选择器

    private var granularityPicker: some View {
        HStack(spacing: 6) {
            ForEach(StatisticsGranularity.allCases, id: \.self) { g in
                granButton(g)
            }
        }
    }

    private func granButton(_ g: StatisticsGranularity) -> some View {
        let selected = granularity == g
        return Button {
            granularity = g
        } label: {
            Text(g.shortLabel)
                .neiroSelection(isSelected: selected, compact: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(g.fullLabel)粒度")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - 内容

    private func content(_ c: ListeningComparison) -> some View {
        VStack(spacing: 10) {
            summaryRow(label: "当前", summary: c.current)
            Divider()
            summaryRow(label: "上一期", summary: c.previous)
            Divider()
            deltaRow(c)
        }
    }

    /// `key` 用 `LocalizedStringKey`：`Text(String)` 是原样显示的重载，不会查语言表。
    private func summaryRow(label key: LocalizedStringKey, summary: ListeningSummary) -> some View {
        HStack {
            Text(key)
                .font(.caption)
                .foregroundStyle(NeiroTheme.textTertiary)
                .frame(width: 44, alignment: .leading)
            Spacer()
            statPill(value: formatDuration(summary.durationSeconds), icon: "clock")
            statPill(value: "\(summary.trackCount)", icon: "music.note")
            statPill(value: String(format: NeiroLocalization.string("%lld天"), summary.activeDayCount),
                     icon: "calendar")
        }
    }

    private func statPill(value: String, icon: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 10))
            Text(value)
        }
        .font(.caption2)
        .foregroundStyle(NeiroTheme.textSecondary)
        .frame(minWidth: 48)
    }

    // MARK: - 差值与趋势

    private func deltaRow(_ c: ListeningComparison) -> some View {
        HStack(spacing: 12) {
            deltaItem(label: "时长", delta: c.durationDelta, format: { formatDuration($0) })
            deltaItem(label: "音轨", delta: Double(c.trackCountDelta), format: { Int($0).description })
            deltaItem(label: "活跃日", delta: Double(c.activeDayCountDelta), format: { Int($0).description })
            trendBadge(c.trend)
        }
        .frame(maxWidth: .infinity)
    }

    /// `key` 用 `LocalizedStringKey`：`Text(String)` 是原样显示的重载，不会查语言表。
    private func deltaItem(label key: LocalizedStringKey, delta: Double, format: (Double) -> String) -> some View {
        VStack(spacing: 8) {
            Text(key)
                .font(.caption2)
                .foregroundStyle(NeiroTheme.textTertiary)
            Text(signedDelta(delta, formatter: format))
                .font(.caption.weight(.semibold))
                .foregroundStyle(deltaColor(delta))
        }
    }

    private func trendBadge(_ trend: ListeningTrend) -> some View {
        let (icon, text, color) = trendVisual(trend)
        return HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 10))
            Text(text)
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(color)
    }

    // MARK: - 格式化与颜色

    /// 时长文案按应用内语言拼接；返回 `String` 供 `statPill` 与差值格式化复用。
    private func formatDuration(_ seconds: Double) -> String {
        let s = seconds.isFinite ? seconds : 0
        let m = Int(s / 60)
        if m < 60 { return String(format: NeiroLocalization.string("%lld分"), m) }
        let h = m / 60
        let rem = m % 60
        return String(format: NeiroLocalization.string("%lld时%lld分"), h, rem)
    }

    private func signedDelta(_ delta: Double, formatter: (Double) -> String) -> String {
        let d = delta.isFinite ? delta : 0
        if d > 0 { return "+\(formatter(d))" }
        if d < 0 { return formatter(d) }
        return formatter(0)
    }

    private func deltaColor(_ delta: Double) -> Color {
        if delta > 0 { return NeiroTheme.accentText }
        if delta < 0 { return NeiroTheme.textSecondary }
        return NeiroTheme.textTertiary
    }

    /// 趋势文案用 `LocalizedStringKey`，`Text(String)` 不会查语言表。
    private func trendVisual(_ trend: ListeningTrend) -> (icon: String, text: LocalizedStringKey, color: Color) {
        switch trend {
        case .up: return ("arrow.up", "上升", NeiroTheme.accentText)
        case .down: return ("arrow.down", "下降", NeiroTheme.textSecondary)
        case .flat: return ("minus", "持平", NeiroTheme.textTertiary)
        }
    }

    private var emptyHint: some View {
        Text("选择一个日期查看对比")
            .font(.caption)
            .foregroundStyle(NeiroTheme.textTertiary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 8)
    }
}

// MARK: - 统计粒度标签

extension StatisticsGranularity {
    /// 粒度选择器短标签。
    var shortLabel: String {
        switch self {
        case .day: return "日"
        case .week: return "周"
        case .month: return "月"
        case .year: return "年"
        }
    }

    /// 完整中文标签（无障碍用）。
    var fullLabel: String {
        switch self {
        case .day: return "日"
        case .week: return "周"
        case .month: return "月"
        case .year: return "年"
        }
    }

    static var allCases: [StatisticsGranularity] {
        [.day, .week, .month, .year]
    }
}
