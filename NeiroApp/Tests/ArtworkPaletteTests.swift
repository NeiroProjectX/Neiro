import SwiftUI
import XCTest
@testable import Neiro

@MainActor
final class ArtworkPaletteTests: XCTestCase {
    func testComplementaryArtworkRetainsBothHuesInsteadOfAveragingToGray() async throws {
        let result = await ArtworkColorExtractor.shared.palette(from: image(.red, .cyan))
        let palette = try XCTUnwrap(result)
        let surfaces = [palette.lightSurface, palette.lightSecondarySurface]
        let accents = [try XCTUnwrap(palette.lightAccent), try XCTUnwrap(palette.lightSecondaryAccent)]
        for colors in [surfaces, accents] {
            let hues = try colors.map { try hsb($0).hue }
            XCTAssertLessThan(try XCTUnwrap(hues.map { hueDistance($0, 0) }.min()), 0.025)
            XCTAssertLessThan(try XCTUnwrap(hues.map { hueDistance($0, 0.5) }.min()), 0.025)
        }
    }

    func testSecondaryRegionSurvivesADominantColor() async throws {
        let result = await ArtworkColorExtractor.shared.palette(from: image(.red, .blue, firstFraction: 0.75))
        let palette = try XCTUnwrap(result)
        XCTAssertLessThan(hueDistance(try hsb(palette.lightSurface).hue, 0), 0.025)
        XCTAssertLessThan(hueDistance(try hsb(palette.lightSecondarySurface).hue, 2.0 / 3.0), 0.025)
    }

    func testControlsAndTextRemainReadableAcrossGradientAndWhitePlayGlyph() async throws {
        let examples: [(UIColor, UIColor)] = [(.red, .cyan), (.yellow, .blue), (.magenta, .green),
            (UIColor(red: 0.95, green: 0.8, blue: 0.85, alpha: 1), .orange)]
        let traits = UITraitCollection(userInterfaceStyle: .light)
        let textColors = [UIColor(NeiroTheme.textPrimary).resolvedColor(with: traits),
                          UIColor(NeiroTheme.textSecondary).resolvedColor(with: traits)]
        for (first, second) in examples {
            let result = await ArtworkColorExtractor.shared.palette(from: image(first, second))
            let palette = try XCTUnwrap(result)
            let accents = [try XCTUnwrap(palette.lightAccent), try XCTUnwrap(palette.lightSecondaryAccent)]
            for progress in stride(from: CGFloat(0), through: 1, by: 0.1) {
                let background = try blend(palette.lightSurface, palette.lightSecondarySurface, progress: progress)
                let center = try blend(background, .white, progress: 0.42)
                for surface in [background, center] {
                    for foreground in textColors + accents {
                        XCTAssertGreaterThanOrEqual(try contrast(foreground, surface), 4.5)
                    }
                }
                let playFill = try blend(accents[0], accents[1], progress: progress)
                XCTAssertGreaterThanOrEqual(try contrast(.white, playFill), 4.5)
            }
        }
    }

    func testLyricsSurfaceKeepsItsEstablishedDarkTreatment() async throws {
        let result = await ArtworkColorExtractor.shared.palette(from: image(.red))
        let palette = try XCTUnwrap(result)
        let channels = try rgb(palette.lyricsSurface)
        XCTAssertEqual(channels[0], 0.3704, accuracy: 0.002)
        XCTAssertEqual(channels[1], 0.211424, accuracy: 0.002)
        XCTAssertEqual(channels[2], 0.211424, accuracy: 0.002)
    }

    func testNeutralArtworkDoesNotInventAnAccentHue() async throws {
        for color in [UIColor.white, UIColor.gray, UIColor.black,
                      UIColor(red: 0.50, green: 0.51, blue: 0.50, alpha: 1)] {
            let result = await ArtworkColorExtractor.shared.palette(from: image(color))
            let palette = try XCTUnwrap(result)
            XCTAssertNil(palette.lightAccent)
            XCTAssertNil(palette.lightSecondaryAccent)
            for surface in [palette.lightSurface, palette.lightSecondarySurface] {
                XCTAssertLessThan(try hsb(surface).saturation, 0.01)
                XCTAssertGreaterThan(try hsb(surface).brightness, 0.9)
            }
        }
    }

    func testSparseColorNoiseDoesNotTintNeutralArtwork() async throws {
        let result = await ArtworkColorExtractor.shared.palette(
            from: image(.gray, .red, firstFraction: 47.0 / 48.0))
        let palette = try XCTUnwrap(result)
        XCTAssertNil(palette.lightAccent)
        XCTAssertNil(palette.lightSecondaryAccent)
    }

    func testTransparentAndMissingImagesReturnNoPalette() async {
        for artwork in [image(.clear), UIImage()] {
            let palette = await ArtworkColorExtractor.shared.palette(from: artwork)
            XCTAssertNil(palette)
        }
    }

    func testTransparentAreaAndPremultipliedAlphaDoNotChangeVisibleHue() async throws {
        let opaque = await ArtworkColorExtractor.shared.palette(from: image(.red))
        let opaquePalette = try XCTUnwrap(opaque)
        let expected = try rgb(XCTUnwrap(opaquePalette.lightAccent))
        for artwork in [image(.clear, .red, firstFraction: 0.75), image(UIColor.red.withAlphaComponent(0.5))] {
            let result = await ArtworkColorExtractor.shared.palette(from: artwork)
            let accent = try XCTUnwrap(XCTUnwrap(result).lightAccent)
            let channels = try rgb(accent)
            for index in 0..<3 {
                XCTAssertEqual(channels[index], expected[index], accuracy: 0.005)
            }
        }
    }

    func testSinglePixelArtworkStillProvidesAPalette() async throws {
        let result = await ArtworkColorExtractor.shared.palette(
            from: image(.blue, size: CGSize(width: 1, height: 1)))
        let palette = try XCTUnwrap(result)
        XCTAssertNotNil(palette.lightAccent)
        XCTAssertGreaterThan(try hsb(palette.lightSurface).brightness, 0.9)
    }

    func testPaletteRequestRejectsAnImageLoadedForAnotherCover() throws {
        let oldURL = try XCTUnwrap(URL(string: "https://example.com/old.jpg"))
        let newURL = try XCTUnwrap(URL(string: "https://example.com/new.jpg"))
        let artwork = image(.red)
        let stale = ArtworkPaletteRequestID(url: newURL, loadedURL: oldURL, image: artwork)
        let current = ArtworkPaletteRequestID(url: newURL, loadedURL: newURL, image: artwork)
        XCTAssertNil(stale.image)
        XCTAssertEqual(current.image, ObjectIdentifier(artwork))
        XCTAssertNotEqual(stale, current)
        XCTAssertNil(ArtworkPaletteRequestID(url: nil, loadedURL: oldURL, image: artwork).image)
        XCTAssertNil(ArtworkPaletteRequestID(url: newURL, loadedURL: newURL, image: nil).image)

        let external = SourceImageRequest(url: newURL, context: .external)
        let primary = SourceImageRequest(url: newURL, context: .asmrOne)
        XCTAssertNil(ArtworkPaletteRequestID(request: external, loadedRequest: primary, image: artwork).image,
                     "相同封面 URL 不能借用另一来源的已加载图片")
        XCTAssertEqual(ArtworkPaletteRequestID(request: external, loadedRequest: external, image: artwork).image,
                       ObjectIdentifier(artwork))
    }

    func testNewDecodedImageAtSameURLInvalidatesOldPaletteRequest() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/cover.jpg"))
        let firstImage = image(.red), secondImage = image(.blue)
        let first = ArtworkPaletteRequestID(url: url, loadedURL: url, image: firstImage)
        let repeated = ArtworkPaletteRequestID(url: url, loadedURL: url, image: firstImage)
        let replacement = ArtworkPaletteRequestID(url: url, loadedURL: url, image: secondImage)
        XCTAssertEqual(first, repeated)
        XCTAssertNotEqual(first, replacement)
    }

    func testLightArtworkBackgroundRendersBothCoverColorsAtOppositeCorners() async throws {
        let artwork = image(.red, .cyan)
        let result = await ArtworkColorExtractor.shared.palette(from: artwork)
        let rendered = try renderBackground(artwork, palette: XCTUnwrap(result), scheme: .light,
                                            name: "Light-Red-Cyan")
        let topLeft = try renderedPixel(rendered, at: CGPoint(x: 8, y: 8))
        let bottomRight = try renderedPixel(rendered, at: CGPoint(x: 151, y: 231))
        XCTAssertGreaterThan(topLeft[0] - topLeft[1], 0.06, "左上角应保留封面红色")
        XCTAssertGreaterThan(bottomRight[1] - bottomRight[0], 0.06, "右下角应保留封面青色")
        XCTAssertGreaterThan(bottomRight[2] - bottomRight[0], 0.06)
        let difference = zip(topLeft, bottomRight).reduce(CGFloat(0)) { total, pair in
            total + abs(pair.0 - pair.1)
        }
        XCTAssertGreaterThan(difference, 0.25, "真实背景应有空间色差，不能退化为一块纯色")
        XCTAssertGreaterThan(try XCTUnwrap((topLeft + bottomRight).min()), 0.75,
                             "背景需保持浅色，不能直接绘制未洗色的封面")
    }

    func testDarkArtworkBackgroundIgnoresLightPaletteChanges() async throws {
        let artwork = image(.red, .cyan)
        let result = await ArtworkColorExtractor.shared.palette(from: artwork)
        let palette = try XCTUnwrap(result)
        let swapped = ArtworkPalette(lyricsSurface: palette.lyricsSurface,
                                     lightSurface: palette.lightSecondarySurface,
                                     lightSecondarySurface: palette.lightSurface,
                                     lightAccent: palette.lightSecondaryAccent,
                                     lightSecondaryAccent: palette.lightAccent)
        let original = try renderBackground(artwork, palette: palette, scheme: .dark,
                                            name: "Dark-Original")
        let changed = try renderBackground(artwork, palette: swapped, scheme: .dark,
                                           name: "Dark-Swapped-Light-Palette")
        for x in [8, 40, 80, 120, 151] {
            for y in [8, 60, 120, 180, 231] {
                let point = CGPoint(x: CGFloat(x), y: CGFloat(y))
                let before = try renderedPixel(original, at: point)
                let after = try renderedPixel(changed, at: point)
                for channel in 0..<3 {
                    XCTAssertEqual(before[channel], after[channel], accuracy: 1.0 / 255.0,
                                   "浅色调色板不能改变深色背景：\(point)，通道 \(channel)")
                }
            }
        }
        let center = try renderedPixel(original, at: CGPoint(x: 80, y: 120))
        XCTAssertGreaterThan(try XCTUnwrap(center.max()), 0.06, "须实际绘制封面，空黑画布不能通过")
        XCTAssertLessThan(try XCTUnwrap(center.max()), 0.35, "深色背景须保留原有暗衬")
    }

    private func renderBackground(_ artwork: UIImage, palette: ArtworkPalette, scheme: ColorScheme,
                                  name: String) throws -> UIImage {
        let renderer = ImageRenderer(content: ArtworkBackground(image: artwork, palette: palette)
            .frame(width: 160, height: 240)
            .environment(\.colorScheme, scheme))
        renderer.scale = 1
        renderer.isOpaque = true
        let rendered = try XCTUnwrap(renderer.uiImage)
        let attachment = XCTAttachment(data: try XCTUnwrap(rendered.pngData()), uniformTypeIdentifier: "public.png")
        attachment.name = "ArtworkPalette-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertEqual(rendered.size, CGSize(width: 160, height: 240))
        return rendered
    }

    private func renderedPixel(_ rendered: UIImage, at point: CGPoint) throws -> [CGFloat] {
        let crop = try XCTUnwrap(rendered.cgImage?.cropping(to:
            CGRect(x: point.x, y: point.y, width: 1, height: 1)))
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return bytes.prefix(3).map { CGFloat($0) / 255 }
    }

    private func image(_ first: UIColor, _ second: UIColor? = nil, firstFraction: CGFloat = 0.5,
                       size: CGSize = CGSize(width: 48, height: 48)) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            first.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            if let second {
                second.setFill()
                let start = size.width * firstFraction
                context.fill(CGRect(x: start, y: 0, width: size.width - start, height: size.height))
            }
        }
    }

    private func hsb(_ color: UIColor) throws -> (hue: CGFloat, saturation: CGFloat, brightness: CGFloat) {
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        guard color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) else {
            throw NSError(domain: "ArtworkPaletteTests", code: 1)
        }
        return (hue, saturation, brightness)
    }

    private func hueDistance(_ first: CGFloat, _ second: CGFloat) -> CGFloat {
        min(abs(first - second), 1 - abs(first - second))
    }

    private func rgb(_ color: UIColor) throws -> [CGFloat] {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: nil) else {
            throw NSError(domain: "ArtworkPaletteTests", code: 2)
        }
        return [red, green, blue]
    }

    private func blend(_ first: UIColor, _ second: UIColor, progress: CGFloat) throws -> UIColor {
        let firstRGB = try rgb(first), secondRGB = try rgb(second)
        let mixed = zip(firstRGB, secondRGB).map { pair in pair.0 * (1 - progress) + pair.1 * progress }
        return UIColor(red: mixed[0], green: mixed[1], blue: mixed[2], alpha: 1)
    }

    private func contrast(_ first: UIColor, _ second: UIColor) throws -> Double {
        func luminance(_ color: UIColor) throws -> Double {
            let values = try rgb(color).map { component -> Double in
                let value = Double(component)
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return values[0] * 0.2126 + values[1] * 0.7152 + values[2] * 0.0722
        }
        let firstLuminance = try luminance(first), secondLuminance = try luminance(second)
        return (max(firstLuminance, secondLuminance) + 0.05) / (min(firstLuminance, secondLuminance) + 0.05)
    }
}
