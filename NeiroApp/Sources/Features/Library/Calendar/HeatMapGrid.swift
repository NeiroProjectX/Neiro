import SwiftUI

/// 按月份展示年度收听热力图。
/// 列数由容器实际宽度决定，周起始日遵循注入的日历。
/// 热力格命中范围与实际尺寸一致，避免密集网格的点击区域重叠。
struct HeatMapGrid: View {
    /// 月块列数（由容器宽度推导，外部传入）。
    let columns: Int
    let year: Int
    /// 已聚合的日统计（key 为 `statisticalDay` `yyyy-MM-dd`）。
    let dayStats: [String: ListeningDayStat]
    /// 注入 Calendar（决定 firstWeekday、时区、闰年）。
    let calendar: Calendar
    /// 当前选中的统计日字符串（`yyyy-MM-dd`）；nil 未选中。
    let selectedDay: String?
    let onSelectDay: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme

    /// 根据容器宽度决定月块列数，使分屏与窄屏布局无需推断设备类型。
    static func columnCount(forAvailableWidth width: CGFloat) -> Int {
        if width < 330 { return 1 }
        if width < 500 { return 2 }
        if width < 660 { return 3 }
        return 4
    }

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: columns), spacing: 12) {
            ForEach(months, id: \.self) { month in
                monthBlock(month)
            }
        }
    }

    // MARK: - 月块

    private func monthBlock(_ month: Int) -> some View {
        let label = calendar.standaloneMonthSymbols[month - 1]
        return VStack(alignment: .leading, spacing: 8) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
            dayCells(month)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .neiroCardSurface(cornerRadius: 8)
    }

    private func dayCells(_ month: Int) -> some View {
        let days = dayDates(month: month)
        guard let first = days.first else { return AnyView(EmptyView()) }
        let weekday = calendar.component(.weekday, from: first)
        let offset = (weekday - calendar.firstWeekday + 7) % 7
        let totalCells = offset + days.count
        let rowCount = Int(ceil(Double(totalCells) / 7))

        return AnyView(
            VStack(spacing: 2) {
                ForEach(0..<rowCount, id: \.self) { row in
                    HStack(spacing: 2) {
                        ForEach(0..<7, id: \.self) { col in
                            let index = row * 7 + col
                            if index < offset || index - offset >= days.count {
                                Color.clear.aspectRatio(1, contentMode: .fit)
                            } else {
                                dayCell(days[index - offset])
                            }
                        }
                    }
                }
            }
        )
    }

    private func dayCell(_ date: Date) -> some View {
        let day = calendar.dayKey(date)
        let stat = dayStats[day]
        let duration = stat?.durationSeconds ?? 0
        let level = ListeningStatistics.levelFor(durationSeconds: duration)
        let isSelected = selectedDay == day
        let isDark = colorScheme == .dark

        return Button {
            onSelectDay(day)
        } label: {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(HeatPalette.color(level: level, isDark: isDark,
                                        accent: AppearanceSettings.shared.effectiveAccentRGB))
                .aspectRatio(1, contentMode: .fit)
                .overlay(
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .strokeBorder(HeatPalette.selectionStroke(isDark: isDark), lineWidth: isSelected ? 1.8 : 0)
                )
                .contentShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel(day: day, duration: duration, level: level, isSelected: isSelected))
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : [.isButton])
    }

    // MARK: - 无障碍

    private func accessibilityLabel(day: String, duration: Double, level: Int, isSelected: Bool) -> String {
        let minutes = Int((duration.isFinite ? duration : 0) / 60)
        let levelText: String
        switch level {
        case 0: levelText = "无收听"
        case 1: levelText = "少量收听"
        case 2: levelText = "中等收听"
        case 3: levelText = "较多收听"
        default: levelText = "大量收听"
        }
        let selected = isSelected ? "，已选中" : ""
        return "\(day)，\(minutes)分钟，\(levelText)\(selected)"
    }

    // MARK: - 日期工具

    private var months: [Int] { Array(1...12) }

    private func dayDates(month: Int) -> [Date] {
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = 1
        guard let first = calendar.date(from: comps) else { return [] }
        let range = calendar.range(of: .day, in: .month, for: first) ?? 1..<29
        return range.compactMap { d in
            var c = DateComponents()
            c.year = year
            c.month = month
            c.day = d
            return calendar.date(from: c)
        }
    }
}

// MARK: - 日期格式化

private extension Calendar {
    /// 返回 `yyyy-MM-dd` 统计日字符串（用于与 `dayStats` key 对齐）。
    func dayKey(_ date: Date) -> String {
        let comps = dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 0
        let m = comps.month ?? 0
        let d = comps.day ?? 0
        return String(format: "%04d-%02d-%02d", y, m, d)
    }
}

// MARK: - 热力图色阶

/// 计算随收听强度单调加深的热力图色阶。
/// 使用浅深模式各自固定的 RGB 基底，避免动态颜色未解析时 `getRed` 失败返回黑色。
/// 按 `base*(1-r)+accent*r` 混色，确保比例始终表示强调色占比。
enum HeatPalette {
    /// 归一化 RGB。
    struct RGB: Equatable {
        let r: Double
        let g: Double
        let b: Double
    }

    static var accentRGB: RGB { rgb(AppAccent.defaultRGB) }

    private static func rgb(_ value: UInt32) -> RGB {
        RGB(r: Double((value >> 16) & 0xFF) / 255,
            g: Double((value >> 8) & 0xFF) / 255,
            b: Double(value & 0xFF) / 255)
    }

    static func baseRGB(isDark: Bool) -> RGB {
        isDark
            ? RGB(r: 44.0 / 255.0, g: 44.0 / 255.0, b: 46.0 / 255.0)
            : RGB(r: 242.0 / 255.0, g: 242.0 / 255.0, b: 247.0 / 255.0)
    }

    /// 线性混色：`base*(1-accentRatio)+accent*accentRatio`。
    static func blend(base: RGB, accent: RGB, accentRatio: Double) -> RGB {
        RGB(
            r: base.r * (1 - accentRatio) + accent.r * accentRatio,
            g: base.g * (1 - accentRatio) + accent.g * accentRatio,
            b: base.b * (1 - accentRatio) + accent.b * accentRatio
        )
    }

    /// 返回收听等级的颜色；等级越高，强调色占比越大。
    static func heatRGB(level: Int, isDark: Bool, accent: RGB = accentRGB) -> RGB {
        let base = baseRGB(isDark: isDark)
        switch level {
        case 0: return base
        case 1: return blend(base: base, accent: accent, accentRatio: 0.25)
        case 2: return blend(base: base, accent: accent, accentRatio: 0.45)
        case 3: return blend(base: base, accent: accent, accentRatio: 0.70)
        default: return blend(base: base, accent: accent, accentRatio: 1.0)
        }
    }

    /// 选中态高对比描边色：深色白、浅色近黑，确保 Level 4 上可见。
    static func selectionStroke(isDark: Bool) -> Color {
        isDark ? .white : NeiroTheme.textPrimary
    }

    /// level → Color（供 View 使用）。
    static func color(level: Int, isDark: Bool, accent: UInt32 = AppAccent.defaultRGB) -> Color {
        let c = heatRGB(level: level, isDark: isDark, accent: rgb(accent))
        return Color(red: c.r, green: c.g, blue: c.b)
    }
}
