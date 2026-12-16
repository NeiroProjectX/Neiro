import SwiftUI

// MARK: - 热力图色阶纯函数

/// 收听时长的七级动态色阶，基于任意主色在 HSB 空间拓展同色系高对比顶点。
enum AnnualHeatPalette {

    private static let darkBaseRGB = (r: 36.0, g: 35.0, b: 41.0)
    private static let lightBaseRGB = (r: 239.0, g: 239.0, b: 244.0)

    /// 将有效收听秒数映射为 0...6 级；零值和无效值均视为无活动。
    static func heatLevel(seconds: Double) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let m = seconds / 60.0
        if m < 5 { return 1 }
        if m < 15 { return 2 }
        if m < 30 { return 3 }
        if m < 60 { return 4 }
        if m < 120 { return 5 }
        return 6
    }

    private static func blend(_ base: (Double, Double, Double), _ target: (Double, Double, Double), _ t: Double)
        -> (Double, Double, Double) {
        (base.0 * (1 - t) + target.0 * t,
         base.1 * (1 - t) + target.1 * t,
         base.2 * (1 - t) + target.2 * t)
    }

    private static func toColor(_ rgb: (Double, Double, Double)) -> Color {
        Color(red: rgb.0 / 255.0, green: rgb.1 / 255.0, blue: rgb.2 / 255.0)
    }

    private static func rgbToHSB(_ rgb: (Double, Double, Double)) -> (h: Double, s: Double, b: Double) {
        let r = rgb.0 / 255.0, g = rgb.1 / 255.0, b = rgb.2 / 255.0
        let hi = max(r, max(g, b)), lo = min(r, min(g, b)), d = hi - lo
        var h = 0.0
        if d > 0 {
            if hi == r { h = ((g - b) / d + (g < b ? 6 : 0)) / 6.0 }
            else if hi == g { h = ((b - r) / d + 2) / 6.0 }
            else { h = ((r - g) / d + 4) / 6.0 }
        }
        let s = hi > 0 ? d / hi : 0
        return (h, s, hi)
    }

    private static func hsbToRGB(h: Double, s: Double, b: Double) -> (Double, Double, Double) {
        let scaled = h * 6.0
        let sector = Int(scaled.rounded(.towardZero))
        let f = scaled - Double(sector)
        let p = b * (1 - s), q = b * (1 - f * s), t = b * (1 - (1 - f) * s)
        let (r, g, bl): (Double, Double, Double)
        switch sector % 6 {
        case 0: (r, g, bl) = (b, t, p)
        case 1: (r, g, bl) = (q, b, p)
        case 2: (r, g, bl) = (p, b, t)
        case 3: (r, g, bl) = (p, q, b)
        case 4: (r, g, bl) = (t, p, b)
        default: (r, g, bl) = (b, p, q)
        }
        return (r * 255.0, g * 255.0, bl * 255.0)
    }

    /// 返回七级色阶对应颜色，自动兼容任意主题/自定义主色。
    static func color(level: Int, isDark: Bool, accent: UInt32 = AppAccent.defaultRGB) -> Color {
        let acc = (Double((accent >> 16) & 0xFF), Double((accent >> 8) & 0xFF), Double(accent & 0xFF))
        let (h, s, b) = rgbToHSB(acc)
        if isDark {
            let base = darkBaseRGB
            let core = hsbToRGB(h: h, s: max(s, min(1.0, s * 1.05)), b: max(b, 0.86))
            let peak = hsbToRGB(h: h, s: s * 0.56, b: min(1.0, max(b + 0.24, 0.96)))
            switch level {
            case 0: return toColor(base)
            case 1: return toColor(blend(base, core, 0.24))
            case 2: return toColor(blend(base, core, 0.44))
            case 3: return toColor(blend(base, core, 0.65))
            case 4: return toColor(blend(base, core, 0.85))
            case 5: return toColor(core)
            case 6: return toColor(blend(core, peak, 0.72))
            default: return toColor(base)
            }
        } else {
            let base = lightBaseRGB
            let deep = hsbToRGB(h: h, s: min(1.0, s * 1.12), b: max(0.38, b * 0.68))
            switch level {
            case 0: return toColor(base)
            case 1: return toColor(blend(base, acc, 0.18))
            case 2: return toColor(blend(base, acc, 0.36))
            case 3: return toColor(blend(base, acc, 0.56))
            case 4: return toColor(blend(base, acc, 0.78))
            case 5: return toColor(acc)
            case 6: return toColor(deep)
            default: return toColor(base)
            }
        }
    }

    /// 选中态描边色（高对比，最高档上仍清晰可见）
    static func selectionStroke(isDark: Bool) -> Color {
        isDark ? .white : NeiroTheme.textPrimary
    }
}

// MARK: - 热力图网格纯函数

/// 单个热力图单元格数据。
struct HeatCell: Sendable, Equatable {
    let date: Date
    let seconds: Double
    let level: Int
    init(date: Date, seconds: Double, level: Int) {
        self.date = date; self.seconds = seconds; self.level = level
    }
}

/// 月份标签使用月首真实列位置；冲突时由布局层优先显示后一个月。
struct HeatmapMonthLabel: Sendable, Equatable {
    let week: Int
    let span: Int
    let text: String
    init(week: Int, span: Int, text: String) {
        self.week = week; self.span = span; self.text = text
    }
}

/// 构建七行年度网格；闰年且年首偏移为六天时需要 54 列。
enum AnnualHeatGrid {

    /// 返回全年所需列数；无法构造年份时返回 53，实际网格仍为空。
    static func weekCount(year: Int, calendar: Calendar) -> Int {
        guard let firstDay = firstDayOfYear(year: year, calendar: calendar),
              let nextYearDay = calendar.date(byAdding: .year, value: 1, to: firstDay) else {
            return 53
        }
        let totalDays = calendar.dateComponents([.day], from: firstDay, to: nextYearDay).day ?? 365
        let offset = yearStartOffset(firstDay: firstDay, calendar: calendar)
        return Int((Double(offset + totalDays) / 7.0).rounded(.up))
    }

    /// 当前年裁至参考日所在周，历史年保留全年，未来年或无效年份返回零列。
    static func effectiveWeekCount(year: Int, calendar: Calendar, referenceDate: Date) -> Int {
        let currentYear = calendar.component(.year, from: referenceDate)
        if year > currentYear { return 0 }  // 未来年空
        guard let firstDay = firstDayOfYear(year: year, calendar: calendar),
              let nextYearDay = calendar.date(byAdding: .year, value: 1, to: firstDay) else { return 0 }
        let totalDays = calendar.dateComponents([.day], from: firstDay, to: nextYearDay).day ?? 365
        let offset = yearStartOffset(firstDay: firstDay, calendar: calendar)
        if year == currentYear {
            let dayFromYearStart = calendar.dateComponents([.day], from: firstDay, to: calendar.startOfDay(for: referenceDate)).day ?? (totalDays - 1)
            let cutoffDay = max(0, min(dayFromYearStart + 1, totalDays))
            return Int((Double(offset + cutoffDay) / 7.0).rounded(.up))
        }
        return Int((Double(offset + totalDays) / 7.0).rounded(.up))
    }

    /// 空格表示没有日期，不能渲染为零收听量的有效日期。
    static func isVisible(_ cell: HeatCell?) -> Bool { cell != nil }

    /// 按统计日构建列优先网格；当前年裁至参考日，历史年完整，未来年为空。
    /// - Parameters:
    ///   - year: 年份
    ///   - secondsByDay: [Date: Double] 每日收听秒数（Date 需为该日 startOfDay）
    ///   - calendar: 注入 Calendar（firstWeekday 决定行排列）
    ///   - referenceDate: 参考日期（当前年裁切到今天；历史年完整；未来年空）
    /// - Returns: [[HeatCell?]] 外层有效列数，内层 7 行；nil 为无日期（年首/当前周未来/年末空格）
    static func buildGrid(year: Int, secondsByDay: [Date: Double], calendar: Calendar,
                          referenceDate: Date = .distantFuture) -> [[HeatCell?]] {
        let currentYear = calendar.component(.year, from: referenceDate)
        if year > currentYear { return [] }
        guard let firstDay = firstDayOfYear(year: year, calendar: calendar),
              let nextYearDay = calendar.date(byAdding: .year, value: 1, to: firstDay) else {
            return []
        }
        let totalDays = calendar.dateComponents([.day], from: firstDay, to: nextYearDay).day ?? 365
        let offset = yearStartOffset(firstDay: firstDay, calendar: calendar)

        let cutoffDay: Int
        if year == currentYear {
            let dayFromYearStart = calendar.dateComponents([.day], from: firstDay, to: calendar.startOfDay(for: referenceDate)).day ?? (totalDays - 1)
            cutoffDay = max(0, min(dayFromYearStart + 1, totalDays))  // 含今天 → +1
        } else {
            cutoffDay = totalDays  // 历史年完整
        }

        let cols = Int((Double(offset + cutoffDay) / 7.0).rounded(.up))
        var grid = Array(repeating: Array(repeating: nil as HeatCell?, count: 7), count: cols)
        for dayOffset in 0..<cutoffDay {
            guard let date = calendar.date(byAdding: .day, value: dayOffset, to: firstDay) else { continue }
            let slot = dayOffset + offset
            let week = slot / 7
            let row = slot % 7
            guard week < cols else { continue }
            let secs = secondsByDay[calendar.startOfDay(for: date)] ?? 0
            grid[week][row] = HeatCell(date: date, seconds: secs, level: AnnualHeatPalette.heatLevel(seconds: secs))
        }
        return grid
    }

    /// 返回月份标签，保持月首真实列位置；span 只控制标签宽度。
    static func monthLabels(year: Int, calendar: Calendar) -> [HeatmapMonthLabel] {
        guard let firstDay = firstDayOfYear(year: year, calendar: calendar) else { return [] }
        let offset = yearStartOffset(firstDay: firstDay, calendar: calendar)
        let totalCols = weekCount(year: year, calendar: calendar)

        var rawWeeks: [Int] = []
        for m in 1...12 {
            var c = DateComponents()
            c.year = year; c.month = m; c.day = 1
            guard let monthStart = calendar.date(from: c) else {
                rawWeeks.append(rawWeeks.last ?? 0)
                continue
            }
            let dayOfYear = calendar.dateComponents([.day], from: firstDay, to: monthStart).day ?? 0
            rawWeeks.append((dayOfYear + offset) / 7)
        }

        // 同列月份仍需至少一列文本宽度，冲突由布局层处理。
        var labels: [HeatmapMonthLabel] = []
        for (idx, week) in rawWeeks.enumerated() {
            let nextRaw = (idx + 1 < rawWeeks.count) ? rawWeeks[idx + 1] : totalCols
            let span = max(1, nextRaw - week)
            let text = String(format: NeiroLocalization.string("%lld月"), idx + 1)
            labels.append(HeatmapMonthLabel(week: week, span: span, text: text))
        }
        return labels
    }

    /// 返回月首的真实网格列；无法构造日期时返回 nil。
    static func rawWeekOfMonth1(year: Int, month: Int, calendar: Calendar) -> Int? {
        guard let firstDay = firstDayOfYear(year: year, calendar: calendar) else { return nil }
        let offset = yearStartOffset(firstDay: firstDay, calendar: calendar)
        var c = DateComponents()
        c.year = year; c.month = month; c.day = 1
        guard let monthStart = calendar.date(from: c) else { return nil }
        let dayOfYear = calendar.dateComponents([.day], from: firstDay, to: monthStart).day ?? 0
        return (dayOfYear + offset) / 7
    }

    /// 优先定位最近活动列，其次参考日所在列、最后一个有效列；空网格返回零。
    static func latestNonEmptyWeek(_ grid: [[HeatCell?]], referenceDate: Date, calendar: Calendar) -> Int {
        let today = calendar.startOfDay(for: referenceDate)
        for week in grid.indices.reversed() {
            for row in 0..<7 {
                guard let cell = grid[week][row] else { continue }
                if cell.date <= today, cell.seconds > 0 { return week }
            }
        }
        for week in grid.indices.reversed() {
            for row in 0..<7 {
                guard let cell = grid[week][row] else { continue }
                if calendar.isDate(cell.date, inSameDayAs: today) { return week }
            }
        }
        for week in grid.indices.reversed() {
            if grid[week].contains(where: { $0 != nil }) { return week }
        }
        return 0
    }

    // MARK: - 私有辅助

    private static func firstDayOfYear(year: Int, calendar: Calendar) -> Date? {
        var c = DateComponents()
        c.year = year; c.month = 1; c.day = 1
        return calendar.date(from: c)
    }

    private static func yearStartOffset(firstDay: Date, calendar: Calendar) -> Int {
        let firstWeekday = calendar.firstWeekday
        let firstWeekdayIdx = calendar.component(.weekday, from: firstDay)
        return (firstWeekdayIdx - firstWeekday + 7) % 7
    }

    /// 同列月份标签优先显示后一个月，避免通过移动标签伪造日期位置。
    static func shouldDisplayLabel(_ labels: [HeatmapMonthLabel], at index: Int) -> Bool {
        guard index >= 0, index < labels.count else { return true }
        let week = labels[index].week
        return !labels[(index + 1)...].contains { $0.week == week }
    }
}

// MARK: - 年选择器纯组件

/// 由宿主提供可选年份与选中值的年份选择器。
struct YearPicker: View {
    @Binding var selectedYear: Int
    let availableYears: [Int]

    init(selectedYear: Binding<Int>, availableYears: [Int]) {
        self._selectedYear = selectedYear
        self.availableYears = availableYears
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(availableYears, id: \.self) { year in
                    Button {
                        selectedYear = year
                    } label: {
                        Text(String(year))
                            .neiroSelection(isSelected: selectedYear == year, compact: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(year) 年")
                    .accessibilityAddTraits(selectedYear == year ? .isSelected : [])
                }
            }
            .padding(.horizontal, 2)
        }
    }
}

// MARK: - 日期格式化缓存

/// 复用日期格式化器；锁保护缓存字典的读写与实例创建。
private final class HeatmapDateFormatterCache: @unchecked Sendable {
    private var cache: [String: DateFormatter] = [:]
    private let lock = NSLock()

    func formatter(calendar: Calendar, format: String) -> DateFormatter {
        let key = "\(calendar.identifier)-\(calendar.timeZone.identifier)-\(format)"
        lock.lock(); defer { lock.unlock() }
        if let existing = cache[key] { return existing }
        let df = DateFormatter()
        df.calendar = calendar
        df.locale = calendar.locale ?? .current
        df.dateFormat = format
        cache[key] = df
        return df
    }
}
private let formatterCache = HeatmapDateFormatterCache()

// MARK: - 年度热力图视图

/// 年度收听热力图，支持日期选择和滚动到最近活动。
struct AnnualListeningHeatmap: View {
    let year: Int
    let secondsByDay: [Date: Double]
    let calendar: Calendar
    let referenceDate: Date
    /// 刷新后递增以触发自动滚动，避免比较整份每日数据字典。
    let reloadToken: Int
    private let availableYears: [Int]
    private let onSelectYear: ((Int) -> Void)?
    @Binding var selectedDay: Date?
    @Environment(\.colorScheme) private var colorScheme
    @State private var positionedYear: Int?
    @State private var scrollTask: Task<Void, Never>?

    init(year: Int, secondsByDay: [Date: Double], calendar: Calendar = .current,
         referenceDate: Date = Date(),
         reloadToken: Int = 0,
         availableYears: [Int] = [],
         onSelectYear: ((Int) -> Void)? = nil,
         selectedDay: Binding<Date?> = .constant(nil)) {
        self.year = year
        self.secondsByDay = secondsByDay
        self.calendar = calendar
        self.referenceDate = referenceDate
        self.reloadToken = reloadToken
        self.availableYears = availableYears
        self.onSelectYear = onSelectYear
        self._selectedDay = selectedDay
    }

    /// 仅在热力图中固定周一起始，保留宿主日历的时区与语言。
    private var heatmapCalendar: Calendar {
        var c = calendar
        c.firstWeekday = 2
        return c
    }

    private var grid: [[HeatCell?]] {
        AnnualHeatGrid.buildGrid(year: year, secondsByDay: secondsByDay,
                                 calendar: heatmapCalendar, referenceDate: referenceDate)
    }

    private var monthLabelList: [HeatmapMonthLabel] {
        AnnualHeatGrid.monthLabels(year: year, calendar: heatmapCalendar)
    }

    private let cellSize: CGFloat = 12.5
    private let cellSpacing: CGFloat = 2.5

    private var gridTotalWidth: CGFloat {
        let cols = max(0, grid.count)
        return CGFloat(cols) * cellSize + CGFloat(max(0, cols - 1)) * cellSpacing
    }

    private var targetWeek: Int {
        AnnualHeatGrid.latestNonEmptyWeek(grid, referenceDate: referenceDate, calendar: heatmapCalendar)
    }

    var body: some View {
        let renderedGrid = grid
        VStack(alignment: .leading, spacing: 12) {
            heatmapHeader

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 5) {
                        monthLabelRow

                        HStack(spacing: cellSpacing) {
                            ForEach(renderedGrid.indices, id: \.self) { week in
                                VStack(spacing: cellSpacing) {
                                    ForEach(0..<7, id: \.self) { row in
                                        cellView(renderedGrid[week][row])
                                    }
                                }
                                .id(week) // ScrollViewReader 定位 id
                            }
                        }
                    }
                    .padding(.leading, 2)
                    .padding(.trailing, 18)
                    .padding(.vertical, 2)
                }
                .onAppear {
                    guard positionedYear != year else { return }
                    scrollToTarget(proxy, animate: false)
                }
                .onDisappear { scrollTask?.cancel() }
                .onChange(of: year) { _ in scrollToTarget(proxy, animate: true) }
                .onChange(of: reloadToken) { _ in scrollToTarget(proxy, animate: true) }
            }

            HStack {
                Spacer(minLength: 0)
                legend
            }
        }
    }

    private var heatmapHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(NeiroLocalization.string("收听日历"))
                .font(.callout.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)

            Spacer(minLength: 8)

            yearTrailingList
        }
    }

    /// 标题右侧无框点隔递增年份列表：2026 起向右自然增添（2026 · 2027 · 2028），选中项主题色加粗。
    private var yearTrailingList: some View {
        let baseYears = availableYears.isEmpty ? [year] : availableYears
        let ascendingYears = Array(Set(baseYears)).sorted()
        let showSuffix = ascendingYears.count == 1
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(ascendingYears.enumerated()), id: \.element) { idx, option in
                    if idx > 0 {
                        Text(verbatim: "·")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(NeiroTheme.textTertiary.opacity(0.6))
                    }
                    let isSelected = option == year
                    let label = showSuffix
                        ? String(format: NeiroLocalization.string("%lld年"), option)
                        : String(option)
                    Button {
                        if let onSelectYear, option != year {
                            onSelectYear(option)
                        }
                    } label: {
                        Text(label)
                            .font(.caption.weight(isSelected ? .semibold : .medium).monospacedDigit())
                            .foregroundStyle(isSelected ? NeiroTheme.accentText : NeiroTheme.textTertiary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(onSelectYear == nil)
                    .accessibilityLabel(Text(String(format: NeiroLocalization.string("%lld年"), option)))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
        .fixedSize(horizontal: ascendingYears.count <= 3, vertical: false)
    }

    // MARK: - 月份标签行

    private func isSuperseded(at index: Int) -> Bool {
        !AnnualHeatGrid.shouldDisplayLabel(monthLabelList, at: index)
    }

    private var monthLabelRow: some View {
        let cols = grid.count
        let lastVisibleIndex = monthLabelList.indices.last {
            monthLabelList[$0].week < cols && !isSuperseded(at: $0)
        }
        return ZStack(alignment: .topLeading) {
            ForEach(monthLabelList.indices, id: \.self) { i in
                let label = monthLabelList[i]
                if label.week < cols {
                    let clampedSpan = min(label.span, max(1, cols - label.week))
                    let x = CGFloat(label.week) * (cellSize + cellSpacing)
                    let w = CGFloat(clampedSpan) * cellSize + CGFloat(max(0, clampedSpan - 1)) * cellSpacing
                    if i == lastVisibleIndex {
                        if cols - label.week <= 2, gridTotalWidth >= 28 {
                            // 末月仅占 1–2 周时右贴合网格尾端，既不截断为省略号也不超出滚动到尾端的首屏视野。
                            Text(label.text)
                                .font(.caption2)
                                .foregroundStyle(NeiroTheme.textTertiary)
                                .fixedSize(horizontal: true, vertical: false)
                                .frame(width: gridTotalWidth, alignment: .trailing)
                        } else {
                            Text(label.text)
                                .font(.caption2)
                                .foregroundStyle(NeiroTheme.textTertiary)
                                .fixedSize(horizontal: true, vertical: false)
                                .offset(x: x, y: 0)
                        }
                    } else {
                        Text(label.text)
                            .font(.caption2)
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .frame(width: w, alignment: .leading)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .offset(x: x, y: 0)
                            .opacity(isSuperseded(at: i) ? 0 : 1)
                    }
                }
            }
        }
        .frame(width: gridTotalWidth, height: 12, alignment: .topLeading)
    }

    private func scrollToTarget(_ proxy: ScrollViewProxy, animate: Bool) {
        // 让出主执行器后再尝试滚动，给更新后的网格一次布局机会。
        let cols = grid.count
        guard cols > 0 else { return }
        let clamped = min(max(0, targetWeek), cols - 1)
        scrollTask?.cancel()
        let targetYear = year
        scrollTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            positionedYear = targetYear
            if animate {
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(clamped, anchor: .trailing)
                }
            } else {
                proxy.scrollTo(clamped, anchor: .trailing)
            }
        }
    }

    @ViewBuilder
    private func cellView(_ cell: HeatCell?) -> some View {
        if let cell {
            let isSel: Bool = {
                guard let sel = selectedDay else { return false }
                return heatmapCalendar.isDate(cell.date, inSameDayAs: sel)
            }()
            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                .fill(AnnualHeatPalette.color(level: cell.level, isDark: colorScheme == .dark,
                                              accent: AppearanceSettings.shared.effectiveAccentRGB))
                .frame(width: cellSize, height: cellSize)
                .overlay(
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .strokeBorder(AnnualHeatPalette.selectionStroke(isDark: colorScheme == .dark),
                                      lineWidth: isSel ? 1.5 : 0)
                )
                .contentShape(Rectangle())
                .onTapGesture { selectedDay = cell.date }
                .accessibilityLabel(accessibilityLabel(cell))
                .accessibilityAddTraits(isSel ? .isSelected : [])
        } else {
            // 无日期的格子必须透明，不能误显示为当天零收听量。
            RoundedRectangle(cornerRadius: 2)
                .fill(Color.clear)
                .frame(width: cellSize, height: cellSize)
        }
    }

    /// 无障碍标签：日期用本地化模板，其余走格式键。
    private func accessibilityLabel(_ cell: HeatCell?) -> String {
        guard let cell else { return NeiroLocalization.string("空") }
        let df = formatterCache.formatter(calendar: heatmapCalendar, format: "yyyy-MM-dd")
        let mins = Int(cell.seconds / 60)
        return String(format: NeiroLocalization.string("%@，%lld 分钟，%lld 级"),
                      df.string(from: cell.date), mins, cell.level)
    }

    private var legend: some View {
        HStack(spacing: 4) {
            Text("少").font(.caption2).foregroundStyle(NeiroTheme.textTertiary)
            ForEach(0..<7, id: \.self) { level in
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(AnnualHeatPalette.color(level: level, isDark: colorScheme == .dark,
                                                  accent: AppearanceSettings.shared.effectiveAccentRGB))
                    .frame(width: 9, height: 9)
            }
            Text("多").font(.caption2).foregroundStyle(NeiroTheme.textTertiary)
        }
    }
}
