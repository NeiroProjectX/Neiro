import SwiftUI
import CryptoKit
import UIKit
import ImageIO

/// 已解码图像的来源标识，防止转场种子被复用到不同 URL。
struct RemoteImageSeed {
    let url: URL
    let image: UIImage
}

/// 按显示尺寸降采样的网络图片视图，复用内存与磁盘缓存。
struct RemoteImage: View {
    let url: URL?
    var contentMode: ContentMode = .fill
    /// 降采样目标尺寸（pt），降低内存占用。
    var targetPointSize: CGSize? = nil
    /// 来源已显示的同一张图片，在目标尺寸解码完成前保持连续显示。
    var initialImage: RemoteImageSeed? = nil
    /// 递增时强制跳过内存与磁盘旧缓存重新拉取远端图片。
    var reloadToken: Int = 0
    /// 无远端地址或加载失败时使用的站内兜底封面。
    var fallbackImage: UIImage? = nil
    /// 失败态是否展示默认图标；渐变氛围封面背景设为 false 以免裁切图标干扰前景排版。
    var showsFailureSymbol: Bool = true
    /// 传入过渡时长时，从占位切换为已加载图像执行平滑透明度淡入（例如 0.2s）。
    var crossfadeDuration: Double? = nil
    /// 开启后常规/方形封面自动居中裁切铺满，极端竖图或超宽图则铺设柔和虚化氛围底衬并居中完整呈现主体。
    var adaptiveBackdropForExtremeAspect: Bool = false
    var onLoadedImage: (@MainActor (URL, UIImage) -> Void)? = nil

    @StateObject private var loader = ImageLoader()
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 图片所属来源的请求上下文；外源子树不携带 asmr.one 的 Referer。
    @Environment(\.sourceRequestContext) private var sourceRequestContext

    /// 区分无 URL 占位（未传入兜底图时以骨架加载呈现）与实际加载失败。
    private func presentationState(for image: UIImage?) -> RemoteImagePresentationState {
        .resolve(hasURL: url != nil, hasImage: image != nil, failed: loader.failed)
    }

    private func displayedImage(in pointSize: CGSize) -> UIImage? {
        let request = SourceImageRequest(url: url, context: sourceRequestContext)
        if let live = Self.imageForDisplay(url: url,
                                           loadedURL: loader.imageRequest == request ? loader.imageURL : nil,
                                           loadedImage: loader.image, initialImage: initialImage) {
            return live
        }
        // 首帧直接同步命中内存缓存，避免展开播放器或切换视图时在 .task 运行前闪出一帧骨架。
        guard let url else { return nil }
        let decodeReq = ImageDecodeRequest(url: url, pointSize: pointSize, scale: displayScale,
                                           mode: contentMode, sourceContext: sourceRequestContext,
                                           reloadToken: reloadToken)
        guard decodeReq.isValid else { return nil }
        return ImageMemoryCache.shared.object(forKey: decodeReq.cacheKey)
    }

    /// URL 切换的首帧可能早于加载任务重启，已加载图像与种子都须匹配当前请求。
    static func imageForDisplay(url: URL?, loadedURL: URL?, loadedImage: UIImage?,
                                initialImage: RemoteImageSeed?) -> UIImage? {
        guard let url else { return nil }
        if loadedURL == url, let loadedImage { return loadedImage }
        return initialImage?.url == url ? initialImage?.image : nil
    }

    var body: some View {
        GeometryReader { geometry in
            let pointSize = targetPointSize ?? geometry.size
            content(in: geometry.size, pointSize: pointSize)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .task(id: ImageDecodeRequest(url: url, pointSize: pointSize, scale: displayScale,
                                            mode: contentMode, sourceContext: sourceRequestContext,
                                            reloadToken: reloadToken)) {
                    loader.load(url, targetPointSize: pointSize, displayScale: displayScale,
                                contentMode: contentMode, sourceContext: sourceRequestContext,
                                reloadToken: reloadToken)
                }
        }
        .clipped()
        .onDisappear { loader.cancel() }
        .onChange(of: LoadedImageIdentity(request: loader.imageRequest, image: loader.image.map(ObjectIdentifier.init)),
                  initial: true) { _, _ in
            guard loader.imageRequest == SourceImageRequest(url: url, context: sourceRequestContext),
                  let image = loader.image, let loadedURL = loader.imageURL else { return }
            onLoadedImage?(loadedURL, image)
        }
    }

    private func content(in containerSize: CGSize, pointSize: CGSize) -> some View {
        let resolvedImage = displayedImage(in: pointSize)
        let state = presentationState(for: resolvedImage)
        return ZStack {
            switch state {
            case .loaded:
                if let image = resolvedImage {
                    renderedLoadedImage(image, in: containerSize)
                        .transition(.opacity)
                }
            case .failed:
                fallbackOrPlaceholder(icon: showsFailureSymbol ? "photo" : nil, tint: NeiroTheme.textTertiary, in: containerSize)
                    .transition(.opacity)
            case .staticPlaceholder:
                if let fallbackImage {
                    Image(uiImage: fallbackImage)
                        .resizable()
                        .interpolation(.high)
                        .antialiased(true)
                        .aspectRatio(contentMode: contentMode)
                        .frame(width: containerSize.width, height: containerSize.height)
                        .clipped()
                        .transition(.opacity)
                } else {
                    NeiroSkeletonBlock(cornerRadius: 0)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
            case .loading:
                NeiroSkeletonBlock(cornerRadius: 0)
                    .accessibilityHidden(true)
                    .transition(.opacity)
            }
        }
        .animation(
            (reduceMotion || crossfadeDuration == nil) ? nil : .easeOut(duration: crossfadeDuration ?? 0.2),
            value: state
        )

    }

    @ViewBuilder
    private func renderedLoadedImage(_ image: UIImage, in containerSize: CGSize) -> some View {
        let ratio = image.size.height > 0 ? image.size.width / image.size.height : 1.0
        let usesAmbientBackdrop = adaptiveBackdropForExtremeAspect && (ratio < 0.85 || ratio > 1.85)
        if usesAmbientBackdrop {
            ZStack {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.medium)
                    .scaledToFill()
                    .frame(width: containerSize.width, height: containerSize.height)
                    .blur(radius: 22)
                    .overlay(Color.black.opacity(0.18))
                    .clipped()
                    .accessibilityHidden(true)
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
                    .antialiased(true)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: containerSize.width, height: containerSize.height)
            }
        } else if contentMode == .fill {
            Image(uiImage: image)
                .resizable()
                .interpolation(.high)
                .antialiased(true)
                .scaledToFill()
                .frame(width: containerSize.width, height: containerSize.height)
                .clipped()
        } else {
            Image(uiImage: image)
                .resizable()
                .interpolation(.high)
                .antialiased(true)
                .aspectRatio(contentMode: .fit)
                .frame(width: containerSize.width, height: containerSize.height)
        }
    }

    @ViewBuilder
    private func fallbackOrPlaceholder(icon: String?, tint: Color, in containerSize: CGSize) -> some View {
        if let fallbackImage {
            Image(uiImage: fallbackImage)
                .resizable()
                .interpolation(.high)
                .antialiased(true)
                .aspectRatio(contentMode: contentMode)
                .frame(width: containerSize.width, height: containerSize.height)
                .clipped()
        } else {
            placeholder(icon: icon, tint: tint)
        }
    }

    private func placeholder(icon: String?, tint: Color) -> some View {
        Rectangle()
            .fill(NeiroTheme.controlFill)
            .overlay {
                if let icon {
                    Image(systemName: icon)
                        .font(.title3)
                        .foregroundStyle(tint)
                }
            }
    }

    private struct LoadedImageIdentity: Equatable {
        let request: SourceImageRequest?
        let image: ObjectIdentifier?
    }
}

/// 内缩渐隐封面底图层：四周保留安全空隙并按接近 4:3 原图比例展示主体，仅在右半收尾区做单段柔和渐隐。
struct NeiroInsetGradientArtworkLayer: View {
    var url: URL? = nil
    var targetPointSize: CGSize = CGSize(width: 240, height: 180)
    var inset: CGFloat = 7
    var cornerRadius: CGFloat = 6
    var maxArtworkWidth: CGFloat = 96
    var widthRatio: CGFloat = 0.44
    var aspectLimitRatio: CGFloat = 1.44
    var isSkeleton: Bool = false
    var reloadToken: Int = 0
    var fallbackImage: UIImage? = nil

    var body: some View {
        GeometryReader { proxy in
            let height = max(0, proxy.size.height - inset * 2)
            let width = min(proxy.size.width * widthRatio, max(1, height) * aspectLimitRatio, maxArtworkWidth)
            ZStack(alignment: .leading) {
                if isSkeleton || url != nil || fallbackImage != nil {
                    Group {
                        if isSkeleton {
                            NeiroSkeletonBlock(cornerRadius: 0)
                        } else {
                            RemoteImage(
                                url: url,
                                contentMode: .fill,
                                targetPointSize: targetPointSize,
                                reloadToken: reloadToken,
                                fallbackImage: fallbackImage,
                                showsFailureSymbol: false
                            )
                        }
                    }
                    .frame(width: width, height: height)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .mask {
                        LinearGradient(stops: [
                            .init(color: .black, location: 0.0),
                            .init(color: .black.opacity(0.98), location: 0.44),
                            .init(color: .black.opacity(0.72), location: 0.64),
                            .init(color: .black.opacity(0.28), location: 0.82),
                            .init(color: .black.opacity(0.06), location: 0.93),
                            .init(color: .clear, location: 1.0)
                        ], startPoint: .leading, endPoint: .trailing)
                    }
                    .padding(.vertical, inset)
                    .padding(.leading, inset)
                }

                LinearGradient(stops: [
                    .init(color: NeiroTheme.surface.opacity(0.0), location: 0.0),
                    .init(color: NeiroTheme.surface.opacity(0.0), location: 0.22),
                    .init(color: NeiroTheme.surface.opacity(0.55), location: 0.36),
                    .init(color: NeiroTheme.surface, location: 0.56)
                ], startPoint: .leading, endPoint: .trailing)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 展示状态决策

/// 图片展示状态；无 URL 且无已加载图片时进入 `staticPlaceholder`（未传兜底图则渲染骨架占位）。
enum RemoteImagePresentationState: Equatable, Sendable {
    case staticPlaceholder
    case loading
    case loaded
    case failed

    /// 优先显示已加载图片，避免残留失败状态覆盖可用内容。
    static func resolve(hasURL: Bool, hasImage: Bool, failed: Bool) -> RemoteImagePresentationState {
        if hasImage { return .loaded }
        if !hasURL { return .staticPlaceholder }
        if failed { return .failed }
        return .loading
    }
}

// MARK: - ImageLoader

/// 按解码尺寸复用图片缓存，并协调可取消的下载与重试。
@MainActor
final class ImageLoader: ObservableObject {
    @Published private(set) var image: UIImage?
    @Published private(set) var failed: Bool = false
    private(set) var imageRequest: SourceImageRequest?
    var imageURL: URL? { imageRequest?.url }

    private var task: Task<Void, Never>?
    private var currentRequestKey: NSString?
    private var lastReloadToken: Int = 0
    private var hasLoadedOnce: Bool = false
    private let session: URLSession

    /// 共享默认会话下的短时失败记录，避免迷你条已确认失败并切回兜底 Logo 后，
    /// 展开全屏播放器时又卡在骨架屏重复等待同一无效图片超时。
    private static var recentFailures: [SourceImageRequest: Date] = [:]
    private static let recentFailureTTL: TimeInterval = 15

    static func hasRecentFailure(for request: SourceImageRequest, now: Date = Date()) -> Bool {
        guard let failedAt = recentFailures[request] else { return false }
        if now.timeIntervalSince(failedAt) <= recentFailureTTL {
            return true
        }
        recentFailures.removeValue(forKey: request)
        return false
    }

    static func recordRecentFailure(for request: SourceImageRequest, now: Date = Date()) {
        recentFailures = recentFailures.filter { now.timeIntervalSince($0.value) <= recentFailureTTL }
        recentFailures[request] = now
    }

    static func clearRecentFailure(for request: SourceImageRequest) {
        recentFailures.removeValue(forKey: request)
    }

    /// 显式刷新前清理指定封面地址的内存与磁盘缓存，使重新挂载的图片视图绕过旧缓存从远端重拉封面。
    static func invalidateCachedImages(for urls: [URL], sourceContext: SourceRequestContext) async {
        let uniqueURLs = Array(Set(urls))
        guard !uniqueURLs.isEmpty else { return }
        for url in uniqueURLs {
            clearRecentFailure(for: SourceImageRequest(url: url, context: sourceContext))
            ImageMemoryCache.shared.removeImages(for: url)
            await ImageDiskCache.shared.remove(url, sourceContext: sourceContext)
        }
    }

    /// 独立限制图片请求并发，避免列表同时加载过多封面。
    private static var _sharedSession: URLSession?
    static var imageSession: URLSession {
        if let existing = _sharedSession { return existing }
        let s = makeImageSession()
        _sharedSession = s
        return s
    }

    static func makeImageSession() -> URLSession {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.httpMaximumConnectionsPerHost = 6
        // 图片仅由 ImageDiskCache 持久化，避免再积累一份不受图片清理控制的 HTTP 缓存。
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil

        return AppNetworkSessions.shared.make(configuration: config)
    }

    init(session: URLSession? = nil) {
        self.session = session ?? Self.imageSession
    }

    /// 界面与锁屏共用同一构造入口，始终按当前内容的来源设置请求头。
    static func makeImageRequest(_ url: URL, sourceContext: SourceRequestContext) -> URLRequest {
        var request = URLRequest(url: url)
        sourceContext.apply(to: &request)
        return request
    }

    /// 界面与锁屏共用数据读取；允许从应用资源目录、本地导入作品库及导入暂存区加载 `file://` 图片。
    static func imageData(for request: URLRequest, session: URLSession) async throws -> Data {
        guard let url = request.url else { throw URLError(.badURL) }
        if url.isFileURL {
            let resolvedPath = url.resolvingSymlinksInPath().path
            var allowedRoots: [String] = [Bundle.main.bundleURL.resolvingSymlinksInPath().path + "/"]
            if let localRoot = LocalAudioLibraryStore.defaultRootDirectory() {
                allowedRoots.append(localRoot.resolvingSymlinksInPath().path + "/")
            }
            let stagingRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("NeiroLocalImportStaging", isDirectory: true)
            allowedRoots.append(stagingRoot.resolvingSymlinksInPath().path + "/")
            guard allowedRoots.contains(where: { resolvedPath.hasPrefix($0) }) else {
                throw URLError(.noPermissionsToReadFile)
            }
            return try await Task.detached(priority: .utility) {
                try Data(contentsOf: url, options: .mappedIfSafe)
            }.value
        }
        let bypassProxy = request.value(forHTTPHeaderField: "User-Agent") == "Neiro"
            && request.value(forHTTPHeaderField: "Referer") == nil
        let (data, response) = try await AppNetworkSessions.shared.current(session, bypassProxy: bypassProxy).data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return data
    }

    func load(_ url: URL?, targetPointSize: CGSize?, displayScale: CGFloat = 1,
              contentMode: ContentMode = .fill,
              sourceContext: SourceRequestContext = .asmrOne,
              reloadToken: Int = 0) {
        let request = ImageDecodeRequest(url: url, pointSize: targetPointSize ?? .zero,
                                        scale: displayScale, mode: contentMode, sourceContext: sourceContext,
                                        reloadToken: reloadToken)
        let key = request.cacheKey
        let forceReload = hasLoadedOnce && reloadToken > 0 && reloadToken != lastReloadToken
        guard key != currentRequestKey || forceReload else { return }
        task?.cancel()
        currentRequestKey = key
        lastReloadToken = reloadToken
        hasLoadedOnce = true
        // 同 URL 仅因布局微调重算目标尺寸时保留旧图继续展示，待新尺寸解码就绪后再静默替换，避免闪出骨架。
        let nextSourceRequest = url.map { SourceImageRequest(url: $0, context: sourceContext) }
        let keepCurrentImage = !forceReload && nextSourceRequest != nil
            && imageRequest == nextSourceRequest && image != nil
        if !keepCurrentImage {
            imageRequest = nil
            image = nil
        }
        failed = false

        guard let url, request.isValid else { return }

        let sourceRequest = SourceImageRequest(url: url, context: sourceContext)
        if forceReload {
            Self.clearRecentFailure(for: sourceRequest)
            ImageMemoryCache.shared.removeObject(forKey: key)
        } else if let cached = ImageMemoryCache.shared.object(forKey: key) {
            Self.clearRecentFailure(for: sourceRequest)
            imageRequest = sourceRequest
            image = cached
            return
        } else if reloadToken == 0,
                  session === Self.imageSession,
                  Self.hasRecentFailure(for: sourceRequest) {
            failed = true
            return
        }

        task = Task { [weak self] in
            guard let self else { return }
            if forceReload {
                await ImageDiskCache.shared.remove(url, sourceContext: sourceContext)
            } else if !url.isFileURL,
                      let data = await ImageDiskCache.shared.read(url, sourceContext: sourceContext),
                      let img = await ImageDecoder.shared.decode(data, request: request) {
                if Task.isCancelled { return }
                Self.clearRecentFailure(for: sourceRequest)
                ImageMemoryCache.shared.store(img, forKey: key, url: url,
                                              cost: ImageDecoder.decodedCost(img))
                self.imageRequest = sourceRequest
                self.image = img
                return
            }
            if url.isFileURL {
                do {
                    let req = Self.makeImageRequest(url, sourceContext: sourceContext)
                    let data = try await Self.imageData(for: req, session: session)
                    if Task.isCancelled { return }
                    guard let img = await ImageDecoder.shared.decode(data, request: request) else {
                        guard !Task.isCancelled else { return }
                        self.failed = true
                        return
                    }
                    guard !Task.isCancelled else { return }
                    ImageMemoryCache.shared.store(img, forKey: key, url: url,
                                                  cost: ImageDecoder.decodedCost(img))
                    self.imageRequest = sourceRequest
                    self.image = img
                } catch {
                    guard !Task.isCancelled else { return }
                    self.failed = true
                }
                return
            }
            // 捕获清理代次，防止下载期间清理缓存后被迟到写入重新填充。
            let writeEpoch = await ImageDiskCache.shared.currentWriteEpoch()
            for attempt in 0..<3 {
                if Task.isCancelled { return }
                do {
                    let req = Self.makeImageRequest(url, sourceContext: sourceContext)
                    let data = try await Self.imageData(for: req, session: session)
                    if Task.isCancelled { return }
                    guard let img = await ImageDecoder.shared.decode(data, request: request) else {
                        guard !Task.isCancelled else { return }
                        if self.session === Self.imageSession {
                            Self.recordRecentFailure(for: sourceRequest)
                        }
                        self.failed = true
                        return
                    }
                    guard !Task.isCancelled else { return }
                    Self.clearRecentFailure(for: sourceRequest)
                    ImageMemoryCache.shared.store(img, forKey: key, url: url,
                                                  cost: ImageDecoder.decodedCost(img))
                    await ImageDiskCache.shared.write(url, data: data, expectedEpoch: writeEpoch,
                                                      sourceContext: sourceContext)
                    if Task.isCancelled { return }
                    self.imageRequest = sourceRequest
                    self.image = img
                    return
                } catch {
                    if Task.isCancelled { return }
                    try? await Task.sleep(nanoseconds: UInt64(150_000_000 * (attempt + 1)))
                }
            }
            guard !Task.isCancelled else { return }
            if self.session === Self.imageSession {
                Self.recordRecentFailure(for: sourceRequest)
            }
            self.failed = true
        }
    }

    /// 取消加载；未完成时释放请求键，使视图再次出现后可以重试。
    func cancel() {
        task?.cancel()
        task = nil
        if image == nil { currentRequestKey = nil }
    }

}

/// 以实际显示像素区分缓存；同一 URL 的列表缩略图不会覆盖大封面。
struct ImageDecodeRequest: Equatable {
    let url: URL?
    let pixelWidth: CGFloat
    let pixelHeight: CGFloat
    let fillsBounds: Bool
    let sourceContext: SourceRequestContext
    var reloadToken: Int = 0

    init(url: URL?, pointSize: CGSize, scale: CGFloat, mode: ContentMode,
         sourceContext: SourceRequestContext = .asmrOne,
         reloadToken: Int = 0) {
        self.url = url
        self.sourceContext = sourceContext
        self.reloadToken = reloadToken
        pixelWidth = (pointSize.width * scale).rounded(.up)
        pixelHeight = (pointSize.height * scale).rounded(.up)
        fillsBounds = mode == .fill
    }

    var isValid: Bool {
        pixelWidth.isFinite && pixelHeight.isFinite && pixelWidth > 0 && pixelHeight > 0
    }

    var cacheKey: NSString {
        let source = SourceImageRequest(url: url, context: sourceContext)
        let reloadSuffix = reloadToken > 0 ? "|r\(reloadToken)" : ""
        return "\(source.cacheIdentity)|\(pixelWidth)x\(pixelHeight)|\(fillsBounds)\(reloadSuffix)" as NSString
    }

    func maximumPixelDimension(sourceWidth: CGFloat, sourceHeight: CGFloat) -> Int? {
        guard isValid, sourceWidth.isFinite, sourceHeight.isFinite,
              sourceWidth > 0, sourceHeight > 0 else { return nil }
        let widthRatio = pixelWidth / sourceWidth
        let heightRatio = pixelHeight / sourceHeight
        let ratio = min(1, fillsBounds ? max(widthRatio, heightRatio) : min(widthRatio, heightRatio))
        // 限制异常长图；正常屏幕封面按显示需求采样，不主动放大源图。
        let dimension = min(4096, max(sourceWidth, sourceHeight) * ratio)
        return Int(max(1, dimension.rounded(.up)))
    }
}

/// 单一串行解码入口，避免列表几十张封面同时进行像素解压。
actor ImageDecoder {
    static let shared = ImageDecoder()

    func decode(_ data: Data, request: ImageDecodeRequest) -> UIImage? {
        guard !Task.isCancelled else { return nil }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawWidth = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let rawHeight = properties[kCGImagePropertyPixelHeight] as? NSNumber else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let rotated = (5...8).contains(orientation)
        let width = CGFloat(truncating: rotated ? rawHeight : rawWidth)
        let height = CGFloat(truncating: rotated ? rawWidth : rawHeight)
        guard let maxPixel = request.maximumPixelDimension(sourceWidth: width, sourceHeight: height) else { return nil }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    nonisolated static func decodedCost(_ image: UIImage) -> Int {
        guard let cgImage = image.cgImage else { return 0 }
        let (cost, overflow) = cgImage.bytesPerRow.multipliedReportingOverflow(by: cgImage.height)
        return overflow ? Int.max : cost
    }
}

// MARK: - 内存缓存

/// 按 URL 与解码尺寸缓存图片，避免全屏封面复用低分辨率缩略图。
final class ImageMemoryCache: NSCache<NSString, UIImage> {
    static let shared = ImageMemoryCache()
    private let lock = NSLock()
    private var keysByPath: [String: Set<NSString>] = [:]

    private override init() {
        super.init()
        countLimit = 200
        totalCostLimit = 100 * 1024 * 1024
    }

    func store(_ image: UIImage, forKey key: NSString, url: URL, cost: Int) {
        setObject(image, forKey: key, cost: cost)
        let bucket = Self.bucketKey(for: url)
        lock.lock()
        keysByPath[bucket, default: []].insert(key)
        lock.unlock()
    }

    func removeImages(for url: URL) {
        let bucket = Self.bucketKey(for: url)
        lock.lock()
        let keys = keysByPath.removeValue(forKey: bucket) ?? []
        lock.unlock()
        for key in keys {
            removeObject(forKey: key)
        }
    }

    override func removeAllObjects() {
        lock.lock()
        keysByPath.removeAll()
        lock.unlock()
        super.removeAllObjects()
    }

    private static func bucketKey(for url: URL) -> String {
        url.isFileURL ? url.standardizedFileURL.resolvingSymlinksInPath().path : url.absoluteString
    }
}

// MARK: - 磁盘缓存

/// 在 actor 内串行管理磁盘图片，以访问时更新的修改时间执行 LRU 淘汰。
actor ImageDiskCache {
    static let shared = ImageDiskCache()

    private let fm = FileManager.default
    private let directory: URL
    private let maxBytes: Int64 = 256 * 1024 * 1024
    /// 协调清理时递增，使清理前发起的下载无法重新写入缓存。
    private var writeEpoch: UInt64 = 0
    /// 增量估算已占字节与全扫间隔计数，避免每次写图都在 actor 内枚举全目录。
    private var trackedBytes: Int64?
    private var writesSinceLastScan = 0
    /// 当前缓存版本（与 init 版本检查一致；清理后须保留，防下次启动误清空）。
    private static let currentVersion = "v6_main_cover_for_lists"

    private init() {
        let caches = (try? fm.url(for: .cachesDirectory, in: .userDomainMask,
                                  appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        directory = caches.appendingPathComponent("neiro/images", isDirectory: true)
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let versionFile = directory.appendingPathComponent(".cache_version")
        if let stored = try? String(contentsOf: versionFile, encoding: .utf8),
           stored == Self.currentVersion {
        } else {
            try? fm.removeItem(at: directory)
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try? Self.currentVersion.write(to: versionFile, atomically: true, encoding: .utf8)
        }
    }

    #if DEBUG
    /// 注入测试目录，跳过可能清空夹具的启动版本检查。
    init(directory: URL) {
        self.directory = directory
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    #endif

    func read(_ url: URL, sourceContext: SourceRequestContext = .asmrOne) -> Data? {
        let path = filePath(for: url, sourceContext: sourceContext)
        guard fm.fileExists(atPath: path.path) else { return nil }
        // 刷新 mtime 供 LRU 用
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: path.path)
        return try? Data(contentsOf: path)
    }

    /// 写入缓存。`expectedEpoch` 须等于发起网络时捕获的 `currentWriteEpoch()`；
    /// 若期间发生清理（epoch 递增），迟到写命中旧 epoch 直接丢弃，不复活缓存。
    func write(_ url: URL, data: Data, expectedEpoch: UInt64,
               sourceContext: SourceRequestContext = .asmrOne) {
        guard expectedEpoch == writeEpoch else { return }
        let path = filePath(for: url, sourceContext: sourceContext)
        let previousSize = (try? path.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        do {
            try fm.createDirectory(at: path.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            try data.write(to: path, options: .atomic)
        } catch {
            return
        }
        let delta = Int64(data.count) - previousSize
        if let current = trackedBytes {
            trackedBytes = max(0, current + delta)
        }
        writesSinceLastScan += 1
        if trackedBytes == nil || (trackedBytes ?? 0) > maxBytes || writesSinceLastScan >= 32 {
            evictIfNeeded()
        }
    }

    /// 清除单张远端图片的本地磁盘缓存，用于单卡「刷新作品」重新拉取封面。
    func remove(_ url: URL, sourceContext: SourceRequestContext = .asmrOne) {
        let path = filePath(for: url, sourceContext: sourceContext)
        let existingSize = (try? path.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        try? fm.removeItem(at: path)
        if let current = trackedBytes, existingSize > 0 {
            trackedBytes = max(0, current - existingSize)
        }
    }

    func clearAll() {
        try? fm.removeItem(at: directory)
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        trackedBytes = 0
        writesSinceLastScan = 0
    }

    /// 获取下载写入所需的清理代次。
    func currentWriteEpoch() -> UInt64 {
        writeEpoch
    }

    /// 先写入版本标记再删除图片，防止删图后因元数据写入失败留下不完整状态。
    /// 清理期间拒绝旧代次写入；删除中途失败会抛错，由调用方重扫实际占用。
    func clearAllCoordinated() async throws -> Int64 {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let versionFile = directory.appendingPathComponent(".cache_version")
        try Self.currentVersion.write(to: versionFile, atomically: true, encoding: .utf8)
        writeEpoch &+= 1
        let cleared = try recursiveClearImageFiles()
        trackedBytes = 0
        writesSinceLastScan = 0
        return cleared
    }

    /// 删除常规图片文件并保留隐藏元数据；枚举、删除或计量溢出失败时抛错，避免报告部分成功。
    private func recursiveClearImageFiles() throws -> Int64 {
        let resourceKeys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey]
        var encounteredError: Error?
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [.skipsHiddenFiles],
            errorHandler: { _, error in
                encounteredError = error
                return false  // 停止枚举，最终 throw
            }) else {
            return 0
        }
        var cleared: Int64 = 0
        while let fileURL = enumerator.nextObject() as? URL {
            let r = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard r.isRegularFile == true else { continue }
            let size = Int64(r.fileSize ?? 0)
            try fm.removeItem(at: fileURL)
            let (sum, overflow) = cleared.addingReportingOverflow(size)
            if overflow {
                throw NSError(domain: "ImageDiskCache", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "清理字节累加溢出"])
            }
            cleared = sum
        }
        if let err = encounteredError {
            throw err
        }
        return cleared
    }

    /// 统计图片文件字节；跳过隐藏元数据与不可读文件，计量溢出时返回 Int64.max。
    /// 图片存于两级子目录 `<prefix>/<hash>`，必须递归枚举，仅扫顶层会得到接近 0 的错误计量。
    func currentBytes() -> Int64 {
        let resourceKeys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey]
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [.skipsHiddenFiles]) else {
            return 0
        }
        var total: Int64 = 0
        while let fileURL = enumerator.nextObject() as? URL {
            guard let r = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  r.isRegularFile == true else { continue }
            let (sum, overflow) = total.addingReportingOverflow(Int64(r.fileSize ?? 0))
            if overflow { return Int64.max }
            total = sum
        }
        return total
    }

    // MARK: - 内部

    private func filePath(for url: URL, sourceContext: SourceRequestContext) -> URL {
        let request = SourceImageRequest(url: url, context: sourceContext)
        let key = SHA256.hash(data: Data(request.cacheIdentity.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let prefix = String(key.prefix(2))
        return directory.appendingPathComponent(prefix, isDirectory: true)
            .appendingPathComponent(key, isDirectory: false)
    }

    private func evictIfNeeded() {
        let cap = maxBytes
        var entries: [(url: URL, size: Int64, mtime: Date)] = []
        let enumerator = fm.enumerator(at: directory,
                                        includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
                                        options: [.skipsHiddenFiles])
        while let url = enumerator?.nextObject() as? URL {
            guard let r = try? url.resourceValues(forKeys: [
                .fileSizeKey, .contentModificationDateKey, .isRegularFileKey
            ]) else { continue }
            if r.isRegularFile != true { continue }
            entries.append((url, Int64(r.fileSize ?? 0),
                            r.contentModificationDate ?? .distantPast))
        }
        var total = entries.reduce(into: Int64(0)) { $0 += $1.size }
        writesSinceLastScan = 0
        guard total > cap else {
            trackedBytes = total
            return
        }
        entries.sort { $0.mtime < $1.mtime }
        for entry in entries {
            if total <= cap { break }
            try? fm.removeItem(at: entry.url)
            total -= entry.size
        }
        trackedBytes = total
    }
}

// MARK: - 图片缓存清理协调

extension ImageDiskCache: ImageCacheClearing {}
