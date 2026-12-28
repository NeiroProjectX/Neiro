import SwiftUI

/// 应用共享的语义配色。
enum NeiroTheme {
    // 计算属性让视图追踪主色变化。
    @MainActor static var accentCrimson: Color { AppearanceSettings.shared.effectiveAccentColor }
    @MainActor static var accentUIColor: UIColor { AppearanceSettings.shared.effectiveAccentUIColor }
    @MainActor static var accentText: Color {
        let appearance = AppearanceSettings.shared
        let light = appearance.accentTextRGB(isDark: false)
        let dark = appearance.accentTextRGB(isDark: true)
        return Color(uiColor: UIColor { traits in
            let adjusted = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((adjusted >> 16) & 0xFF) / 255,
                           green: CGFloat((adjusted >> 8) & 0xFF) / 255,
                           blue: CGFloat(adjusted & 0xFF) / 255, alpha: 1)
        })
    }
    @MainActor static var accent: Color { accentCrimson }

    private static let lightBackgroundRGB: UInt32 = 0xF5F5F7
    private static let darkBackgroundRGB: UInt32 = 0x101013
    static let background = adaptiveColor(light: lightBackgroundRGB, dark: darkBackgroundRGB)
    static let surface = adaptiveColor(light: 0xFFFFFF, dark: 0x1B1A1E)
    static let cardBackground = surface
    static let controlFill = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor.white.withAlphaComponent(0.08) : .secondarySystemFill
    })
    static let hairline = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor.white.withAlphaComponent(0.10) : UIColor.black.withAlphaComponent(0.06)
    })

    static let textPrimary = adaptiveColor(light: 0x201D24, dark: 0xF5F2F7)
    static let textSecondary = adaptiveColor(light: 0x55515A, dark: 0xCAC5CF)
    static let textTertiary = adaptiveColor(light: 0x5E5963, dark: 0xB6B0BD)
    static let warningText = adaptiveColor(light: 0xAD5B05, dark: 0xF0B450)
    static let successText = adaptiveColor(light: 0x326243, dark: 0x98CCA9)
    static let listenedMinutesText = adaptiveColor(light: 0x0F6E6E, dark: 0x67D1CC)
    static let infoText = adaptiveColor(light: 0x2E5C7F, dark: 0x82BADF)
    static let logDebugText = adaptiveColor(light: 0x624B9A, dark: 0xBCA6F8)
    static let dangerText = adaptiveColor(light: 0xBE4041, dark: 0xEF8283)
    static let destructiveAccent = adaptiveColor(light: 0xBE4041, dark: 0xBE4041)
    static let starColor = adaptiveColor(light: 0xE6AB28, dark: 0xF0C66B)

    // MARK: - 存储仪表色谱
    /// 临时缓存：薄红珊瑚。
    static let storageTempCache = Color(red: 232 / 255, green: 122 / 255, blue: 144 / 255)
    /// 音频缓存：藤紫幽兰。
    static let storageAudioCache = Color(red: 138 / 255, green: 107 / 255, blue: 190 / 255)
    /// 图片缓存：翡翠青绿。
    static let storageImageCache = Color(red: 50 / 255, green: 165 / 255, blue: 132 / 255)

    // 仅用于有稳定暗衬的封面、歌词和媒体画布，不用于普通浅色页面。
    static let mediaPrimary = Color.white
    static let mediaSecondary = Color.white.opacity(0.82)
    static let mediaScrim = Color.black.opacity(0.70)

    // MARK: - 播放进度条配色

    /// 进度条已缓冲未播放区段的中性灰颜色。
    /// 在深色与浅色外观下分别适配对比度。
    static let bufferNeutral = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.34)
            : UIColor(red: 124 / 255, green: 120 / 255, blue: 128 / 255, alpha: 0.32)
    })

    @MainActor static func selectionFill(_ isSelected: Bool) -> Color {
        isSelected ? accentCrimson : controlFill
    }

    static func selectionForeground(_ isSelected: Bool) -> Color {
        isSelected ? .white : textSecondary
    }

    static func adaptiveColor(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: adaptiveUIColor(light: light, dark: dark))
    }

    /// 基于给定背景计算满足对比度要求的可读文本衍生色。
    static func readableTextColor(_ color: Color,
                                  on backgrounds: [Color],
                                  isDark: Bool) -> Color {
        let target = isDark ? Color.white : Color.black
        var current = color
        for _ in 0..<12 {
            if backgrounds.allSatisfy({ contrastRatio(current, $0, isDark: isDark) >= minimumTextContrast }) {
                return current
            }
            current = blend(current, with: target, ratio: 0.18, isDark: isDark)
        }
        return current
    }

    /// 正文文字的最低对比度（WCAG AA，小号字）。
    static let minimumTextContrast: Double = 4.5

    /// 两色的 WCAG 相对亮度对比度。
    static func contrastRatio(_ lhs: Color, _ rhs: Color, isDark: Bool = false) -> Double {
        let a = relativeLuminance(lhs, isDark: isDark)
        let b = relativeLuminance(rhs, isDark: isDark)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    private static func blend(_ base: Color, with target: Color, ratio: Double, isDark: Bool = false) -> Color {
        let b = rgbaComponents(base, isDark: isDark)
        let t = rgbaComponents(target, isDark: isDark)
        let k = min(1, max(0, ratio))
        return Color(red: b.0 + (t.0 - b.0) * k,
                     green: b.1 + (t.1 - b.1) * k,
                     blue: b.2 + (t.2 - b.2) * k)
    }

    private static func relativeLuminance(_ color: Color, isDark: Bool = false) -> Double {
        let components = rgbaComponents(color, isDark: isDark)
        func channel(_ value: Double) -> Double {
            value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(components.0)
            + 0.7152 * channel(components.1)
            + 0.0722 * channel(components.2)
    }

    private static func rgbaComponents(_ color: Color, isDark: Bool = false) -> (Double, Double, Double) {
        // 按目标外观 trait 解析动态色，使深浅模式各自使用真实背景亮度。
        let traits = UITraitCollection(userInterfaceStyle: isDark ? .dark : .light)
        let resolved = UIColor(color).resolvedColor(with: traits)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if resolved.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return (Double(r), Double(g), Double(b))
        }
        // 非 RGB 色彩空间（如灰度）退化为 sRGB 重解析。
        let srgb = UIColor(cgColor: resolved.cgColor).resolvedColor(with: traits)
        guard srgb.getRed(&r, green: &g, blue: &b, alpha: &a) else {
            return (0, 0, 0)
        }
        return (Double(r), Double(g), Double(b))
    }

    private static func adaptiveUIColor(light: UInt32, dark: UInt32) -> UIColor {
        UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((rgb >> 16) & 0xFF) / 255,
                           green: CGFloat((rgb >> 8) & 0xFF) / 255,
                           blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
        }
    }
}

/// 统一的玻璃表面容器。
/// 通过统一玻璃修饰器共用系统材质与反光边缘。
struct GlassSurface<Content: View>: View {
    let cornerRadius: CGFloat
    @ViewBuilder var content: () -> Content

    init(cornerRadius: CGFloat = 16, @ViewBuilder content: @escaping () -> Content) {
        self.cornerRadius = cornerRadius
        self.content = content
    }

    var body: some View {
        content()
            .neiroGlassSurface(
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
                interactive: false
            )
    }
}
