import SwiftUI
import UIKit
import Observation
import CoreFoundation

enum AppColorMode: String, CaseIterable, Identifiable {
    case system, dark, light

    var id: String { rawValue }
    /// 语言表的键（中文原文）。需要 `String` 的场合由此解析，不要转换 `LocalizedStringKey`。
    var localizationKey: String {
        switch self {
        case .system: "系统"
        case .dark: "深色"
        case .light: "浅色"
        }
    }
    /// 界面文案：`LocalizedStringKey` 才会查 `Localizable.strings`（`String` 会原样显示中文）。
    var title: LocalizedStringKey { LocalizedStringKey(localizationKey) }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .dark: .dark
        case .light: .light
        }
    }
}

enum AppAccent: String, CaseIterable, Identifiable {
    case crimson, torigaki
    case rikyucha = "rikyucha_opt"
    case forest, seiji, fukagawanezumi, zhuyue, dawn
    case eveningMauve = "evening_mauve"
    case indigoEyebrow = "indigo_eyebrow"
    case nisemurasaki, sakuranezumi, custom

    static let defaultRGB: UInt32 = 0xBE4041

    var id: String { rawValue }
    // 存储标识保持稳定；展示色与按钮填色分离，后者须满足白字对比度。
    // title 为界面文案，使用 LocalizedStringKey 以便查表翻译。
    private var palette: (title: LocalizedStringKey, origin: UInt32, light: UInt32, dark: UInt32)? {
        switch self {
        case .crimson: ("绯红", Self.defaultRGB, Self.defaultRGB, 0xE06667)
        case .forest: ("森息", 0x5DAC81, 0x5DAC81, 0x5DAC81)
        case .seiji: ("汽水", 0x69B0AC, 0x2B7873, 0x79D1CB)
        case .dawn: ("星轨", 0x8BA3C7, 0x3B699E, 0x91B9F0)
        case .zhuyue: ("竹月", 0x7F9FAF, 0x3D687A, 0x8EC2DB)
        case .eveningMauve: ("月白", 0xA4ABD6, 0x545E9C, 0xACB5EE)
        case .indigoEyebrow: ("深黛", 0x45465E, 0x45465E, 0x9A9CD6)
        case .rikyucha: ("红茶", 0x897D55, 0x71683A, 0xD8C888)
        case .sakuranezumi: ("樱雪", 0xB19693, 0x8C6763, 0xD6B4AF)
        case .torigaki: ("夕暮", 0xC45A3E, 0xAB4B2E, 0xE6896E)
        case .nisemurasaki: ("真宵", 0x562E37, 0x7A3241, 0xCE7788)
        case .fukagawanezumi: ("雨夜", 0x77969A, 0x466C70, 0x8DB6BA)
        case .custom: nil
        }
    }

    /// 界面文案；自定义主色无预设名，回落到可翻译的「自定义」。
    var title: LocalizedStringKey { palette?.title ?? "自定义" }
    var originRGB: UInt32? { palette?.origin }
    var lightRGB: UInt32? { palette?.light }
    var darkRGB: UInt32? { palette?.dark }
    var presetRGB: UInt32? { lightRGB }

    static func restored(from rawValue: String) -> AppAccent? {
        switch rawValue {
        case "blue": .dawn
        case "violet": .eveningMauve
        case "green": .seiji
        case "amber": .rikyucha
        default: AppAccent(rawValue: rawValue)
        }
    }
}

/// 保留用户选色，仅在应用主色时降低亮度以支持白字控件。
enum AccentColorContrast {
    static func whiteTextContrast(rgb: UInt32) -> Double {
        1.05 / (luminance(rgb) + 0.05)
    }

    private static func luminance(_ rgb: UInt32) -> Double {
        let channels = [16, 8, 0].map { shift -> Double in
            let value = Double((rgb >> shift) & 0xFF) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
    }

    static func contrast(foreground: UInt32, background: UInt32) -> Double {
        let first = luminance(foreground), second = luminance(background)
        return (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }

    /// 文本独立于按钮底色适配，避免黑色自定义主色在深色页面消失。
    static func readableTextRGB(_ rgb: UInt32, background: UInt32) -> UInt32 {
        guard contrast(foreground: rgb, background: background) < 4.5 else { return rgb }
        let endpoint: Double = luminance(background) < 0.5 ? 255 : 0
        var lower = 0.0, upper = 1.0
        var result: UInt32 = endpoint == 255 ? 0xFFFFFF : 0
        for _ in 0..<24 {
            let ratio = (lower + upper) / 2
            let channels = [16, 8, 0].map { shift -> UInt32 in
                let original = Double((rgb >> shift) & 0xFF)
                return UInt32((original * (1 - ratio) + endpoint * ratio).rounded())
            }
            let candidate = (channels[0] << 16) | (channels[1] << 8) | channels[2]
            if contrast(foreground: candidate, background: background) >= 4.5 {
                upper = ratio
                result = candidate
            } else {
                lower = ratio
            }
        }
        return result
    }

    static func readableRGB(_ rgb: UInt32) -> UInt32 {
        precondition(rgb <= 0xFFFFFF, "Accent RGB must be a 24-bit color")
        guard whiteTextContrast(rgb: rgb) < 4.5 else { return rgb }
        var lower = 0.0
        var upper = 1.0
        var result: UInt32 = 0
        for _ in 0..<24 {
            let scale = (lower + upper) / 2
            let red = UInt32(Double((rgb >> 16) & 0xFF) * scale)
            let green = UInt32(Double((rgb >> 8) & 0xFF) * scale)
            let blue = UInt32(Double(rgb & 0xFF) * scale)
            let candidate = (red << 16) | (green << 8) | blue
            if whiteTextContrast(rgb: candidate) >= 4.5 {
                lower = scale
                result = candidate
            } else {
                upper = scale
            }
        }
        return result
    }
}

/// 外观偏好的唯一存储，视图直接观察变更，不重建播放器或导航容器。
@MainActor
@Observable
final class AppearanceSettings {
    static let shared = AppearanceSettings()
    static let modeKey = "neiro.appearance.mode"
    static let accentKey = "neiro.appearance.accent"
    static let customRGBKey = "neiro.appearance.customRGB"
    static let pipFollowsAppearanceKey = "neiro.appearance.pipFollowsAppearance"
    static let pipBackgroundRGBKey = "neiro.appearance.pipBackgroundRGB"
    static let pipTextRGBKey = "neiro.appearance.pipTextRGB"
    static let savedColorSwatchesKey = "neiro.appearance.savedColorSwatches"

    static let defaultPiPDarkBackgroundRGB: UInt32 = 0x000000
    static let defaultPiPDarkTextRGB: UInt32 = 0xFFFFFF
    static let defaultPiPLightBackgroundRGB: UInt32 = 0xFFFFFF
    static let defaultPiPLightTextRGB: UInt32 = 0x000000
    static let maxSavedColorSwatches = 11
    static let defaultSavedColorSwatches: [UInt32] = [
        0x000000, 0x161D29, 0x26181E, 0xF6F4EF,
        0xFFFFFF, 0xF2DFB4, 0xA8D8D2, 0x39C5BB
    ]

    private(set) var mode: AppColorMode
    private(set) var accent: AppAccent
    private(set) var customRGB: UInt32
    private(set) var pipFollowsAppearance: Bool
    private(set) var pipBackgroundRGB: UInt32
    private(set) var pipTextRGB: UInt32
    private(set) var savedColorSwatches: [UInt32]
    private let defaults: UserDefaults
    /// 缓存前台活跃期探测到的系统深浅色，避免多任务切换快照引发界面瞬时反色。
    @ObservationIgnored private var lastActiveSystemIsDark: Bool?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        mode = defaults.string(forKey: Self.modeKey).flatMap(AppColorMode.init(rawValue:)) ?? .system
        let storedAccent = defaults.string(forKey: Self.accentKey)
        accent = storedAccent.flatMap(AppAccent.restored(from:)) ?? .crimson
        customRGB = Self.storedRGB(defaults.object(forKey: Self.customRGBKey)) ?? AppAccent.defaultRGB
        pipFollowsAppearance = Self.storedBool(defaults.object(forKey: Self.pipFollowsAppearanceKey)) ?? true
        pipBackgroundRGB = Self.storedRGB(defaults.object(forKey: Self.pipBackgroundRGBKey)) ?? Self.defaultPiPDarkBackgroundRGB
        pipTextRGB = Self.storedRGB(defaults.object(forKey: Self.pipTextRGBKey)) ?? Self.defaultPiPDarkTextRGB
        savedColorSwatches = Self.storedSwatches(defaults.string(forKey: Self.savedColorSwatchesKey))
            ?? Self.defaultSavedColorSwatches
        if let storedAccent, AppAccent.restored(from: storedAccent) != nil, storedAccent != accent.rawValue {
            defaults.set(accent.rawValue, forKey: Self.accentKey)
        }
    }

    var effectiveAccentRGB: UInt32 {
        AccentColorContrast.readableRGB(accent.presetRGB ?? customRGB)
    }

    func accentTextRGB(isDark: Bool) -> UInt32 {
        let rgb = (isDark ? accent.darkRGB : accent.lightRGB) ?? customRGB
        // 同时覆盖页面与卡片；浅色页面比白卡、深色卡片比页面更难取得对比。
        return AccentColorContrast.readableTextRGB(rgb, background: isDark ? 0x1B1A1E : 0xF5F5F7)
    }

    var effectiveAccentUIColor: UIColor {
        Self.uiColor(from: effectiveAccentRGB)
    }

    var effectiveAccentColor: Color { Color(uiColor: effectiveAccentUIColor) }

    /// 按当前设置解析悬浮歌词实际背景与文字颜色；默认跟随应用深浅色，浅色白底黑字、深色黑底白字。
    func resolvedPiPColors(isDarkSystemStyle: Bool? = nil) -> (background: UInt32, text: UInt32) {
        guard pipFollowsAppearance else {
            return (pipBackgroundRGB, pipTextRGB)
        }
        let isDark: Bool
        switch mode {
        case .dark: isDark = true
        case .light: isDark = false
        case .system:
            let resolved: Bool
            if let isDarkSystemStyle {
                resolved = isDarkSystemStyle
            } else if UIApplication.shared.applicationState == .active {
                let current = Self.currentSystemIsDark()
                lastActiveSystemIsDark = current
                resolved = current
            } else {
                resolved = Self.currentScreenIsDark() ?? lastActiveSystemIsDark ?? Self.currentSystemIsDark()
            }
            isDark = resolved
        }
        return isDark
            ? (Self.defaultPiPDarkBackgroundRGB, Self.defaultPiPDarkTextRGB)
            : (Self.defaultPiPLightBackgroundRGB, Self.defaultPiPLightTextRGB)
    }

    nonisolated static func uiColor(from rgb: UInt32) -> UIColor {
        UIColor(red: CGFloat((rgb >> 16) & 0xFF) / 255,
                green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }

    nonisolated static func swiftUIColor(from rgb: UInt32) -> Color {
        Color(.sRGB, red: Double((rgb >> 16) & 0xFF) / 255,
              green: Double((rgb >> 8) & 0xFF) / 255,
              blue: Double(rgb & 0xFF) / 255, opacity: 1)
    }

    /// 统一将 24 位 RGB 整数格式化为 `#RRGGBB` 大写十六进制字符串。
    nonisolated static func hexString(from rgb: UInt32) -> String {
        String(format: "#%06X", rgb & 0xFFFFFF)
    }

    /// 返回当前最优先的前台窗口场景（活跃优先，其次非活跃，再回落首个已连接场景）。
    static func activeWindowScene() -> UIWindowScene? {
        let windowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return windowScenes.first { $0.activationState == .foregroundActive }
            ?? windowScenes.first { $0.activationState == .foregroundInactive }
            ?? windowScenes.first
    }

    /// 返回当前优先窗口场景中的主窗口。
    static func activeKeyWindow() -> UIWindow? {
        guard let scene = activeWindowScene() else { return nil }
        return scene.windows.first { $0.isKeyWindow } ?? scene.windows.first
    }

    /// 读取屏幕级系统明暗状态，避免多任务快照阶段单窗口的临时覆写。
    static func currentScreenIsDark() -> Bool? {
        if let style = activeWindowScene()?.screen.traitCollection.userInterfaceStyle,
           style != .unspecified {
            return style == .dark
        }
        return nil
    }

    static func currentSystemIsDark() -> Bool {
        if let screenDark = currentScreenIsDark() {
            return screenDark
        }
        if UIApplication.shared.applicationState == .active,
           let style = activeKeyWindow()?.traitCollection.userInterfaceStyle,
           style != .unspecified {
            return style == .dark
        }
        return UITraitCollection.current.userInterfaceStyle == .dark
    }

    private static func storedRGB(_ value: Any?) -> UInt32? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue
        guard value.isFinite, value >= 0, value <= 0xFFFFFF,
              value.rounded(.towardZero) == value else { return nil }
        return UInt32(value)
    }

    private static func storedBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func storedSwatches(_ raw: String?) -> [UInt32]? {
        guard let raw else { return nil }
        if raw.isEmpty { return [] }
        var seen: Set<UInt32> = []
        var parsed: [UInt32] = []
        for token in raw.split(separator: ",") {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count == 6, let value = UInt32(trimmed, radix: 16), value <= 0xFFFFFF else { continue }
            if seen.insert(value).inserted {
                parsed.append(value)
                if parsed.count >= maxSavedColorSwatches { break }
            }
        }
        return parsed.isEmpty ? nil : parsed
    }

    private static func serializedSwatches(_ swatches: [UInt32]) -> String {
        swatches.map { String(format: "%06X", $0 & 0xFFFFFF) }.joined(separator: ",")
    }

    func setMode(_ mode: AppColorMode) {
        guard self.mode != mode else { return }
        self.mode = mode
        defaults.set(mode.rawValue, forKey: Self.modeKey)
    }

    func setAccent(_ accent: AppAccent) {
        guard self.accent != accent else { return }
        self.accent = accent
        defaults.set(accent.rawValue, forKey: Self.accentKey)
    }

    func setCustomRGB(_ rgb: UInt32) {
        precondition(rgb <= 0xFFFFFF, "Accent RGB must be a 24-bit color")
        guard customRGB != rgb || accent != .custom else { return }
        customRGB = rgb
        defaults.set(Int(rgb), forKey: Self.customRGBKey)
        setAccent(.custom)
    }

    func setPiPBackgroundRGB(_ rgb: UInt32, isDarkSystemStyle: Bool? = nil) {
        precondition(rgb <= 0xFFFFFF, "PiP background RGB must be a 24-bit color")
        if pipFollowsAppearance {
            // 首次切为自定义配色时锁定另一通道当前色，避免文字或底色突变。
            pipTextRGB = resolvedPiPColors(isDarkSystemStyle: isDarkSystemStyle).text
            defaults.set(Int(pipTextRGB), forKey: Self.pipTextRGBKey)
            pipFollowsAppearance = false
            defaults.set(false, forKey: Self.pipFollowsAppearanceKey)
        } else if pipBackgroundRGB == rgb {
            return
        }
        pipBackgroundRGB = rgb
        defaults.set(Int(rgb), forKey: Self.pipBackgroundRGBKey)
    }

    func setPiPTextRGB(_ rgb: UInt32, isDarkSystemStyle: Bool? = nil) {
        precondition(rgb <= 0xFFFFFF, "PiP text RGB must be a 24-bit color")
        if pipFollowsAppearance {
            pipBackgroundRGB = resolvedPiPColors(isDarkSystemStyle: isDarkSystemStyle).background
            defaults.set(Int(pipBackgroundRGB), forKey: Self.pipBackgroundRGBKey)
            pipFollowsAppearance = false
            defaults.set(false, forKey: Self.pipFollowsAppearanceKey)
        } else if pipTextRGB == rgb {
            return
        }
        pipTextRGB = rgb
        defaults.set(Int(rgb), forKey: Self.pipTextRGBKey)
    }

    func resetPiPColors() {
        pipFollowsAppearance = true
        pipBackgroundRGB = Self.defaultPiPDarkBackgroundRGB
        pipTextRGB = Self.defaultPiPDarkTextRGB
        defaults.set(true, forKey: Self.pipFollowsAppearanceKey)
        defaults.set(Int(pipBackgroundRGB), forKey: Self.pipBackgroundRGBKey)
        defaults.set(Int(pipTextRGB), forKey: Self.pipTextRGBKey)
    }

    func addSavedColorSwatch(_ rgb: UInt32) {
        precondition(rgb <= 0xFFFFFF, "Swatch RGB must be a 24-bit color")
        guard !savedColorSwatches.contains(rgb) else { return }
        var next = savedColorSwatches
        if next.count >= Self.maxSavedColorSwatches {
            next.removeFirst()
        }
        next.append(rgb)
        savedColorSwatches = next
        defaults.set(Self.serializedSwatches(next), forKey: Self.savedColorSwatchesKey)
    }

    func removeSavedColorSwatch(_ rgb: UInt32) {
        let next = savedColorSwatches.filter { $0 != rgb }
        guard next.count != savedColorSwatches.count else { return }
        savedColorSwatches = next
        defaults.set(Self.serializedSwatches(next), forKey: Self.savedColorSwatchesKey)
    }

    /// 供备份还原后一次性同步内存中的全部外观状态。
    func reloadFromDefaults(_ source: UserDefaults = .standard) {
        let restoredMode = source.string(forKey: Self.modeKey).flatMap(AppColorMode.init(rawValue:)) ?? .system
        let restoredAccent = source.string(forKey: Self.accentKey).flatMap(AppAccent.restored(from:)) ?? .crimson
        let restoredCustom = Self.storedRGB(source.object(forKey: Self.customRGBKey)) ?? AppAccent.defaultRGB
        let restoredFollows = Self.storedBool(source.object(forKey: Self.pipFollowsAppearanceKey)) ?? true
        let restoredPiPBg = Self.storedRGB(source.object(forKey: Self.pipBackgroundRGBKey)) ?? Self.defaultPiPDarkBackgroundRGB
        let restoredPiPText = Self.storedRGB(source.object(forKey: Self.pipTextRGBKey)) ?? Self.defaultPiPDarkTextRGB
        let restoredSwatches = Self.storedSwatches(source.string(forKey: Self.savedColorSwatchesKey))
            ?? Self.defaultSavedColorSwatches
        mode = restoredMode
        accent = restoredAccent
        customRGB = restoredCustom
        pipFollowsAppearance = restoredFollows
        pipBackgroundRGB = restoredPiPBg
        pipTextRGB = restoredPiPText
        savedColorSwatches = restoredSwatches
    }
}
