import AVFoundation
import CoreGraphics
import CoreVideo
import UIKit

// MARK: - PiP 渲染内容

/// 画中画采样帧的歌词文本与配色输入；`text` 为空字符串时仅渲染纯色背景画布。
struct PiPRenderContent: Equatable {
    let text: String
    let backgroundRGB: UInt32
    let textRGB: UInt32

    init(
        text: String,
        backgroundRGB: UInt32 = 0x000000,
        textRGB: UInt32 = 0xFFFFFF
    ) {
        self.text = text
        self.backgroundRGB = backgroundRGB
        self.textRGB = textRGB
    }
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

// MARK: - 主控时间基

/// 维护显示层主控时间基，使系统画中画读取的播放时间始终落在当前音频有效时长区间内。
private final class PiPTimelineClockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var timebase: CMTimebase?

    func install(on layer: AVSampleBufferDisplayLayer) {
        var created: CMTimebase?
        let status = CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &created
        )
        guard status == noErr, let tb = created else { return }
        CMTimebaseSetTime(tb, time: .zero)
        CMTimebaseSetRate(tb, rate: 1.0)
        layer.controlTimebase = tb
        lock.lock()
        timebase = tb
        lock.unlock()
    }

    func sync(position: Double, duration: Double, rate: Double) {
        lock.lock()
        let tb = timebase
        lock.unlock()
        guard let tb else { return }
        let clampedSeconds = Self.clampedTime(position: position, duration: duration)
        CMTimebaseSetTime(tb, time: CMTime(seconds: clampedSeconds, preferredTimescale: 600))
        CMTimebaseSetRate(tb, rate: rate.isFinite ? max(0, rate) : 0)
    }

    func currentTime() -> CMTime {
        lock.lock()
        let tb = timebase
        lock.unlock()
        if let tb {
            return CMTimebaseGetTime(tb)
        }
        return .zero
    }

    private static func clampedTime(position: Double, duration: Double) -> Double {
        let safePos = position.isFinite ? max(0, position) : 0
        if duration.isFinite, duration > 0 {
            return min(safePos, max(0, duration - 0.1))
        }
        return safePos
    }
}

// MARK: - Renderer

/// 按当前配色将歌词绘制为视频采样帧，供 `AVSampleBufferDisplayLayer` 画中画显示。
/// 绘制前显式翻转纵坐标以对齐原始 BGRA 像素方向，字号按真实字体行高适配画布。
final class LyricsPiPRenderer {

    let canvasSize: CGSize

    let displayLayer: AVSampleBufferDisplayLayer

    // MARK: - 私有渲染资源

    private let timelineClock = PiPTimelineClockBox()
    private var pixelBufferPool: CVPixelBufferPool?
    private var formatDescription: CMVideoFormatDescription?
    /// 最近一次写入像素缓冲的内容与成品缓冲，供心跳保活直接复用而免去重复绘字。
    private var cachedSampleContent: PiPRenderContent?
    private var cachedSampleBufferPixelBuffer: CVPixelBuffer?
    /// 上一帧 PTS，确保提交采样时间戳严格单调递增。
    private var lastPTS: CMTime = .invalid

    /// 读取显示层主控时间基的当前时间。
    var timelineTimeProvider: @Sendable () -> CMTime {
        let clock = timelineClock
        return { clock.currentTime() }
    }

    /// 当前已提交采样缓冲的最后一个显示时间戳（秒）。
    var lastEnqueuedSeconds: Double? {
        lastPTS.isValid ? lastPTS.seconds : nil
    }

    private var baseFontSize: CGFloat { canvasSize.width / 20.0 }
    private static let singleLineMaxChars = 18
    private static let splitPoint = 19
    private static let minFontSize: CGFloat = 24
    /// 行间距附加系数，微调多行歌词间距。
    private static let lineSpacingFactor: CGFloat = -0.10
    /// 绘制与字号适配共用的行内垂直留白。
    private static let verticalPad: CGFloat = 2
    private static let canvasVerticalInset: CGFloat = 16
    private static let sRGBColorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// 行与行之间的附加间距；单行固定为 0。
    private static func interlineGap(fontSize: CGFloat, lineCount: Int) -> CGFloat {
        guard lineCount > 1 else { return 0 }
        return (fontSize * Self.lineSpacingFactor).rounded()
    }

    // MARK: - 诊断

    /// 最近一次推帧失败的诊断信息，成功后清除。
    private(set) var lastErrorDescription: String?

    init(
        canvasSize: CGSize = CGSize(width: 1300, height: 200),
        backgroundRGB: UInt32 = 0x000000,
        displayLayer: AVSampleBufferDisplayLayer? = nil
    ) {
        self.canvasSize = canvasSize
        let layer = displayLayer ?? AVSampleBufferDisplayLayer()
        layer.opacity = 1
        layer.backgroundColor = Self.cgColor(from: backgroundRGB)
        layer.videoGravity = .resizeAspect
        timelineClock.install(on: layer)
        self.displayLayer = layer
    }

    /// 同步更新宿主显示层底色，避免浅色模式或收起缩放边缘闪现黑边。
    func updateLayerBackground(_ backgroundRGB: UInt32) {
        let targetColor = Self.cgColor(from: backgroundRGB)
        if displayLayer.backgroundColor == targetColor { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.backgroundColor = targetColor
        CATransaction.commit()
    }

    private static func cgColor(from rgb: UInt32) -> CGColor {
        let r = CGFloat((rgb >> 16) & 0xFF) / 255.0
        let g = CGFloat((rgb >> 8) & 0xFF) / 255.0
        let b = CGFloat(rgb & 0xFF) / 255.0
        return CGColor(colorSpace: sRGBColorSpace, components: [r, g, b, 1.0]) ?? UIColor.black.cgColor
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

    /// 渲染并推送单帧采样缓冲，确保时间戳严格递增；内容未变时复用已绘制像素缓冲。
    @discardableResult
    func renderAndEnqueue(_ content: PiPRenderContent) -> Bool {
        let buffer: CVPixelBuffer
        if content == cachedSampleContent,
           let cachedPixelBuffer = cachedSampleBufferPixelBuffer {
            buffer = cachedPixelBuffer
        } else {
            ensurePool()
            guard let pool = pixelBufferPool else {
                lastErrorDescription = PiPRenderError.poolMissing.description
                return false
            }

            // IOSurface 配置属于缓冲池属性，不能作为辅助分配属性传入。
            var pixelBuffer: CVPixelBuffer?
            let createStatus = CVPixelBufferPoolCreatePixelBuffer(
                kCFAllocatorDefault, pool, &pixelBuffer)
            guard createStatus == kCVReturnSuccess, let newBuffer = pixelBuffer else {
                lastErrorDescription = PiPRenderError.pixelBufferCreate(status: createStatus).description
                return false
            }

            // 声明 sRGB 与不透明元数据，确保画中画正确识别色彩与透明度。
            CVBufferSetAttachment(newBuffer, kCVImageBufferCGColorSpaceKey, Self.sRGBColorSpace, .shouldPropagate)
            CVBufferSetAttachment(newBuffer, kCVImageBufferAlphaChannelIsOpaque, kCFBooleanTrue, .shouldPropagate)

            guard drawContent(content, into: newBuffer) else {
                lastErrorDescription = PiPRenderError.drawFailed.description
                return false
            }
            cachedSampleContent = content
            cachedSampleBufferPixelBuffer = newBuffer
            buffer = newBuffer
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

        // 保持帧时间戳严格递增并与显示层 controlTimebase 对齐，避免首帧等待。
        var pts = timelineClock.currentTime()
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

        // 标记立即显示，确保暂停态及离散推帧时采样缓冲即时上屏。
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

    /// 同步显示层主控时间基位置与倍速，并将时间钳制在安全时长区间内。
    func syncTimeline(position: Double, duration: Double, rate: Double) {
        timelineClock.sync(position: position, duration: duration, rate: rate)
    }

    /// flush 显示层并将时间基重置到指定位置，同尺寸 `formatDescription` 保持复用。
    func flush(to position: Double = 0, duration: Double = 0, rate: Double = 1.0) {
        if #available(iOS 17.0, *) {
            displayLayer.sampleBufferRenderer.flush()
        } else {
            displayLayer.flush()
        }
        timelineClock.sync(position: position, duration: duration, rate: rate)
        lastPTS = .invalid
        lastErrorDescription = nil
    }

    // MARK: - 资源管理

    /// 释放缓冲池与格式描述，显示层由宿主视图持有。
    func tearDown() {
        flush()
        cachedSampleContent = nil
        cachedSampleBufferPixelBuffer = nil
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

        // SAFETY: 缓冲池与绘制共用不可变画布尺寸及实际行跨度；像素地址仅在 defer 解锁前同步借用。
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: Int(canvasSize.width),
            height: Int(canvasSize.height),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: Self.sRGBColorSpace,
            bitmapInfo: UInt32(CGBitmapInfo.byteOrder32Little.rawValue |
                               CGImageAlphaInfo.premultipliedFirst.rawValue))
        else {
            return false
        }

        context.setFillColor(Self.cgColor(from: content.backgroundRGB))
        context.fill(CGRect(origin: .zero, size: canvasSize))

        guard !content.text.isEmpty else { return true }

        // 原始 BGRA 上下文须显式翻转纵轴，再推入 UIKit 上下文栈绘制文本。
        context.saveGState()
        context.translateBy(x: 0, y: canvasSize.height)
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        drawLyrics(text: content.text, color: AppearanceSettings.uiColor(from: content.textRGB))
        UIGraphicsPopContext()
        context.restoreGState()
        return true
    }

    /// 按单行或双行布局歌词，并将字号缩小至画布可容纳的范围。
    /// 绘制与适配共用真实字体行高和留白，避免下伸部裁切。
    private func drawLyrics(text: String, color: UIColor) {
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
                .foregroundColor: color,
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
            // 与 drawLyrics(text:color:) 使用完全相同的行距公式，避免适配结果与实际排版不一致。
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

    /// 设置 kCMSampleAttachmentKey_DisplayImmediately，使离散推送的采样帧即时显示。
    private func applyDisplayImmediately(to sampleBuffer: CMSampleBuffer) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: true
        ), CFArrayGetCount(attachments) > 0 else { return }
        let dict = unsafeBitCast(
            CFArrayGetValueAtIndex(attachments, 0),
            to: CFMutableDictionary.self
        )
        CFDictionarySetValue(
            dict,
            Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
            Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
        )
    }
}
