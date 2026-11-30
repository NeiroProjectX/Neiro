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
    /// 加载指示器的几何偏移，用于不对称视觉区域居中对齐。
    var loadingIndicatorOffset: CGSize = .zero
    /// 来源已显示的同一张图片，在目标尺寸解码完成前保持连续显示。
    var initialImage: RemoteImageSeed? = nil
    var onLoadedImage: (@MainActor (URL, UIImage) -> Void)? = nil

    @StateObject private var loader = ImageLoader()
    @Environment(\.displayScale) private var displayScale
    /// 图片所属来源的请求上下文；外源子树不携带 asmr.one 的 Referer。
    @Environment(\.sourceRequestContext) private var sourceRequestContext

    /// 区分无 URL 的静态占位与实际加载失败。
    var presentationState: RemoteImagePresentationState {
        .resolve(hasURL: url != nil, hasImage: displayedImage != nil, failed: loader.failed)
    }

    private var displayedImage: UIImage? {
        let request = SourceImageRequest(url: url, context: sourceRequestContext)
        return Self.imageForDisplay(url: url,
                                    loadedURL: loader.imageRequest == request ? loader.imageURL : nil,
                                    loadedImage: loader.image, initialImage: initialImage)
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
            content
                .frame(width: contentMode == .fill ? geometry.size.width : nil,
                       height: contentMode == .fill ? geometry.size.height : nil)
                .task(id: ImageDecodeRequest(url: url, pointSize: pointSize, scale: displayScale,
                                            mode: contentMode, sourceContext: sourceRequestContext)) {
                    loader.load(url, targetPointSize: pointSize, displayScale: displayScale,
                                contentMode: contentMode, sourceContext: sourceRequestContext)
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

    private var content: some View {
        ZStack {
            switch presentationState {
            case .loaded:
                if let image = displayedImage {
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.high)
                        .antialiased(true)
                        .aspectRatio(contentMode: contentMode)
                }
            case .failed:
                placeholder(icon: "photo", tint: NeiroTheme.textTertiary)
            case .staticPlaceholder:
                placeholder(icon: "music.note", tint: NeiroTheme.textTertiary)
            case .loading:
                placeholder(icon: nil, tint: NeiroTheme.textSecondary)
                    .overlay { ProgressView().tint(NeiroTheme.accent).offset(loadingIndicatorOffset) }
            }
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

// MARK: - 展示状态决策

/// 图片展示状态；无 URL 且无已加载图片时使用静态占位。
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
    private let session: URLSession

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

    /// 界面与锁屏共用数据读取；内置缺省图只允许从应用资源目录加载。
    static func imageData(for request: URLRequest, session: URLSession) async throws -> Data {
        guard let url = request.url else { throw URLError(.badURL) }
        if url.isFileURL {
            let resourceRoot = Bundle.main.bundleURL.resolvingSymlinksInPath().path + "/"
            guard url.resolvingSymlinksInPath().path.hasPrefix(resourceRoot) else {
                throw URLError(.noPermissionsToReadFile)
            }
            return try await Task.detached(priority: .utility) {
                try Data(contentsOf: url, options: .mappedIfSafe)
            }.value
        }
        let (data, response) = try await AppNetworkSessions.shared.current(session).data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return data
    }

    func load(_ url: URL?, targetPointSize: CGSize?, displayScale: CGFloat = 1,
              contentMode: ContentMode = .fill,
              sourceContext: SourceRequestContext = .asmrOne) {
        let request = ImageDecodeRequest(url: url, pointSize: targetPointSize ?? .zero,
                                        scale: displayScale, mode: contentMode, sourceContext: sourceContext)
        let key = request.cacheKey
        guard key != currentRequestKey else { return }
        task?.cancel()
        currentRequestKey = key
        imageRequest = nil
        image = nil
        failed = false

        guard let url, request.isValid else { return }

        if let cached = ImageMemoryCache.shared.object(forKey: key) {
            imageRequest = SourceImageRequest(url: url, context: sourceContext)
            image = cached
            return
        }

        task = Task { [weak self] in
            guard let self else { return }
            if let data = await ImageDiskCache.shared.read(url, sourceContext: sourceContext),
               let img = await ImageDecoder.shared.decode(data, request: request) {
                if Task.isCancelled { return }
                ImageMemoryCache.shared.setObject(img, forKey: key,
                                                  cost: ImageDecoder.decodedCost(img))
                self.imageRequest = SourceImageRequest(url: url, context: sourceContext)
                self.image = img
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
                        self.failed = true
                        return
                    }
                    guard !Task.isCancelled else { return }
                    ImageMemoryCache.shared.setObject(img, forKey: key,
                                                      cost: ImageDecoder.decodedCost(img))
                    await ImageDiskCache.shared.write(url, data: data, expectedEpoch: writeEpoch,
                                                      sourceContext: sourceContext)
                    if Task.isCancelled { return }
                    self.imageRequest = SourceImageRequest(url: url, context: sourceContext)
                    self.image = img
                    return
                } catch {
                    if Task.isCancelled { return }
                    try? await Task.sleep(nanoseconds: UInt64(150_000_000 * (attempt + 1)))
                }
            }
            guard !Task.isCancelled else { return }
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

    init(url: URL?, pointSize: CGSize, scale: CGFloat, mode: ContentMode,
         sourceContext: SourceRequestContext = .asmrOne) {
        self.url = url
        self.sourceContext = sourceContext
        pixelWidth = (pointSize.width * scale).rounded(.up)
        pixelHeight = (pointSize.height * scale).rounded(.up)
        fillsBounds = mode == .fill
    }

    var isValid: Bool {
        pixelWidth.isFinite && pixelHeight.isFinite && pixelWidth > 0 && pixelHeight > 0
    }

    var cacheKey: NSString {
        let source = SourceImageRequest(url: url, context: sourceContext)
        return "\(source.cacheIdentity)|\(pixelWidth)x\(pixelHeight)|\(fillsBounds)" as NSString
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
    private override init() {
        super.init()
        countLimit = 200
        totalCostLimit = 100 * 1024 * 1024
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
        do {
            try fm.createDirectory(at: path.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            try data.write(to: path, options: .atomic)
        } catch {
            return
        }
        evictIfNeeded()
    }

    func clearAll() {
        try? fm.removeItem(at: directory)
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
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
        guard total > cap else { return }
        entries.sort { $0.mtime < $1.mtime }
        for entry in entries {
            if total <= cap { break }
            try? fm.removeItem(at: entry.url)
            total -= entry.size
        }
    }
}

// MARK: - 图片缓存清理协调

extension ImageDiskCache: ImageCacheClearing {}
