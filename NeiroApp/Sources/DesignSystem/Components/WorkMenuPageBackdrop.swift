import UIKit
import CoreImage
import CoreImage.CIFilterBuiltins

/// 每次呈现前捕获真实窗口；纯高斯模糊不叠加系统材质的灰色调色层。
@MainActor
enum WorkMenuPageBackdrop {
    static let blurRadius: CGFloat = 8
    static let frameRadii: [CGFloat] = [0, 2, 4, 6, blurRadius]
    private static let context = CIContext()

    enum CaptureError: LocalizedError {
        case unavailableWindow
        case incompleteSnapshot
        case invalidImage
        case renderFailed

        var errorDescription: String? {
            switch self {
            case .unavailableWindow: return "无法读取当前窗口，长按菜单未打开。"
            case .incompleteSnapshot: return "当前页面截图不完整，长按菜单未打开。"
            case .invalidImage: return "当前页面图像无效，长按菜单未打开。"
            case .renderFailed: return "当前页面背景处理失败，长按菜单未打开。"
            }
        }
    }

    /// 仅渲染单张目标模糊半径的窗口快照，供静态背景浮层直接复用。
    static func captureBlurredSnapshot(window: UIWindow, radius: CGFloat = blurRadius) throws -> UIImage {
        let snapshot = try captureSnapshot(window: window)
        return try blur(image: snapshot, radius: radius)
    }

    /// 一次窗口采样预生成模糊帧，转场仅替换 contents。
    static func captureFrames(window: UIWindow) throws -> [UIImage] {
        let snapshot = try captureSnapshot(window: window)
        let started = CACurrentMediaTime()
        let frames = try progressiveFrames(image: snapshot)
        #if DEBUG
        NSLog("[WorkMenuPageBackdrop] render %ld blur frames %.1f ms", frames.count,
              (CACurrentMediaTime() - started) * 1000)
        #endif
        return frames
    }

    /// 每帧都从同一原图计算，避免累计模糊改变实际半径与颜色。
    static func progressiveFrames(image: UIImage) throws -> [UIImage] {
        try frameRadii.map { try blur(image: image, radius: $0) }
    }

    private static func captureSnapshot(window: UIWindow) throws -> UIImage {
        let bounds = window.bounds
        guard !window.isHidden, window.alpha == 1, window.rootViewController != nil,
              bounds.origin.x.isFinite, bounds.origin.y.isFinite,
              bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 0, bounds.height > 0 else {
            throw CaptureError.unavailableWindow
        }
        let started = CACurrentMediaTime()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        format.preferredRange = .standard
        var complete = false
        let snapshot = UIGraphicsImageRenderer(size: bounds.size, format: format).image { renderer in
            renderer.cgContext.translateBy(x: -bounds.minX, y: -bounds.minY)
            complete = window.drawHierarchy(in: bounds, afterScreenUpdates: false)
        }
        guard complete else { throw CaptureError.incompleteSnapshot }
        #if DEBUG
        NSLog("[WorkMenuPageBackdrop] capture %.1f ms, image %.0fx%.0f @1x",
              (CACurrentMediaTime() - started) * 1000,
              bounds.width, bounds.height)
        #endif
        return snapshot
    }

    /// 半径按点定义；保持输入颜色空间及尺寸，延伸边缘后再裁剪以免出现透明黑边。
    static func blur(image: UIImage) throws -> UIImage {
        try blur(image: image, radius: blurRadius)
    }

    static func blur(image: UIImage, radius: CGFloat) throws -> UIImage {
        guard radius.isFinite, radius >= 0, image.imageOrientation == .up,
              let source = image.cgImage, source.width > 0, source.height > 0 else {
            throw CaptureError.invalidImage
        }
        guard radius > 0 else { return image }
        // RGBA 输出要求 RGB 色域；灰度或仅含透明度的输入转换到 sRGB。
        let outputColorSpace = source.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let input = CIImage(cgImage: source)
        let filter = CIFilter.gaussianBlur()
        filter.inputImage = input.clampedToExtent()
        filter.radius = Float(radius * image.scale)
        guard let output = filter.outputImage?.cropped(to: input.extent),
              let rendered = context.createCGImage(output, from: input.extent,
                  format: .RGBA8, colorSpace: outputColorSpace) else {
            throw CaptureError.renderFailed
        }
        return UIImage(cgImage: rendered, scale: image.scale, orientation: .up)
    }
}
