import UIKit
import XCTest
@testable import Neiro

@MainActor
final class WorkMenuPageBackdropTests: XCTestCase {
    func testBlurPreservesLargeColourRegionsAndSoftensTheirBoundary() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let original = UIGraphicsImageRenderer(size: CGSize(width: 240, height: 120), format: format).image { renderer in
            UIColor.red.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
            UIColor.blue.setFill()
            renderer.fill(CGRect(x: 120, y: 0, width: 120, height: 120))
        }
        let result = try WorkMenuPageBackdrop.blur(image: original)
        let pixels = try rgbaPixels(result)
        let left = pixel(pixels, x: 30, y: 60, width: 240)
        let right = pixel(pixels, x: 210, y: 60, width: 240)
        let boundary = pixel(pixels, x: 120, y: 60, width: 240)
        XCTAssertGreaterThan(left[0], 230)
        XCTAssertLessThan(left[1], 15, "Pure red must not acquire the green channel of a grey veil")
        XCTAssertLessThan(left[2], 25)
        XCTAssertGreaterThan(right[2], 230)
        XCTAssertLessThan(right[0], 25)
        XCTAssertLessThan(right[1], 15)
        XCTAssertGreaterThan(boundary[0], 45)
        XCTAssertGreaterThan(boundary[2], 45, "The original sharp edge must become a mixture of adjacent real colours")
        for point in [(0, 0), (239, 0), (0, 119), (239, 119)] {
            XCTAssertGreaterThanOrEqual(pixel(pixels, x: point.0, y: point.1, width: 240)[3], 254,
                                        "Clamping must keep the opaque page edges opaque")
        }
        XCTAssertEqual(result.size, original.size)
        XCTAssertEqual(result.scale, original.scale)
    }

    func testTransparentInputDoesNotGainAnOpaqueBackdrop() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = false
        let original = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40), format: format).image { _ in }
        let result = try WorkMenuPageBackdrop.blur(image: original)
        XCTAssertEqual(result.scale, 2)
        XCTAssertEqual(result.size, original.size)
        let pixels = try rgbaPixels(result)
        XCTAssertEqual(pixel(pixels, x: 40, y: 40, width: 80)[3], 0)
    }

    func testGrayscaleInputConvertsToRGBWithoutChangingItsTone() throws {
        let data = Data(repeating: 127, count: 40 * 40)
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        let grayscale = try XCTUnwrap(CGImage(width: 40, height: 40, bitsPerComponent: 8,
            bitsPerPixel: 8, bytesPerRow: 40, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let original = UIImage(cgImage: grayscale)
        let result = try WorkMenuPageBackdrop.blur(image: original)
        XCTAssertEqual(result.cgImage?.colorSpace?.model, .rgb)
        XCTAssertEqual(result.size, original.size)
        let actual = pixel(try rgbaPixels(result), x: 20, y: 20, width: 40)
        let expected = pixel(try rgbaPixels(original), x: 20, y: 20, width: 40)
        for channel in 0..<4 {
            XCTAssertEqual(Int(actual[channel]), Int(expected[channel]), accuracy: 2)
        }
    }
    func testProgressiveFramesIncreaseBlurWithoutMovingEdgesOrWashingOutColours() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let original = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 80), format: format).image { renderer in
            UIColor.red.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 80, height: 80))
            UIColor.blue.setFill()
            renderer.fill(CGRect(x: 80, y: 0, width: 80, height: 80))
        }
        let frames = try WorkMenuPageBackdrop.progressiveFrames(image: original)
        XCTAssertEqual(frames.count, 5)
        XCTAssertEqual(try rgbaPixels(XCTUnwrap(frames.first)), try rgbaPixels(original),
                       "The first frame is the unchanged page, not a transparent blurred overlay")
        var previousWidth = 0
        for frame in frames {
            XCTAssertEqual(frame.size, original.size)
            XCTAssertEqual(frame.scale, original.scale)
            let pixels = try rgbaPixels(frame)
            let mixedWidth = (0..<160).filter { x in
                let colour = pixel(pixels, x: x, y: 40, width: 160)
                return colour[0] > 15 && colour[2] > 15
            }.count
            XCTAssertGreaterThanOrEqual(mixedWidth, previousWidth)
            previousWidth = mixedWidth
            XCTAssertGreaterThan(pixel(pixels, x: 20, y: 40, width: 160)[0], 230)
            XCTAssertGreaterThan(pixel(pixels, x: 140, y: 40, width: 160)[2], 230)
            XCTAssertLessThan(pixel(pixels, x: 80, y: 40, width: 160)[1], 15)
            XCTAssertGreaterThanOrEqual(pixel(pixels, x: 0, y: 40, width: 160)[3], 254)
        }
        XCTAssertGreaterThan(previousWidth, 4)
        XCTAssertLessThan(previousWidth, 60, "The final blur must retain broad page contours")
        XCTAssertEqual(try rgbaPixels(XCTUnwrap(frames.last)),
                       try rgbaPixels(WorkMenuPageBackdrop.blur(image: original)))
    }

    func testCaptureRejectsHiddenWindowAndInvalidImages() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = true
        XCTAssertThrowsError(try WorkMenuPageBackdrop.captureFrames(window: window))
        XCTAssertThrowsError(try WorkMenuPageBackdrop.blur(image: UIImage()))
    }

    private func rgbaPixels(_ image: UIImage) throws -> [UInt8] {
        let image = try XCTUnwrap(image.cgImage)
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return pixels
    }

    private func pixel(_ bytes: [UInt8], x: Int, y: Int, width: Int) -> [UInt8] {
        let offset = (y * width + x) * 4
        return Array(bytes[offset..<(offset + 4)])
    }
}
