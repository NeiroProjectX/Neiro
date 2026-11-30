import AVFoundation
import CoreGraphics
import CoreImage
import CoreText
import CoreVideo
import UIKit

// MARK: - PiP 渲染内容

/// 画中画采样帧的歌词文本输入。
/// `text` 为已 trim 的当前歌词；空字符串表示无歌词（纯黑画布）。
struct PiPRenderContent: Equatable {
    let text: String
}

// MARK: - Renderer 错误枚举

/// renderAndEnqueue 的轻量错误分类，用于诊断（不抛异常，受控返回 false）。
enum PiPRenderError: CustomStringConvertible {
    case poolMissing
    case pixelBufferCreate(status: CVReturn)
    case drawFailed
    case formatDescriptionCreate(status: OSStatus)
    case formatDescriptionMissing
    case sampleBufferCreate(status: OSStatus)
    case enqueuePreStateFailed(status: String)
    case enqueueFailed(status: String, error: String?)

    var description: String {
        switch self {
        case .poolMissing:
            return "pool_missing"
        case .pixelBufferCreate(let s):
            return "pixel_buffer_create(cvStatus=\(s))"
        case .drawFailed:
            return "draw_failed"
        case .formatDescriptionCreate(let s):
            return "format_description_create(osStatus=\(s))"
        case .formatDescriptionMissing:
            return "format_description_missing"
        case .sampleBufferCreate(let s):
            return "sample_buffer_create(osStatus=\(s))"
        case .enqueuePreStateFailed(let st):
            return "enqueue_pre_state_failed(layerStatus=\(st))"
        case .enqueueFailed(let st, let err):
            return "enqueue_failed(layerStatus=\(st), error=\(err ?? "nil"))"
        }
    }
}

// MARK: - Renderer

/// 将歌词绘制为黑底白字的视频采样帧，供画中画显示。
/// 使用像素缓冲池与单调主机时钟时间戳；调用方须在主线程执行公开操作。
/// 绘制前显式翻转纵坐标，避免原始 BGRA 上下倒置；字号按真实行高适配画布。
final class LyricsPiPRenderer {

    let canvasSize: CGSize

    let displayLayer: AVSampleBufferDisplayLayer

    // MARK: - 私有渲染资源

    private var pixelBufferPool: CVPixelBufferPool?
    private var formatDescription: CMVideoFormatDescription?
    /// 上一帧 PTS，确保严格单调递增（host clock 正常递增，仅防御异常回退）。
    private var lastPTS: CMTime = .invalid

    private var baseFontSize: CGFloat { canvasSize.width / 20.0 }
    private static let singleLineMaxChars = 18
    private static let splitPoint = 19
    private static let minFontSize: CGFloat = 24
    /// 行间距附加系数，微调多行歌词间距。
    private static let lineSpacingFactor: CGFloat = -0.10
    /// 绘制与字号适配共用的行内垂直留白。
    private static let verticalPad: CGFloat = 2
    private static let canvasVerticalInset: CGFloat = 16

    /// 行与行之间的附加间距；单行固定为 0。
    private static func interlineGap(fontSize: CGFloat, lineCount: Int) -> CGFloat {
        guard lineCount > 1 else { return 0 }
        return (fontSize * Self.lineSpacingFactor).rounded()
    }

    // MARK: - 诊断

    /// 最近一次推帧失败的诊断信息，成功后清除。
    private(set) var lastErrorDescription: String?

    init(canvasSize: CGSize = CGSize(width: 1300, height: 200)) {
        self.canvasSize = canvasSize
        let layer = AVSampleBufferDisplayLayer()
        layer.opacity = 1
        layer.backgroundColor = UIColor.black.cgColor
        layer.videoGravity = .resizeAspect
        self.displayLayer = layer
    }

    // MARK: - 诊断查询

    /// 读取实际采样渲染器状态，使错误诊断与 enqueue 路径一致。
    private var renderingStatus: AVQueuedSampleBufferRenderingStatus {
        if #available(iOS 17.0, *) {
            return displayLayer.sampleBufferRenderer.status
        }
        return displayLayer.status
    }

    private var renderingError: Error? {
        if #available(iOS 17.0, *) {
            return displayLayer.sampleBufferRenderer.error
        }
        return displayLayer.error
    }

    var statusDescription: String {
        switch renderingStatus {
        case .unknown: return "unknown"
        case .rendering: return "rendering"
        case .failed: return "failed"
        @unknown default: return "other"
        }
    }

    var errorDescription: String? {
        renderingError?.localizedDescription
    }

    var readyForDisplayDescription: String {
        if #available(iOS 17.4, *) {
            return "\(displayLayer.isReadyForDisplay)"
        }
        return "unavailable_before_iOS_17_4"
    }

    // MARK: - 推帧

    /// 渲染并提交当前帧，确保时间戳严格递增。
    /// 失败返回 false 并记录原因，调用方决定内容变化和保活时的推帧时机。
    @discardableResult
    func renderAndEnqueue(_ content: PiPRenderContent) -> Bool {
        ensurePool()
        guard let pool = pixelBufferPool else {
            lastErrorDescription = PiPRenderError.poolMissing.description
            return false
        }

        // IOSurface 配置属于缓冲池属性，不能作为辅助分配属性传入。
        var pixelBuffer: CVPixelBuffer?
        let createStatus = CVPixelBufferPoolCreatePixelBuffer(
            kCFAllocatorDefault, pool, &pixelBuffer)
        guard createStatus == kCVReturnSuccess, let buffer = pixelBuffer else {
            lastErrorDescription = PiPRenderError.pixelBufferCreate(status: createStatus).description
            return false
        }

        // 声明 sRGB 与不透明元数据，确保画中画正确识别色彩与透明度。
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, cs, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferAlphaChannelIsOpaque, kCFBooleanTrue, .shouldPropagate)

        guard drawContent(content, into: buffer) else {
            lastErrorDescription = PiPRenderError.drawFailed.description
            return false
        }

        // 从像素缓冲创建并复用格式描述，避免手工指定编解码参数。
        if formatDescription == nil {
            var desc: CMVideoFormatDescription?
            let descStatus = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: buffer,
                formatDescriptionOut: &desc)
            guard descStatus == noErr, let d = desc else {
                lastErrorDescription = PiPRenderError.formatDescriptionCreate(status: descStatus).description
                return false
            }
            formatDescription = d
        }
        guard let formatDesc = formatDescription else {
            lastErrorDescription = PiPRenderError.formatDescriptionMissing.description
            return false
        }

        // 保持帧时间戳严格递增，避免同值或回退导致采样排序异常。
        var pts = CMClockGetTime(CMClockGetHostTimeClock())
        if lastPTS.isValid && CMTimeCompare(pts, lastPTS) <= 0 {
            pts = CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 600))
        }
        lastPTS = pts

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 150, timescale: 600),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid)

        var sampleBuffer: CMSampleBuffer?
        let bufferStatus = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer)
        guard bufferStatus == noErr, let sb = sampleBuffer else {
            lastErrorDescription = PiPRenderError.sampleBufferCreate(status: bufferStatus).description
            return false
        }

        if renderingStatus == .failed {
            lastErrorDescription = PiPRenderError.enqueuePreStateFailed(status: statusDescription).description
            return false
        }

        // 稀疏推帧必须 DisplayImmediately，避免 displayLayer timebase 与 host clock
        // 不一致导致首帧等待。PTS 仍单调。
        applyDisplayImmediately(to: sb)

        enqueue(sb)

        if renderingStatus == .failed {
            lastErrorDescription = PiPRenderError.enqueueFailed(
                status: statusDescription,
                error: renderingError?.localizedDescription).description
            return false
        }

        lastErrorDescription = nil
        return true
    }

    /// flush 显示层并重建时间基准。formatDescription 同尺寸可复用不清零。
    func flush() {
        displayLayer.flush()
        lastPTS = .invalid
        lastErrorDescription = nil
    }

    // MARK: - 资源管理

    /// 释放缓冲池与格式描述；显示层本身由持有者管理。
    func tearDown() {
        flush()
        pixelBufferPool = nil
        formatDescription = nil
    }

    // MARK: - 私有

    private func ensurePool() {
        guard pixelBufferPool == nil else { return }
        let poolAttrs: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 2
        ]
        let bufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(canvasSize.width),
            kCVPixelBufferHeightKey as String: Int(canvasSize.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as Any,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttrs as CFDictionary,
            bufferAttrs as CFDictionary,
            &pool)
        self.pixelBufferPool = pool
    }

    private func drawContent(_ content: PiPRenderContent, into buffer: CVPixelBuffer) -> Bool {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        // SAFETY: 缓冲池与绘制共用不可变画布尺寸，并读取缓冲的实际行跨度。
        // 像素地址仅在同步绘制期间借用，函数退出时由 defer 配对解锁。
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: Int(canvasSize.width),
            height: Int(canvasSize.height),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: UInt32(CGBitmapInfo.byteOrder32Little.rawValue |
                               CGImageAlphaInfo.premultipliedFirst.rawValue))
        else {
            return false
        }

        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(origin: .zero, size: canvasSize))

        let text = content.text
        if text.isEmpty {
            return true
        }

        // 原始 BGRA 上下文须显式翻转纵轴；推入 UIKit 上下文栈不会自动修正坐标。
        context.saveGState()
        context.translateBy(x: 0, y: canvasSize.height)
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        defer {
            UIGraphicsPopContext()
            context.restoreGState()
        }

        drawLyrics(text: text)
        return true
    }

    /// 按单行或双行布局歌词，并将字号缩小至画布可容纳的范围。
    /// 绘制与适配共用真实字体行高和留白，避免下伸部裁切。
    private func drawLyrics(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // 使用 Swift 字符边界切分，避免截断组合字符。
        let chars = Array(trimmed)
        var lines: [String] = []
        if chars.count <= Self.singleLineMaxChars {
            lines = [trimmed]
        } else {
            let line1 = String(chars.prefix(Self.splitPoint))
            let rest = String(chars.dropFirst(Self.splitPoint))
            lines = rest.isEmpty ? [line1] : [line1, rest]
        }

        let maxWidth = canvasSize.width - 40
        let fontSize = fitFontSize(for: lines, maxWidth: maxWidth, baseSize: baseFontSize)
        let font = UIFont.systemFont(ofSize: fontSize, weight: .bold)

        // 基于 font.lineHeight 与 interlineGap 计算多行行高与行距。
        let glyphHeight = ceil(font.lineHeight)
        let lineGap = Self.interlineGap(fontSize: fontSize, lineCount: lines.count)
        let linePitch = glyphHeight + lineGap
        let blockHeight = glyphHeight
            + CGFloat(lines.count - 1) * linePitch
            + Self.verticalPad * 2
        let startY = floor((canvasSize.height - blockHeight) / 2)

        let style = NSMutableParagraphStyle()
        style.alignment = .center
        for (i, line) in lines.enumerated() {
            let drawRect = CGRect(
                x: 20,
                y: startY + Self.verticalPad + CGFloat(i) * linePitch,
                width: canvasSize.width - 40,
                height: glyphHeight)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor.white,
                .paragraphStyle: style
            ]
            // NSString.draw(in:withAttributes:) 在 UIGraphicsPushContext 的 top-left 坐标绘制。
            (line as NSString).draw(in: drawRect, withAttributes: attrs)
        }
    }

    /// 计算适应宽度与高度的字号：从 baseSize 起，若任一行超宽或总块高超画布则 1pt 递减至下限。
    /// 除宽度外还检查总 blockHeight（用 font.lineHeight 真实行高）不越出 canvas。
    private func fitFontSize(for lines: [String], maxWidth: CGFloat, baseSize: CGFloat) -> CGFloat {
        let maxHeight = canvasSize.height - Self.canvasVerticalInset * 2
        var size = baseSize
        while size > Self.minFontSize {
            let font = UIFont.systemFont(ofSize: size, weight: .bold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font
            ]
            let widest = lines.map { ($0 as NSString).size(withAttributes: attrs).width }.max() ?? 0
            let glyphHeight = ceil(font.lineHeight)
            // 与 draw(lines:) 使用完全相同的行距公式，避免适配结果与实际排版不一致。
            let linePitch = glyphHeight + Self.interlineGap(fontSize: size, lineCount: lines.count)
            let blockHeight = glyphHeight
                + CGFloat(lines.count - 1) * linePitch
                + Self.verticalPad * 2
            if widest <= maxWidth && blockHeight <= maxHeight { break }
            size -= 1
        }
        return max(Self.minFontSize, size)
    }

    // MARK: - enqueue 兼容

    /// 通过可用的采样缓冲渲染器提交帧。
    private func enqueue(_ sampleBuffer: CMSampleBuffer) {
        if #available(iOS 17.0, *) {
            displayLayer.sampleBufferRenderer.enqueue(sampleBuffer)
        } else {
            displayLayer.enqueue(sampleBuffer)
        }
    }

    // MARK: - DisplayImmediately 附件

    /// 设置 kCMSampleAttachmentKey_DisplayImmediately，使稀疏推帧立即显示，
    /// 不等待 displayLayer timebase 与 host clock 对齐。
    private func applyDisplayImmediately(to sampleBuffer: CMSampleBuffer) {
        // 经 Foundation 桥接可变附件字典，避免不安全的指针位转换。
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer, createIfNecessary: true) as? [NSMutableDictionary],
              let dict = attachments.first else { return }
        dict[kCMSampleAttachmentKey_DisplayImmediately as String] = kCFBooleanTrue
    }
}
