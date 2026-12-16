import SwiftUI
import CoreImage
import UIKit

/// 宝石流光统一深调卡片与外围衬底配色。
struct JewelFlowPalette: Equatable, Sendable {
    let baseTop: UIColor
    let baseBottom: UIColor
    let blobPrimary: UIColor
    let blobSecondary: UIColor
    let blobAccent: UIColor
    let artworkGlow: UIColor
    let scissorsLoop: UIColor
    let lightOuterTop: UIColor
    let lightOuterBottom: UIColor
    let darkOuter: UIColor

    static var fallback: JewelFlowPalette {
        JewelFlowPalette(
            baseTop: UIColor(hue: 0.62, saturation: 0.14, brightness: 0.28, alpha: 1),
            baseBottom: UIColor(hue: 0.65, saturation: 0.12, brightness: 0.18, alpha: 1),
            blobPrimary: UIColor(hue: 0.62, saturation: 0.18, brightness: 0.38, alpha: 1),
            blobSecondary: UIColor(hue: 0.68, saturation: 0.14, brightness: 0.32, alpha: 1),
            blobAccent: UIColor(hue: 0.58, saturation: 0.12, brightness: 0.26, alpha: 1),
            artworkGlow: UIColor(hue: 0.62, saturation: 0.16, brightness: 0.42, alpha: 1),
            scissorsLoop: UIColor(hue: 0.62, saturation: 0.12, brightness: 0.98, alpha: 1),
            lightOuterTop: UIColor(hue: 0.62, saturation: 0.03, brightness: 0.95, alpha: 1),
            lightOuterBottom: UIColor(hue: 0.65, saturation: 0.03, brightness: 0.91, alpha: 1),
            darkOuter: UIColor(hue: 0.62, saturation: 0.12, brightness: 0.085, alpha: 1)
        )
    }
}

/// 封面配色：歌词暗底、浅色调色板与统一深调宝石流光配色。
struct ArtworkPalette: Sendable {
    let lyricsSurface: UIColor
    let lightSurface: UIColor
    let lightSecondarySurface: UIColor
    let lightAccent: UIColor?
    let lightSecondaryAccent: UIColor?
    let jewelFlow: JewelFlowPalette

    init(
        lyricsSurface: UIColor,
        lightSurface: UIColor,
        lightSecondarySurface: UIColor,
        lightAccent: UIColor?,
        lightSecondaryAccent: UIColor?,
        jewelFlow: JewelFlowPalette = .fallback
    ) {
        self.lyricsSurface = lyricsSurface
        self.lightSurface = lightSurface
        self.lightSecondarySurface = lightSecondarySurface
        self.lightAccent = lightAccent
        self.lightSecondaryAccent = lightSecondaryAccent
        self.jewelFlow = jewelFlow
    }
}

/// 已播放进度条配色模型，包含封面提取的 2-4 个主要颜色。
/// 空数组表示无可用配色，调用方回退至单色样式。
struct ArtworkPlayedPalette: Equatable {
    let colors: [UIColor]

    init(colors: [UIColor]) {
        self.colors = colors
    }

    static let empty = ArtworkPlayedPalette(colors: [])
}

/// 从已解码封面生成配色，歌词暗底与浅色播放器分别约束亮度。
actor ArtworkColorExtractor {
    static let shared = ArtworkColorExtractor()

    func palette(from image: UIImage) -> ArtworkPalette? {
        guard let cgImage = image.cgImage,
              let weighted = weightedSwatches(cgImage: cgImage),
              let color = averageColor(cgImage: cgImage) else { return nil }
        let swatches = weighted.map(\.color)
        let jewel = jewelFlowPalette(from: weighted)
        guard let primary = swatches.first else {
            return ArtworkPalette(
                lyricsSurface: adjustReadability(color),
                lightSurface: UIColor(white: 0.95, alpha: 1),
                lightSecondarySurface: UIColor(white: 0.985, alpha: 1),
                lightAccent: nil, lightSecondaryAccent: nil,
                jewelFlow: jewel
            )
        }
        // 辅色选取与主色相隔至少 3 个色相桶的候选；无合适候选时回退主色。
        let secondary = lightSecondarySwatch(swatches, primary: primary)
        let surfaces = [lightSurface(primary, strength: 0.24), lightSurface(secondary, strength: 0.20)]
        // 每个通道的下界比渐变上任意一点都暗，复用应用对比度规则约束全部控件。
        let backgroundRGB = surfaces.map(rgb).reduce(UInt32(0xFFFFFF)) { first, second in
            [16, 8, 0].reduce(UInt32(0)) { result, shift in
                result | (min((first >> shift) & 0xFF, (second >> shift) & 0xFF) << shift)
            }
        }
        return ArtworkPalette(
            lyricsSurface: adjustReadability(color),
            lightSurface: surfaces[0], lightSecondarySurface: surfaces[1],
            lightAccent: lightAccent(primary, backgroundRGB: backgroundRGB),
            lightSecondaryAccent: lightAccent(secondary, backgroundRGB: backgroundRGB),
            jewelFlow: jewel
        )
    }

    // MARK: - 已播放进度条多色

    /// 已播放色板缓存上限，避免内存占用过大。
    private static let playedPaletteCacheLimit = 8
    private var playedPaletteCache: [String: ArtworkPlayedPalette] = [:]
    private var playedPaletteCacheOrder: [String] = []

    /// 根据缓存标识获取封面已播放色板；无有效可见像素时返回 nil。
    func playedPalette(from image: UIImage, key: String) -> ArtworkPlayedPalette? {
        guard !key.isEmpty, let cgImage = image.cgImage else { return nil }
        if let cached = playedPaletteCache[key] { return cached }
        guard let colors = playedColors(cgImage: cgImage), !colors.isEmpty else { return nil }
        let palette = ArtworkPlayedPalette(colors: colors)
        storePlayedPalette(palette, for: key)
        return palette
    }

    private func storePlayedPalette(_ palette: ArtworkPlayedPalette, for key: String) {
        if playedPaletteCache[key] == nil {
            playedPaletteCacheOrder.append(key)
        }
        playedPaletteCache[key] = palette
        while playedPaletteCacheOrder.count > Self.playedPaletteCacheLimit {
            playedPaletteCache.removeValue(forKey: playedPaletteCacheOrder.removeFirst())
        }
    }

    /// 提取进度条使用的主要封面颜色，最多取前 4 个加权色相。
    private func playedColors(cgImage: CGImage) -> [UIColor]? {
        guard let swatches = artworkSwatches(cgImage: cgImage) else { return nil }
        return swatches.prefix(Self.playedColorLimit).map(playedColor)
    }

    /// 进度条最多采样的颜色数量上限。
    private static let playedColorLimit = 4

    /// 规范化单色显示参数，保证在不同背景下满足最低可见性阈值。
    private nonisolated func playedColor(_ color: UIColor) -> UIColor {
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0
        color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil)
        return UIColor(hue: hue,
                       saturation: max(saturation, Self.playedMinSaturation),
                       brightness: max(brightness, Self.playedMinBrightness),
                       alpha: 1)
    }

    /// 饱和度与亮度下限，避免与背景或缓冲轨颜色冲突。
    private static let playedMinSaturation: CGFloat = 0.30
    private static let playedMinBrightness: CGFloat = 0.50

    /// 根据色板颜色生成 RGB 直线插值的渐变停靠点。
    nonisolated func playedGradientStops(_ playedPalette: ArtworkPlayedPalette) -> [Gradient.Stop] {
        gradientStops(colors: playedPalette.colors)
    }

    /// 将提取颜色均分排列并细分过渡段；单色时生成同色明暗渐变。
    private nonisolated func gradientStops(colors: [UIColor]) -> [Gradient.Stop] {
        guard let first = colors.first else { return [] }
        guard colors.count > 1 else {
            let components = rgbComponents(first)
            return [Gradient.Stop(color: Color(uiColor: scale(components, by: 0.78)), location: 0),
                    Gradient.Stop(color: Color(uiColor: scale(components, by: 1.0)), location: 1)]
        }
        var stops: [Gradient.Stop] = []
        let interval = 1.0 / Double(colors.count)
        for index in 0..<(colors.count - 1) {
            let start = rgbComponents(colors[index])
            let end = rgbComponents(colors[index + 1])
            let steps = segmentCount(from: start, to: end)
            for step in 0..<steps {
                let fraction = CGFloat(step) / CGFloat(steps)
                stops.append(Gradient.Stop(color: Color(uiColor: blend(start, end, ratio: fraction)),
                                           location: interval * (Double(index) + Double(fraction))))
            }
        }
        // 补齐末端停靠点以保证渐变完整。
        stops.append(Gradient.Stop(color: Color(uiColor: colors[colors.count - 1]), location: 1))
        return stops
    }

    /// 按通道差决定这一段要切成几小步，返回的段数保证单通道差不越过阈值。
    private nonisolated func segmentCount(from start: (CGFloat, CGFloat, CGFloat),
                                         to end: (CGFloat, CGFloat, CGFloat)) -> Int {
        var steps = 1
        while steps < Self.playedGradientMaxSegmentsPerPair {
            steps += 1
            let fraction = CGFloat(steps - 1) / CGFloat(steps)
            let next = (start.0 + (end.0 - start.0) * fraction,
                        start.1 + (end.1 - start.1) * fraction,
                        start.2 + (end.2 - start.2) * fraction)
            if maxStep(start, next) <= Self.playedGradientMaxChannelStep {
                return steps
            }
        }
        return Self.playedGradientMaxSegmentsPerPair
    }

    /// 在 sRGB 空间进行双色线性插值。
    private nonisolated func blend(_ first: (CGFloat, CGFloat, CGFloat),
                                   _ second: (CGFloat, CGFloat, CGFloat),
                                   ratio: CGFloat) -> UIColor {
        UIColor(red: first.0 + (second.0 - first.0) * ratio,
                green: first.1 + (second.1 - first.1) * ratio,
                blue: first.2 + (second.2 - first.2) * ratio,
                alpha: 1)
    }

    private nonisolated func scale(_ components: (CGFloat, CGFloat, CGFloat), by factor: CGFloat) -> UIColor {
        UIColor(red: components.0 * factor, green: components.1 * factor,
                blue: components.2 * factor, alpha: 1)
    }

    private nonisolated func rgbComponents(_ color: UIColor) -> (CGFloat, CGFloat, CGFloat) {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: nil)
        return (red, green, blue)
    }

    private nonisolated func maxStep(_ first: (CGFloat, CGFloat, CGFloat),
                                     _ second: (CGFloat, CGFloat, CGFloat)) -> CGFloat {
        max(abs(first.0 - second.0), abs(first.1 - second.1), abs(first.2 - second.2))
    }

    /// 相邻停靠点单通道最大差值阈值。
    private static let playedGradientMaxChannelStep: CGFloat = 0.11
    /// 相邻颜色对之间的最大细分步数。
    private static let playedGradientMaxSegmentsPerPair = 8

    // MARK: - 封面取色与浅色调色板

    private struct Swatch {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var weight: CGFloat = 0

        mutating func add(red: CGFloat, green: CGFloat, blue: CGFloat, weight: CGFloat) {
            self.red += red * weight
            self.green += green * weight
            self.blue += blue * weight
            self.weight += weight
        }

        var color: UIColor {
            UIColor(red: red / weight, green: green / weight, blue: blue / weight, alpha: 1)
        }
    }

    /// 按色相分桶提取显著色块，返回按可见度排序的颜色列表。
    private func artworkSwatches(cgImage: CGImage) -> [UIColor]? {
        weightedSwatches(cgImage: cgImage)?.map(\.color)
    }

    /// 按色相分桶提取显著色块及其权重，供浅色调色板与宝石流光共用。
    private func weightedSwatches(cgImage: CGImage) -> [(color: UIColor, weight: CGFloat)]? {
        let scale = min(1, 48.0 / Double(max(cgImage.width, cgImage.height)))
        let width = max(1, Int((Double(cgImage.width) * scale).rounded()))
        let height = max(1, Int((Double(cgImage.height) * scale).rounded()))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
                                            | CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
            return true
        }
        guard rendered else { return nil }

        var visibleWeight: CGFloat = 0
        var buckets: [Int: Swatch] = [:]
        let hueBinCount = 24
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = CGFloat(pixels[offset + 3]) / 255
            guard alpha >= 0.1 else { continue }
            // CGContext 输出预乘 alpha，须还原颜色并以可见度计权。
            let red = min(1, CGFloat(pixels[offset]) / 255 / alpha)
            let green = min(1, CGFloat(pixels[offset + 1]) / 255 / alpha)
            let blue = min(1, CGFloat(pixels[offset + 2]) / 255 / alpha)
            visibleWeight += alpha
            let sample = UIColor(red: red, green: green, blue: blue, alpha: 1)
            var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0
            sample.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil)
            guard saturation >= 0.1, brightness >= 0.1 else { continue }
            let bucket = Int((hue * CGFloat(hueBinCount)).rounded()) % hueBinCount
            buckets[bucket, default: Swatch()].add(red: red, green: green, blue: blue, weight: alpha)
        }
        guard visibleWeight > 0 else { return nil }
        // 忽略零星彩色噪点；同面积按桶号排序，保证重复提取时主辅色顺序稳定。
        let ranked = buckets.filter { $0.value.weight >= visibleWeight * 0.025 }
            .sorted { first, second in
                first.value.weight == second.value.weight
                    ? first.key < second.key : first.value.weight > second.value.weight
            }
        return ranked.map { ($0.value.color, $0.value.weight) }
    }

    /// 提纯封面主色并避开互补色对撞混浊，生成统一深调宝石流光配色与外围衬底色。
    private func jewelFlowPalette(from weighted: [(color: UIColor, weight: CGFloat)]) -> JewelFlowPalette {
        struct Candidate {
            let hue: CGFloat
            let saturation: CGFloat
            let score: CGFloat
        }
        let candidates: [Candidate] = weighted.compactMap { entry in
            var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0
            guard entry.color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil),
                  saturation >= 0.22, brightness >= 0.16 else { return nil }
            let score = entry.weight * (0.35 + saturation * 1.6)
            return Candidate(hue: hue, saturation: saturation, score: score)
        }.sorted { $0.score > $1.score }

        let primary = candidates.first
        let h1 = primary?.hue ?? 0.62
        let isMono = primary == nil
        // 仅选取 24°...115° 邻近/同阵营色相作为辅色，跳过 115°...180° 互补色对撞区间以免混成灰浊暗色。
        let secondary = candidates.dropFirst().first { candidate in
            let delta = abs(candidate.hue - h1)
            let degrees = min(delta, 1 - delta) * 360
            return degrees >= 24 && degrees <= 115
        }
        let wrapHue: (CGFloat) -> CGFloat = { value in
            let mod = value.truncatingRemainder(dividingBy: 1)
            return mod < 0 ? mod + 1 : mod
        }
        let h2 = secondary?.hue ?? wrapHue(h1 + 0.08)
        let h3 = wrapHue(h1 - 0.05)
        let sClean: CGFloat = isMono ? 0.08 : min(max(primary?.saturation ?? 0.48, 0.48), 0.78)

        let jewelColor: (CGFloat, CGFloat, CGFloat, CGFloat) -> UIColor = { hue, sat, bright, maxLuminance in
            let raw = UIColor(hue: wrapHue(hue), saturation: sat, brightness: bright, alpha: 1)
            let lum = self.relativeLuminance(raw)
            guard lum > maxLuminance, lum > 0 else { return raw }
            let scale = pow(maxLuminance / lum, 1 / 2.2)
            return UIColor(hue: wrapHue(hue), saturation: sat, brightness: bright * scale, alpha: 1)
        }

        return JewelFlowPalette(
            baseTop: jewelColor(h1, isMono ? 0.08 : sClean * 0.85, isMono ? 0.28 : 0.38, 0.14),
            baseBottom: jewelColor(h2, isMono ? 0.07 : sClean * 0.78, isMono ? 0.18 : 0.23, 0.08),
            blobPrimary: jewelColor(h1, isMono ? 0.10 : sClean, isMono ? 0.40 : 0.58, 0.24),
            blobSecondary: jewelColor(h2, isMono ? 0.08 : min(sClean * 0.95, 0.74), isMono ? 0.32 : 0.50, 0.20),
            blobAccent: jewelColor(h3, isMono ? 0.06 : sClean * 0.85, isMono ? 0.24 : 0.36, 0.14),
            artworkGlow: UIColor(hue: wrapHue(h1), saturation: isMono ? 0.08 : sClean, brightness: isMono ? 0.40 : 0.56, alpha: 1),
            scissorsLoop: UIColor(hue: wrapHue(h1), saturation: isMono ? 0.08 : 0.36, brightness: 0.98, alpha: 1),
            lightOuterTop: UIColor(hue: wrapHue(h1), saturation: isMono ? 0.02 : 0.07, brightness: 0.95, alpha: 1),
            lightOuterBottom: UIColor(hue: wrapHue(h2), saturation: isMono ? 0.02 : 0.05, brightness: 0.90, alpha: 1),
            darkOuter: UIColor(hue: wrapHue(h1), saturation: isMono ? 0.04 : 0.22, brightness: 0.085, alpha: 1)
        )
    }

    private func relativeLuminance(_ color: UIColor) -> CGFloat {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: nil)
        let linear: (CGFloat) -> CGFloat = { c in
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    /// 选取与主色相隔至少 3 个色相桶（45°）的辅色候选；无匹配时回退主色。
    private func lightSecondarySwatch(_ swatches: [UIColor], primary: UIColor) -> UIColor {
        guard let primaryHue = hueBin(of: primary) else { return primary }
        for candidate in swatches.dropFirst() {
            guard let candidateHue = hueBin(of: candidate) else { continue }
            let distance = abs(candidateHue - primaryHue)
            if min(distance, Self.lightHueBinCount - distance) >= Self.lightSecondaryHueGapBins {
                return candidate
            }
        }
        return primary
    }

    /// 色相桶号；灰阶色不携带色相，返回 nil 由调用方忽略。
    private func hueBin(of color: UIColor) -> Int? {
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0
        color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil)
        guard saturation >= 0.1, brightness >= 0.1 else { return nil }
        return Int((hue * CGFloat(Self.lightHueBinCount)).rounded()) % Self.lightHueBinCount
    }

    /// 与 `artworkSwatches` 内的分桶数一致：24 桶 = 15°，3 桶 = 45°。
    private static let lightHueBinCount = 24
    private static let lightSecondaryHueGapBins = 3

    private func lightSurface(_ color: UIColor, strength: CGFloat) -> UIColor {
        var hue: CGFloat = 0, saturation: CGFloat = 0
        color.getHue(&hue, saturation: &saturation, brightness: nil, alpha: nil)
        let tint = UIColor(hue: hue, saturation: min(saturation, 0.75), brightness: 0.96, alpha: 1)
        return mix(tint, .white, ratio: strength)
    }

    private func lightAccent(_ color: UIColor, backgroundRGB: UInt32) -> UIColor {
        var hue: CGFloat = 0, saturation: CGFloat = 0
        color.getHue(&hue, saturation: &saturation, brightness: nil, alpha: nil)
        let tint = UIColor(hue: hue, saturation: min(max(saturation, 0.32), 0.65), brightness: 0.54, alpha: 1)
        let adjusted = AccentColorContrast.readableTextRGB(rgb(tint), background: backgroundRGB)
        return UIColor(red: CGFloat((adjusted >> 16) & 0xFF) / 255,
                       green: CGFloat((adjusted >> 8) & 0xFF) / 255,
                       blue: CGFloat(adjusted & 0xFF) / 255, alpha: 1)
    }

    private func rgb(_ color: UIColor) -> UInt32 {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: nil)
        return (UInt32(red * 255) << 16) | (UInt32(green * 255) << 8) | UInt32(blue * 255)
    }

    // MARK: - 整图平均色提取

    private func averageColor(cgImage: CGImage) -> UIColor? {
        let ciImage = CIImage(cgImage: cgImage)
        let extent = ciImage.extent
        let vector = CIVector(x: extent.origin.x, y: extent.origin.y, z: extent.size.width, w: extent.size.height)
        guard let filter = CIFilter(name: "CIAreaAverage", parameters: [
            kCIInputImageKey: ciImage,
            kCIInputExtentKey: vector
        ]), let output = filter.outputImage else { return nil }

        var bitmap = [UInt8](repeating: 0, count: 4)
        let context = CIContext(options: [.workingColorSpace: NSNull()])
        // SAFETY: RGBA8 单像素只写四字节，与 bitmap 容量和行跨度一致；地址仅在同步调用期间借用。
        context.render(output,
                       toBitmap: &bitmap,
                       rowBytes: 4,
                       bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8,
                       colorSpace: CGColorSpaceCreateDeviceRGB())
        return UIColor(red: CGFloat(bitmap[0]) / 255,
                       green: CGFloat(bitmap[1]) / 255,
                       blue: CGFloat(bitmap[2]) / 255,
                       alpha: 1)
    }

    // MARK: - 可读性修正

    private func adjustReadability(_ color: UIColor) -> UIColor {
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        s = min(0.48, max(0.18, s))
        b = min(0.46, max(0.24, b))
        let extracted = UIColor(hue: h, saturation: s, brightness: b, alpha: 1)
        let charcoal = UIColor(white: 0.14, alpha: 1)
        return mix(extracted, charcoal, ratio: 0.72)
    }

    /// 按 ratio 混合两个 UIColor（ratio 为第一个颜色的占比）。
    private func mix(_ c1: UIColor, _ c2: UIColor, ratio: CGFloat) -> UIColor {
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        c1.getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
        c2.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
        return UIColor(
            red: r1 * ratio + r2 * (1 - ratio),
            green: g1 * ratio + g2 * (1 - ratio),
            blue: b1 * ratio + b2 * (1 - ratio),
            alpha: 1
        )
    }
}
