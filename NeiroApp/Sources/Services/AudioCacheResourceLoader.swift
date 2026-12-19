import AVFoundation
import Foundation
import UniformTypeIdentifiers

// MARK: - 音频 Range 缓存与自定义 scheme ResourceLoader

/// 为资源加载器提供异步磁盘区间缓存操作；缓存故障不应中断播放。
/// 缺失数据返回 nil；写入可返回 false 或抛错，由加载器忽略缓存写入失败。
protocol AudioRangeCacheStore: Sendable {
    func currentWriteEpoch() async -> UInt64
    func manifest(for key: AudioCacheKey) async throws -> AudioCacheManifest?
    func read(key: AudioCacheKey, range: ByteRange) async throws -> Data?
    func write(key: AudioCacheKey, range: ByteRange, data: Data, contentLength: Int64, expectedEpoch: UInt64) async throws -> Bool
}

/// 不读写缓存的存储实现。
struct NoopAudioRangeCacheStore: AudioRangeCacheStore {
    func currentWriteEpoch() async -> UInt64 { 0 }
    func manifest(for key: AudioCacheKey) async throws -> AudioCacheManifest? { nil }
    func read(key: AudioCacheKey, range: ByteRange) async throws -> Data? { nil }
    func write(key: AudioCacheKey, range: ByteRange, data: Data, contentLength: Int64, expectedEpoch: UInt64) async throws -> Bool { false }
}

// MARK: - 错误与纯策略

enum AudioCacheResourceLoaderError: Error, Equatable, LocalizedError, Sendable {
    case invalidSourceURL
    case invalidRequestRange
    case unauthorized(Int)
    case httpStatus(Int)
    case malformedResponse
    case contentLengthUnavailable
    case dataLengthMismatch
    case nativeFallback
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidSourceURL: return "无效的音频地址"
        case .invalidRequestRange: return "无效的音频字节区间"
        case .unauthorized(let code): return "媒体访问被拒绝（HTTP \(code)）"
        case .httpStatus(let status): return "音频请求失败（HTTP \(status)）"
        case .malformedResponse: return "音频响应格式无效"
        case .contentLengthUnavailable: return "无法确定音频长度"
        case .dataLengthMismatch: return "音频区间长度不匹配"
        case .nativeFallback: return "切换原生音频流"
        case .cancelled: return "音频请求已取消"
        }
    }
}

/// 隔离资源加载请求的代次门禁，防止换轨或销毁后的网络响应完成旧请求。
final class AudioResourceGenerationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int
    private var standbyValue: Int?

    init(initialValue: Int = 0) {
        value = initialValue
    }

    func advance(to newValue: Int) {
        lock.lock()
        value = newValue
        standbyValue = nil
        lock.unlock()
    }

    /// 预载下一轨期间放行待机代次，切换或废除后立即收回。
    func setStandby(_ newStandbyValue: Int?) {
        lock.lock()
        standbyValue = newStandbyValue
        lock.unlock()
    }

    func isCurrent(_ generation: Int) -> Bool {
        lock.lock()
        let result = (value == generation) || (standbyValue == generation)
        lock.unlock()
        return result
    }
}

/// 按优先级提供可用流媒体端点。
typealias AudioEndpointCandidateProvider = @Sendable () -> [APIEndpoint]

/// 按注入顺序重写源 URL 的端点，避免旧源地址绕过手动选择；没有有效候选时使用原地址。
/// 签名 CDN URL 不写入候选清单，每次请求都回到源端点并由 URLSession 跟随 302。
struct AudioStreamEndpointResolver: Sendable {
    let candidateProvider: AudioEndpointCandidateProvider

    static let `default` = AudioStreamEndpointResolver(
        candidateProvider: { EndpointID.allEndpoints })

    /// 透传原始地址，不按主站镜像表改写域名，供自建服务器或独立源直连使用。
    static let passthrough = AudioStreamEndpointResolver(
        candidateProvider: { [] })

    init(candidateProvider: @escaping AudioEndpointCandidateProvider = { EndpointID.allEndpoints }) {
        self.candidateProvider = candidateProvider
    }

    func candidates(for sourceURL: URL) -> [URL] {
        guard let scheme = sourceURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return []
        }
        let endpoints = candidateProvider()
        if endpoints.isEmpty {
            return [sourceURL]
        }
        var result: [URL] = []
        var seen = Set<String>()
        for endpoint in endpoints {
            guard var components = URLComponents(url: sourceURL, resolvingAgainstBaseURL: false),
                  let endpointComponents = URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false),
                  let endpointScheme = endpointComponents.scheme,
                  let endpointHost = endpointComponents.host else { continue }
            components.scheme = endpointScheme
            components.host = endpointHost
            components.port = endpointComponents.port
            guard let candidate = components.url,
                  seen.insert(candidate.absoluteString).inserted else { continue }
            result.append(candidate)
        }
        return result.isEmpty ? [sourceURL] : result
    }
}

/// Content-Range 解析结果。
struct AudioContentRange: Equatable, Sendable {
    let range: ByteRange
    let contentLength: Int64
}

/// 解析 HTTP 区间并计算分块、淘汰和重试策略。
enum AudioResourceHTTPPolicy {
    private static let hlsMIMETypes: Set<String> = [
        "application/vnd.apple.mpegurl",
        "application/x-mpegurl",
        "application/mpegurl",
        "audio/mpegurl"
    ]

    static func parseContentRange(_ value: String) -> AudioContentRange? {
        let parts = value.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }

        let unitAndBounds = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
        let totalPart = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard totalPart != "*" else { return nil }
        let unitParts = unitAndBounds.split(separator: " ", maxSplits: 1)
        guard unitParts.count == 2,
              unitParts[0].lowercased() == "bytes" else { return nil }
        let bounds = unitParts[1].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2,
              let lower = Int64(String(bounds[0]).trimmingCharacters(in: .whitespacesAndNewlines)),
              let upper = Int64(String(bounds[1]).trimmingCharacters(in: .whitespacesAndNewlines)),
              let total = Int64(totalPart),
              total > 0,
              let range = ByteRange(lower: lower, upper: upper),
              upper < total else { return nil }
        return AudioContentRange(range: range, contentLength: total)
    }

    static func requestedRange(offset: Int64, length: Int64, contentLength: Int64?) -> ByteRange? {
        guard offset >= 0, length > 0 else { return nil }
        let (end, overflow) = offset.addingReportingOverflow(length - 1)
        guard !overflow else { return nil }
        if let contentLength {
            guard contentLength > 0 else { return nil }
        }
        let upper = contentLength.map { min(end, $0 - 1) } ?? end
        guard upper >= offset else { return nil }
        return ByteRange(lower: offset, upper: upper)
    }

    /// 响应区间是否完整覆盖请求区间（服务器可能返回更大区间）。
    static func responseCovers(_ requested: ByteRange, _ response: ByteRange) -> Bool {
        response.lower <= requested.lower && response.upper >= requested.upper
    }

    /// 拆分连续区间并裁至已知资源末尾；端点溢出时饱和为 Int64.max，非法入参返回空。
    static func chunkPlan(offset: Int64, length: Int64, contentLength: Int64?, maxChunk: Int64) -> [ByteRange] {
        guard offset >= 0, length > 0, maxChunk > 0 else { return [] }
        let (end, endOverflow) = offset.addingReportingOverflow(length - 1)
        var upper = endOverflow ? Int64.max : end
        if let contentLength, contentLength > 0 {
            guard contentLength > offset else { return [] }
            upper = min(upper, contentLength - 1)
        }
        guard upper >= offset else { return [] }
        var chunks: [ByteRange] = []
        var cursor = offset
        while cursor <= upper {
            let (chunkEnd, chunkOverflow) = cursor.addingReportingOverflow(maxChunk - 1)
            let resolvedEnd = chunkOverflow ? Int64.max : min(upper, chunkEnd)
            guard let chunk = ByteRange(lower: cursor, upper: resolvedEnd) else { break }
            chunks.append(chunk)
            let (next, nextOverflow) = resolvedEnd.addingReportingOverflow(1)
            if nextOverflow { break }
            cursor = next
        }
        return chunks
    }

    /// 按访问顺序淘汰旧片段；超限单段也移除，非正容量返回空。
    static func trimmedSegments(_ segments: [(range: ByteRange, data: Data)],
                               maxBytes: Int64) -> [(range: ByteRange, data: Data)] {
        guard maxBytes > 0 else { return [] }
        var arr = segments
        func computeTotal() -> Int64 {
            var total: Int64 = 0
            for item in arr {
                let (sum, overflow) = total.addingReportingOverflow(Int64(item.data.count))
                if overflow { return Int64.max }
                total = sum
            }
            return total
        }
        var total = computeTotal()
        while total > maxBytes, !arr.isEmpty {
            arr.removeFirst()
            total = computeTotal()
        }
        return arr
    }

    static func isHLS(contentType: String?, url: URL) -> Bool {
        let mime = contentType?
            .split(separator: ";", maxSplits: 1)
            .first
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return (mime.map { hlsMIMETypes.contains($0) } ?? false)
            || url.pathExtension.lowercased() == "m3u8"
            || url.absoluteString.lowercased().contains(".m3u8?")
    }

    /// 401/403 永不 fallback；5xx 与传输错误才允许在候选端点间有限切换。
    static func shouldFallback(statusCode: Int?) -> Bool {
        guard let statusCode else { return true }
        return (500..<600).contains(statusCode)
    }
    static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError
            || (error as? URLError)?.code == .cancelled
    }

    /// 网络 transport、5xx 和响应格式错误允许有限 fallback；401/403 与其他 4xx 不允许。
    static func shouldRetry(_ error: Error) -> Bool {
        guard !isCancellation(error) else { return false }
        guard let loaderError = error as? AudioCacheResourceLoaderError else { return true }
        switch loaderError {
        case .httpStatus(let status): return shouldFallback(statusCode: status)
        case .invalidSourceURL, .invalidRequestRange, .unauthorized(_),
             .contentLengthUnavailable, .nativeFallback, .cancelled:
            return false
        case .malformedResponse, .dataLengthMismatch:
            return true
        }
    }
}

/// 根据已缓存区间计算命中与缺口，不执行 I/O。
struct AudioRangeRequestPlan: Equatable, Sendable {
    let requested: ByteRange
    let missing: [ByteRange]

    var isCacheHit: Bool { missing.isEmpty }

    init(requested: ByteRange, cached: RangeSet) {
        self.requested = requested
        self.missing = cached.gaps(within: requested)
    }
}

/// 携带实际网络返回区间，避免将共享请求的子区间误当完整命中。
struct AudioFetchedRange: Sendable {
    let range: ByteRange
    let data: Data
}

/// 协调可取消的 Range 请求，并在区间互相包含时共享网络任务。
/// 仅互相包含的区间共享任务，缺少的部分另行补齐；无订阅者时取消底层请求。
final class AudioRangeSingleFlight: @unchecked Sendable {
    typealias Operation = @Sendable (ByteRange, URL) async throws -> AudioFetchedRange

    private let operation: Operation
    private let lock = NSLock()
    private var flights: [Flight] = []
    private var cancelled = false

    init(operation: @escaping Operation) {
        self.operation = operation
    }

    func fetch(_ range: ByteRange, preferredURL: URL) async throws -> AudioFetchedRange {
        let flight: Flight
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            throw CancellationError()
        }
        if let existing = flights.first(where: { $0.canShare(with: range) }) {
            existing.addSubscriber()
            flight = existing
            lock.unlock()
        } else {
            let created = Flight(range: range)
            flights.append(created)
            let task = Task<AudioFetchedRange, Error> { [weak self] in
                guard let self else { throw CancellationError() }
                defer { self.finish(created) }
                return try await self.operation(range, preferredURL)
            }
            created.install(task)
            created.addSubscriber()
            flight = created
            lock.unlock()
        }

        guard let task = flight.taskSnapshot() else { throw CancellationError() }
        let subscription = Subscription(flight: flight)
        do {
            try Task.checkCancellation()
            let result = try await withTaskCancellationHandler(operation: {
                try Task.checkCancellation()
                let result = try await task.value
                try Task.checkCancellation()
                return result
            }, onCancel: {
                subscription.release()
            })
            subscription.release()
            return result
        } catch {
            subscription.release()
            throw error
        }
    }

    func cancel() {
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            return
        }
        cancelled = true
        let tasks = flights.compactMap { $0.taskSnapshot() }
        lock.unlock()
        tasks.forEach { $0.cancel() }
    }

    private func finish(_ flight: Flight) {
        flight.markCompleted()
        lock.lock()
        flights.removeAll { $0 === flight }
        lock.unlock()
    }

    private final class Flight: @unchecked Sendable {
        let range: ByteRange
        private let lock = NSLock()
        private var task: Task<AudioFetchedRange, Error>?
        private var subscribers = 0
        private var completed = false

        init(range: ByteRange) {
            self.range = range
        }

        func install(_ task: Task<AudioFetchedRange, Error>) {
            lock.lock()
            self.task = task
            lock.unlock()
        }

        func taskSnapshot() -> Task<AudioFetchedRange, Error>? {
            lock.lock()
            let task = self.task
            lock.unlock()
            return task
        }

        func canShare(with requested: ByteRange) -> Bool {
            lock.lock()
            let result = !completed
                && task != nil
                && task?.isCancelled == false
                && (RangeSet([range]).covers(requested) || RangeSet([requested]).covers(range))
            lock.unlock()
            return result
        }

        func addSubscriber() {
            lock.lock()
            subscribers += 1
            lock.unlock()
        }

        func releaseSubscriber() {
            lock.lock()
            if subscribers > 0 { subscribers -= 1 }
            let shouldCancel = subscribers == 0 && !completed
            let task = self.task
            lock.unlock()
            if shouldCancel { task?.cancel() }
        }

        func markCompleted() {
            lock.lock()
            completed = true
            lock.unlock()
        }
    }

    private final class Subscription: @unchecked Sendable {
        private let lock = NSLock()
        private var released = false
        private let flight: Flight

        init(flight: Flight) {
            self.flight = flight
        }

        func release() {
            lock.lock()
            guard !released else {
                lock.unlock()
                return
            }
            released = true
            lock.unlock()
            flight.releaseSubscriber()
        }
    }
}

// MARK: - HTTP 辅助

/// 分块加载请求上下文：区分主站、自建鉴权源与代理直连策略，避免向外部或自建服务器误送主站头信息。
struct AudioResourceRequestContext: Sendable, Equatable {
    let headers: [String: String]
    let userAgent: String
    let bypassProxy: Bool
    let stripsAuthHeadersOnCrossHostRedirect: Bool

    static let asmrOne = AudioResourceRequestContext(
        headers: ["Referer": AudioCacheHTTPHeaders.referer],
        userAgent: AudioCacheHTTPHeaders.userAgent,
        bypassProxy: false,
        stripsAuthHeadersOnCrossHostRedirect: false
    )
}

/// 浏览器 UA / Referer 与自定义来源头注入工具，供请求与重定向复用。
enum AudioCacheHTTPHeaders {
    static let userAgent = APIClient.browserUserAgent
    static let referer = "https://www.asmr.one/"

    private static func isSensitiveAuthHeader(_ name: String) -> Bool {
        name.caseInsensitiveCompare("Authorization") == .orderedSame
            || name.caseInsensitiveCompare("Cookie") == .orderedSame
    }

    static func apply(to request: inout URLRequest,
                      context: AudioResourceRequestContext = .asmrOne,
                      includeSensitiveHeaders: Bool = true) {
        request.setValue(context.userAgent, forHTTPHeaderField: "User-Agent")
        for (name, value) in context.headers {
            if name.caseInsensitiveCompare("User-Agent") == .orderedSame { continue }
            if !includeSensitiveHeaders && isSensitiveAuthHeader(name) { continue }
            request.setValue(value, forHTTPHeaderField: name)
        }
    }
}

/// 修正重定向请求，保留 Range，并按同域/跨域策略决定是否继续携带鉴权头。
enum AudioCacheRedirectPolicy {
    static func resolve(originalRequest: URLRequest,
                        response: HTTPURLResponse,
                        newRequest: URLRequest,
                        context: AudioResourceRequestContext = .asmrOne) -> URLRequest {
        var redirected = newRequest
        if let originalRange = originalRequest.value(forHTTPHeaderField: "Range") {
            redirected.setValue(originalRange, forHTTPHeaderField: "Range")
        }
        let isSameHost: Bool
        if let oldHost = originalRequest.url?.host,
           let newHost = newRequest.url?.host {
            isSameHost = oldHost.caseInsensitiveCompare(newHost) == .orderedSame
        } else {
            isSameHost = false
        }
        let includeSensitive = isSameHost || !context.stripsAuthHeadersOnCrossHostRedirect
        AudioCacheHTTPHeaders.apply(to: &redirected, context: context, includeSensitiveHeaders: includeSensitive)
        return redirected
    }
}

/// 重定向时从已有请求恢复 Range 与来源请求头。
final class AudioCacheRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let requestContext: AudioResourceRequestContext

    init(requestContext: AudioResourceRequestContext = .asmrOne) {
        self.requestContext = requestContext
        super.init()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        AppProxyAuthentication.respond(session: session, to: challenge, completion: completionHandler)
    }


    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let original = task.currentRequest ?? request
        let resolved = AudioCacheRedirectPolicy.resolve(
            originalRequest: original,
            response: response,
            newRequest: request,
            context: requestContext)
        completionHandler(resolved)
    }
}

/// HTTP 响应快照，供 probe / range-fetch 与测试消费。
struct AudioHTTPResponse: Sendable {
    let statusCode: Int
    let data: Data
    let contentType: String?
    let contentLength: Int64?
    let contentRange: String?
}

/// 从 HTTPURLResponse 取 Content-Length（非负整数），否则 nil。
func audioContentLength(from response: HTTPURLResponse) -> Int64? {
    guard let value = response.value(forHTTPHeaderField: "Content-Length"),
          let length = Int64(value.trimmingCharacters(in: .whitespacesAndNewlines)),
          length >= 0 else {
        return nil
    }
    return length
}

/// 由 MIME、调用方类型提示或 URL 扩展名推断 UTType identifier，供 contentInformationRequest。
/// 反代/TG 节点常返回 `application/octet-stream` 等泛化二进制类型，此时退回扩展名提示以免 AVPlayer 误判为 `public.data`。
func audioContentTypeIdentifier(mime: String?, url: URL, extensionHint: String? = nil) -> String {
    if let mime,
       let rawType = mime.split(separator: ";", maxSplits: 1).first {
        let normalizedMIME = String(rawType).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isGenericBinaryMIME = [
            "",
            "application/octet-stream",
            "binary/octet-stream",
            "application/x-unknown",
            "*/*"
        ].contains(normalizedMIME)
        if !isGenericBinaryMIME,
           let identifier = UTType(mimeType: normalizedMIME)?.identifier {
            return identifier
        }
    }
    if let extensionHint, !extensionHint.isEmpty,
       let identifier = UTType(filenameExtension: extensionHint)?.identifier {
        return identifier
    }
    return UTType(filenameExtension: url.pathExtension)?.identifier ?? "public.audio"
}

/// 发起携带 Range 与来源请求头的 HTTP 请求并返回响应快照。
struct AudioCacheHTTPClient: Sendable {
    let session: URLSession
    let requestContext: AudioResourceRequestContext

    init(session: URLSession, requestContext: AudioResourceRequestContext = .asmrOne) {
        self.session = session
        self.requestContext = requestContext
    }

    func fetch(url: URL, range: ByteRange) async throws -> AudioHTTPResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("bytes=\(range.lower)-\(range.upper)", forHTTPHeaderField: "Range")
        AudioCacheHTTPHeaders.apply(to: &request, context: requestContext)
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        let activeSession = (try? AppNetworkSessions.shared.current(session, bypassProxy: requestContext.bypassProxy)) ?? session
        let transfer = AudioBoundedHTTPTransfer(
            maximumBytes: AudioCacheResourceLoader.maxAcceptableResponseBytes)
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                transfer.start(session: activeSession, request: request, continuation: continuation)
            }
        }, onCancel: {
            transfer.cancel()
        })
    }
}

/// 仅为启用缓存且具备缓存身份的 HTTP 音频创建加载器；按媒体路由区分主站白名单与自建直连。
enum AudioPlaybackRouting {
    enum Route: Sendable, Equatable {
        case native
        case customLoader
    }

    static func route(forStreamURL url: URL?,
                      cacheKey: AudioCacheKey?,
                      cachingEnabled: Bool,
                      mediaRoute: AudioMediaRoute = .asmrOne) -> Route {
        guard cachingEnabled,
              cacheKey != nil,
              let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return .native
        }
        switch mediaRoute {
        case .asmrOne:
            // 默认或主站路由时严格拦截外部 CDN 主机，避免错误改写与送出 asmr.one Referer。
            guard EndpointID.allEndpoints.contains(where: { $0.host == url.host }) else {
                return .native
            }
            return .customLoader
        case .selfHosted:
            return .customLoader
        case .local, .external:
            return .native
        }
    }
}

// MARK: - EOF 请求纯决策

/// 将已知资源末尾的探读视为成功，保证 AVPlayer 能正常发出播放结束通知。
enum AudioResourceEOFDecision: Sendable, Equatable {
    case finishSuccessfully
    case resolveRange

    /// 偏移到达已知末尾时结束请求；未知或负长度仍走常规区间解析。
    static func resolve(requestedOffset: Int64, contentLength: Int64?) -> AudioResourceEOFDecision {
        guard let contentLength, contentLength >= 0 else { return .resolveRange }
        return requestedOffset >= contentLength ? .finishSuccessfully : .resolveRange
    }
}

// MARK: - ResourceLoader

/// 为 HTTP 音频提供分块 Range 加载、磁盘/内存缓存与单飞请求合并；不支持时回退原生 `AVURLAsset`。
/// 先对字节 `0-0` 探测资源长度与 MIME，仅有效 `206 Content-Range` 走分块缓存；200、HLS 或超过 2 MB 上限的响应交还原生播放。
/// 401/403 认证错误立即终止不切换镜像，5xx 与传输错误在候选端点间有限重试，所有回调前均校验取消状态与播放代次。
final class AudioCacheResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "neiro-audio"

    /// 共享复用窗口按最近访问淘汰；每个在途请求另持有不超过一个 chunk 的拼装片段。
    static let maxMemoryBufferBytes: Int64 = 8 * 1024 * 1024

    /// 分块交付的字节上限，避免请求整首音频时产生过高内存峰值。
    static let maxResponseChunkBytes: Int64 = 1 * 1024 * 1024

    /// 可接受的单次响应上限；响应超限时回退到原生 `AVURLAsset`，避免整首音频驻留内存。
    static let maxAcceptableResponseBytes: Int64 = 2 * 1024 * 1024

    let delegateQueue: DispatchQueue

    private let sourceURL: URL
    private let cacheKey: AudioCacheKey?
    private let cacheStore: any AudioRangeCacheStore
    /// 调用方给出的音频格式提示，仅在 MIME 缺失且 URL 扩展名不可用时生效。
    private let contentTypeHint: String?
    private let resolver: AudioStreamEndpointResolver
    private let httpClient: AudioCacheHTTPClient
    private let ownsSession: Bool
    private let redirectDelegate: AudioCacheRedirectDelegate?
    private let generation: Int
    private let generationGate: AudioResourceGenerationGate
    private let onNativeFallback: (@Sendable (Int, URL) -> Void)?

    private let lock = NSLock()
    private var cancelled = false
    private var singleFlight: AudioRangeSingleFlight?
    private var requestTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var cancelledRequestIDs: Set<ObjectIdentifier> = []
    private var probeTask: Task<AudioResourceProbe, Error>?
    private var probeResult: AudioResourceProbe?
    /// 本次探测由本地完整缓存直接命中，未发生网络请求。
    private var probeServedFromLocalCache = false
    private var memorySegments: [MemorySegment] = []
    private var didEmitNativeFallback = false
    private var writeEpoch: UInt64 = 0
    private var didCaptureWriteEpoch = false
    /// 并发请求共享一次代次读取，避免跨越清理操作后捕获不同版本；不跨 await 持锁。
    private var epochTask: Task<UInt64, Never>?
    /// 取消后使旧代次读取结果失效，防止迟到任务覆盖状态。
    private var epochTaskToken: UInt64 = 0

    init(sourceURL: URL,
         cacheKey: AudioCacheKey?,
         generation: Int,
         generationGate: AudioResourceGenerationGate,
         cacheStore: any AudioRangeCacheStore = NoopAudioRangeCacheStore(),
         resolver: AudioStreamEndpointResolver = .default,
         requestContext: AudioResourceRequestContext = .asmrOne,
         httpClient: AudioCacheHTTPClient? = nil,
         onNativeFallback: (@Sendable (Int, URL) -> Void)? = nil,
         contentTypeHint: String? = nil) {
        self.sourceURL = sourceURL
        self.cacheKey = cacheKey
        self.generation = generation
        self.generationGate = generationGate
        self.cacheStore = cacheStore
        self.contentTypeHint = contentTypeHint
        self.resolver = resolver
        self.onNativeFallback = onNativeFallback
        self.delegateQueue = DispatchQueue(label: "com.neiro.audio-resource-loader.\(UUID().uuidString)")

        if let httpClient {
            self.httpClient = httpClient
            self.ownsSession = false
            self.redirectDelegate = nil
        } else {
            let configuration = URLSessionConfiguration.default
            configuration.timeoutIntervalForRequest = 15
            configuration.timeoutIntervalForResource = 30
            configuration.httpMaximumConnectionsPerHost = 8

            let delegate = AudioCacheRedirectDelegate(requestContext: requestContext)
            self.redirectDelegate = delegate
            let session = AppNetworkSessions.shared.make(configuration: configuration, delegate: delegate)
            self.httpClient = AudioCacheHTTPClient(session: session, requestContext: requestContext)
            self.ownsSession = true
        }
        super.init()
        singleFlight = AudioRangeSingleFlight { [weak self] range, preferredURL in
            guard let self else { throw CancellationError() }
            return try await self.performRangeFetch(range, preferredURL: preferredURL)
        }
    }

    deinit {
        cancel()
        if ownsSession {
            AppNetworkSessions.shared.invalidate(httpClient.session)
        }
    }

    /// 构造自定义 scheme URL，将实际网络请求交由加载器处理。
    static func assetURL(for sourceURL: URL, key: AudioCacheKey?, generation: Int) -> URL? {
        guard let scheme = sourceURL.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = "resource"
        components.path = "/audio"
        var items = [
            URLQueryItem(name: "url", value: sourceURL.absoluteString),
            URLQueryItem(name: "generation", value: String(generation))
        ]
        if let key {
            if let scope = key.scope {
                items.append(URLQueryItem(name: "scope", value: scope))
            }
            items.append(URLQueryItem(name: "workId", value: String(key.workId)))
            items.append(URLQueryItem(name: "hash", value: key.hash))
        }
        components.queryItems = items
        return components.url
    }

    /// 主动取消 loader：切轨、停止清空队列或旧 asset 替换时调用。
    func cancel() {
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            return
        }
        cancelled = true
        cancelledRequestIDs.formUnion(requestTasks.keys)
        let tasks = Array(requestTasks.values)
        let probe = probeTask
        let singleFlight = self.singleFlight
        epochTaskToken &+= 1
        let epoch = epochTask
        requestTasks.removeAll()
        probeTask = nil
        epochTask = nil
        lock.unlock()

        tasks.forEach { $0.cancel() }
        probe?.cancel()
        singleFlight?.cancel()
        epoch?.cancel()
    }

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        let id = ObjectIdentifier(loadingRequest)
        // 返回 true 后由代理负责保活请求，直到异步处理完成或取消。
        let task = Task { [weak self, loadingRequest] in
            guard let self else { return }
            await self.process(loadingRequest)
        }
        lock.lock()
        if cancelled {
            lock.unlock()
            task.cancel()
        } else {
            requestTasks[id] = task
            lock.unlock()
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        let id = ObjectIdentifier(loadingRequest)
        lock.lock()
        let task = requestTasks.removeValue(forKey: id)
        if task != nil {
            cancelledRequestIDs.insert(id)
        }
        lock.unlock()
        task?.cancel()
    }

    // MARK: - 请求处理

    private func process(_ loadingRequest: AVAssetResourceLoadingRequest) async {
        let id = ObjectIdentifier(loadingRequest)
        defer {
            lock.lock()
            requestTasks.removeValue(forKey: id)
            cancelledRequestIDs.remove(id)
            lock.unlock()
        }

        do {
            try ensureUsable()
            let probe = try await ensureProbe()
            try ensureUsable()

            if probe.mode == .native {
                emitNativeFallback(url: probe.sourceURL)
                // 播放器会在主线程替换为原生 AVURLAsset；此时旧 asset 会取消本请求。
                // 没有 fallback 接收方时才结束请求，避免 AVPlayer 先进入 failed 状态。
                if onNativeFallback == nil {
                    finish(loadingRequest, id: id, error: AudioCacheResourceLoaderError.nativeFallback)
                }
                return
            }

            if let information = loadingRequest.contentInformationRequest {
                information.contentType = audioContentTypeIdentifier(
                    mime: probe.contentType, url: sourceURL, extensionHint: contentTypeHint)
                information.contentLength = probe.contentLength ?? 0
                information.isByteRangeAccessSupported = true
            }

            guard let dataRequest = loadingRequest.dataRequest else {
                finish(loadingRequest, id: id)
                return
            }
            let requestedOffset = dataRequest.requestedOffset
            let requestedLength = Int64(dataRequest.requestedLength)
            if AudioResourceEOFDecision.resolve(
                requestedOffset: requestedOffset,
                contentLength: probe.contentLength) == .finishSuccessfully {
                finish(loadingRequest, id: id)
                return
            }
            // AVPlayer 请求到资源末尾时设置 requestsAllDataToEndOfResource，此时 requestedLength 为 0；
            // 用 contentLength 推导实际长度，避免被当作空请求拒绝。
            let resolvedLength: Int64
            if requestedLength <= 0 || dataRequest.requestsAllDataToEndOfResource {
                guard let contentLength = probe.contentLength,
                      contentLength > requestedOffset else {
                    throw AudioCacheResourceLoaderError.invalidRequestRange
                }
                resolvedLength = contentLength - requestedOffset
            } else {
                resolvedLength = requestedLength
            }
            // 分块即时交给 AVPlayer，避免 EOF 或大区间请求一次性拉取整首音频造成内存峰值。
            let chunks = AudioResourceHTTPPolicy.chunkPlan(
                offset: requestedOffset,
                length: resolvedLength,
                contentLength: probe.contentLength,
                maxChunk: Self.maxResponseChunkBytes)
            guard !chunks.isEmpty else {
                throw AudioCacheResourceLoaderError.invalidRequestRange
            }
            for chunk in chunks {
                try ensureUsable()
                let chunkData = try await load(
                    range: chunk,
                    contentLength: probe.contentLength ?? 0,
                    preferredURL: probe.sourceURL)
                try ensureUsable()
                dataRequest.respond(with: chunkData)
            }
            finish(loadingRequest, id: id)
        } catch is CancellationError {
            finish(loadingRequest, id: id, error: AudioCacheResourceLoaderError.cancelled)
        } catch let error as AudioCacheResourceLoaderError {
            if case .nativeFallback = error {
                emitNativeFallback(url: selectedSourceURL())
                if onNativeFallback == nil {
                    finish(loadingRequest, id: id, error: error)
                }
                return
            }
            finish(loadingRequest, id: id, error: error)
        } catch {
            finish(loadingRequest, id: id, error: error)
        }
    }

    private func finish(_ loadingRequest: AVAssetResourceLoadingRequest,
                        id: ObjectIdentifier,
                        error: Error? = nil) {
        lock.lock()
        let shouldSkip = cancelled || cancelledRequestIDs.contains(id)
        lock.unlock()
        guard !shouldSkip else { return }
        if let error {
            loadingRequest.finishLoading(with: error)
        } else {
            loadingRequest.finishLoading()
        }
    }

    private func ensureUsable() throws {
        lock.lock()
        let isCancelled = cancelled
        lock.unlock()
        guard !isCancelled, generationGate.isCurrent(generation) else {
            throw CancellationError()
        }
        try Task.checkCancellation()
    }

    // MARK: - 探测

    private func ensureProbe() async throws -> AudioResourceProbe {
        lock.lock()
        if let probeResult {
            lock.unlock()
            return probeResult
        }
        if let probeTask {
            lock.unlock()
            return try await probeTask.value
        }
        let task = Task<AudioResourceProbe, Error> { [weak self] in
            guard let self else { throw AudioCacheResourceLoaderError.cancelled }
            return try await self.performProbe()
        }
        probeTask = task
        lock.unlock()

        do {
            let result = try await task.value
            lock.lock()
            probeResult = result
            probeTask = nil
            lock.unlock()
            return result
        } catch {
            lock.lock()
            probeTask = nil
            lock.unlock()
            throw error
        }
    }

    private func performProbe() async throws -> AudioResourceProbe {
        // 离线快速通道：清单完整且首字节可读时直接裁定为 ranged，跳过网络探测。
        if let key = cacheKey,
           let head = ByteRange(lower: 0, upper: 0),
           let manifest = try? await cacheStore.manifest(for: key),
           manifest.contentLength > 0,
           manifest.isFullyCached,
           let headData = try? await cacheStore.read(key: key, range: head),
           !headData.isEmpty {
            probeServedFromLocalCache = true
            return AudioResourceProbe(mode: .ranged, contentLength: manifest.contentLength,
                                      contentType: nil, sourceURL: sourceURL)
        }
        let candidates = resolver.candidates(for: sourceURL)
        guard !candidates.isEmpty,
              let probeRange = ByteRange(lower: 0, upper: 0) else {
            throw AudioCacheResourceLoaderError.invalidSourceURL
        }
        var lastError: Error = AudioCacheResourceLoaderError.malformedResponse

        for candidate in candidates {
            do {
                try ensureUsable()
                let response = try await httpClient.fetch(url: candidate, range: probeRange)
                try ensureUsable()
                if response.statusCode == 401 || response.statusCode == 403 {
                    throw AudioCacheResourceLoaderError.unauthorized(response.statusCode)
                }
                guard (200..<300).contains(response.statusCode) else {
                    let error = AudioCacheResourceLoaderError.httpStatus(response.statusCode)
                    guard AudioResourceHTTPPolicy.shouldFallback(statusCode: response.statusCode) else {
                        throw error
                    }
                    lastError = error
                    continue
                }

                if AudioResourceHTTPPolicy.isHLS(contentType: response.contentType, url: candidate) {
                    return AudioResourceProbe(
                        mode: .native,
                        contentLength: response.contentLength,
                        contentType: response.contentType,
                        sourceURL: candidate)
                }

                if response.statusCode == 206,
                   let contentRange = response.contentRange.flatMap(AudioResourceHTTPPolicy.parseContentRange),
                   contentRange.range.lower == 0,
                   Int64(response.data.count) == contentRange.range.length {
                    remember(contentRange.range, data: response.data)
                    await writeCachedRange(contentRange.range,
                                            data: response.data,
                                            contentLength: contentRange.contentLength)
                    return AudioResourceProbe(
                        mode: .ranged,
                        contentLength: contentRange.contentLength,
                        contentType: response.contentType,
                        sourceURL: candidate)
                }

                // 200（不支持 Range）或 206 缺合法 Content-Range：退回原生资产，不伪造可 seek。
                return AudioResourceProbe(
                    mode: .native,
                    contentLength: response.contentLength,
                    contentType: response.contentType,
                    sourceURL: candidate)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch let error as AudioCacheResourceLoaderError {
                try ensureUsable()
                if error == .nativeFallback {
                    return AudioResourceProbe(mode: .native, contentLength: nil,
                                              contentType: nil, sourceURL: candidate)
                }
                guard AudioResourceHTTPPolicy.shouldRetry(error) else { throw error }
                lastError = error
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    // MARK: - 缓存命中、缺口与单飞

    func load(range: ByteRange, contentLength: Int64, preferredURL: URL) async throws -> Data {
        // 单次只拼装一个分块，避免整曲区间导致内存峰值过高。
        guard range.length <= Self.maxResponseChunkBytes else {
            throw AudioCacheResourceLoaderError.invalidRequestRange
        }
        try ensureUsable()
        var segments = await loadStoreSegments(overlapping: range, contentLength: contentLength)
        var covered = RangeSet(segments.map { $0.range })
        while true {
            try ensureUsable()
            let plan = AudioRangeRequestPlan(requested: range, cached: covered)
            if plan.isCacheHit {
                guard let assembled = assemble(range: range, segments: segments) else {
                    throw AudioCacheResourceLoaderError.dataLengthMismatch
                }
                return assembled
            }

            // 共享 flight 可能只返回 gap 的子区间。本请求直接保有新增数据，
            // 共享缓存的驱逐或拒写都不能撤销已完成的进展。
            guard let gap = plan.missing.first else {
                throw AudioCacheResourceLoaderError.dataLengthMismatch
            }
            let fetched = try await fetchSingleFlight(gap, preferredURL: preferredURL)
            guard Int64(fetched.data.count) == fetched.range.length else {
                throw AudioCacheResourceLoaderError.dataLengthMismatch
            }
            guard let retained = clipped(
                MemorySegment(range: fetched.range, data: fetched.data), to: gap) else {
                throw AudioCacheResourceLoaderError.dataLengthMismatch
            }
            let nextCovered = covered.inserting(retained.range)
            guard nextCovered.totalLength > covered.totalLength else {
                throw AudioCacheResourceLoaderError.dataLengthMismatch
            }
            segments.append(retained)
            covered = nextCovered
            remember(fetched.range, data: fetched.data)
            await writeCachedRange(fetched.range,
                                    data: fetched.data,
                                    contentLength: contentLength)
        }
    }

    private func loadStoreSegments(overlapping requested: ByteRange, contentLength: Int64) async -> [MemorySegment] {
        lock.lock()
        let touched = memorySegments.filter { $0.range.overlaps(requested) }
        memorySegments.removeAll { $0.range.overlaps(requested) }
        memorySegments.append(contentsOf: touched)
        lock.unlock()
        var segments: [MemorySegment] = []
        var covered = RangeSet.empty
        for segment in touched {
            for gap in covered.gaps(within: requested) {
                if let retained = clipped(segment, to: gap) {
                    segments.append(retained)
                    covered = covered.inserting(retained.range)
                }
            }
        }
        guard let key = cacheKey, !covered.covers(requested) else { return segments }

        let manifest: AudioCacheManifest?
        do {
            manifest = try await cacheStore.manifest(for: key)
        } catch {
            return segments
        }
        guard let manifest, manifest.contentLength == contentLength else { return segments }

        for storedRange in manifest.cachedRanges.ranges {
            guard let overlap = intersection(storedRange, requested) else { continue }
            for gap in covered.gaps(within: overlap) {
                if let data = try? await cacheStore.read(key: key, range: gap),
                   Int64(data.count) == gap.length {
                    segments.append(MemorySegment(range: gap, data: data))
                    covered = covered.inserting(gap)
                    remember(gap, data: data)
                }
            }
        }
        return segments
    }

    private func fetchSingleFlight(_ range: ByteRange, preferredURL: URL) async throws -> AudioFetchedRange {
        guard let singleFlight else { throw CancellationError() }
        return try await singleFlight.fetch(range, preferredURL: preferredURL)
    }

    private func remember(_ range: ByteRange, data: Data) {
        guard Int64(data.count) == range.length else { return }
        lock.lock()
        memorySegments.removeAll { AudioResourceHTTPPolicy.responseCovers($0.range, range) }
        memorySegments.append(MemorySegment(range: range, data: data))
        trimMemoryLocked()
        lock.unlock()
    }

    /// 超限时淘汰最久未访问的片段，与播放位置的前后方向无关。
    private func trimMemoryLocked() {
        let tuples = memorySegments.map { (range: $0.range, data: $0.data) }
        let trimmed = AudioResourceHTTPPolicy.trimmedSegments(
            tuples, maxBytes: Self.maxMemoryBufferBytes)
        memorySegments = trimmed.map { MemorySegment(range: $0.range, data: $0.data) }
    }

    private func assemble(range: ByteRange, segments: [MemorySegment]) -> Data? {
        guard range.length <= Int64(Int.max),
              let capacity = Int(exactly: range.length) else { return nil }
        let segments = segments.sorted { lhs, rhs in
            if lhs.range.lower != rhs.range.lower { return lhs.range.lower < rhs.range.lower }
            return lhs.range.upper < rhs.range.upper
        }

        var result = Data(capacity: capacity)
        var cursor = range.lower
        for segment in segments {
            guard segment.range.upper >= cursor else { continue }
            guard segment.range.lower <= cursor else { return nil }
            let upper = min(range.upper, segment.range.upper)
            let start = cursor - segment.range.lower
            let count = upper - cursor + 1
            guard start >= 0,
                  count > 0,
                  let startIndex = Int(exactly: start),
                  let countIndex = Int(exactly: count) else { return nil }
            let (endIndex, overflow) = startIndex.addingReportingOverflow(countIndex)
            guard !overflow, endIndex <= segment.data.count else { return nil }
            result.append(segment.data.subdata(in: startIndex..<endIndex))
            if upper == range.upper { return result }
            cursor = upper + 1
        }
        return nil
    }

    private func clipped(_ segment: MemorySegment, to bounds: ByteRange) -> MemorySegment? {
        guard let overlap = intersection(segment.range, bounds),
              let start = Int(exactly: overlap.lower - segment.range.lower),
              let count = Int(exactly: overlap.length),
              start <= segment.data.count, count <= segment.data.count - start else { return nil }
        return MemorySegment(range: overlap, data: segment.data.subdata(in: start..<(start + count)))
    }

    private func intersection(_ lhs: ByteRange, _ rhs: ByteRange) -> ByteRange? {
        let lower = max(lhs.lower, rhs.lower)
        let upper = min(lhs.upper, rhs.upper)
        return upper >= lower ? ByteRange(lower: lower, upper: upper) : nil
    }

    private func selectedSourceURL() -> URL {
        lock.lock()
        let selected = probeResult?.sourceURL ?? sourceURL
        lock.unlock()
        return selected
    }

    private func candidates(preferredURL: URL?) -> [URL] {
        var result: [URL] = []
        var seen = Set<String>()
        if let preferredURL, seen.insert(preferredURL.absoluteString).inserted {
            result.append(preferredURL)
        }
        for candidate in resolver.candidates(for: sourceURL)
            where seen.insert(candidate.absoluteString).inserted {
            result.append(candidate)
        }
        return result
    }

    // MARK: - 网络

    private func performRangeFetch(_ range: ByteRange, preferredURL: URL) async throws -> AudioFetchedRange {
        // 探测由本地完整缓存满足却仍出现缺口，说明数据文件被系统清理或截断：
        // 只试首个镜像允许一次回源自愈，不遍历全部端点，避免离线时逐个等待超时。
        lock.lock()
        let servedFromLocalCache = probeServedFromLocalCache
        lock.unlock()
        let allCandidates = candidates(preferredURL: preferredURL)
        let effectiveCandidates = servedFromLocalCache ? Array(allCandidates.prefix(1)) : allCandidates
        var lastError: Error = AudioCacheResourceLoaderError.malformedResponse
        for candidate in effectiveCandidates {
            do {
                try ensureUsable()
                let response = try await httpClient.fetch(url: candidate, range: range)
                try ensureUsable()
                if response.statusCode == 401 || response.statusCode == 403 {
                    throw AudioCacheResourceLoaderError.unauthorized(response.statusCode)
                }
                if response.statusCode == 200 {
                    // 200 对 Range 请求表示服务器不支持区间，交还原生 AVURLAsset。
                    throw AudioCacheResourceLoaderError.nativeFallback
                }
                guard response.statusCode == 206 else {
                    let error = AudioCacheResourceLoaderError.httpStatus(response.statusCode)
                    guard AudioResourceHTTPPolicy.shouldFallback(statusCode: response.statusCode) else {
                        throw error
                    }
                    lastError = error
                    continue
                }
                if AudioResourceHTTPPolicy.isHLS(contentType: response.contentType, url: candidate) {
                    throw AudioCacheResourceLoaderError.nativeFallback
                }
                guard let contentRange = response.contentRange.flatMap(AudioResourceHTTPPolicy.parseContentRange),
                      AudioResourceHTTPPolicy.responseCovers(range, contentRange.range),
                      Int64(response.data.count) == contentRange.range.length else {
                    let error = AudioCacheResourceLoaderError.malformedResponse
                    lastError = error
                    continue
                }
                guard contentRange.range.length <= Self.maxAcceptableResponseBytes else {
                    throw AudioCacheResourceLoaderError.nativeFallback
                }
                // 首个镜像已能回源说明网络可用，后续缺口恢复完整端点重试。
                lock.lock()
                probeServedFromLocalCache = false
                lock.unlock()
                return AudioFetchedRange(range: contentRange.range, data: response.data)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch let error as AudioCacheResourceLoaderError {
                guard AudioResourceHTTPPolicy.shouldRetry(error) else { throw error }
                lastError = error
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func emitNativeFallback(url: URL) {
        lock.lock()
        guard !didEmitNativeFallback else {
            lock.unlock()
            return
        }
        didEmitNativeFallback = true
        lock.unlock()
        onNativeFallback?(generation, url)
    }

    /// 写入前检查取消状态与播放代次，并携带清理代次；无缓存键或缓存写入失败均不影响播放。
    func writeCachedRange(_ range: ByteRange, data: Data, contentLength: Int64) async {
        let epoch = await captureEpochIfNeeded()
        do {
            try ensureUsable()
        } catch {
            return
        }
        guard let cacheKey else { return }
        _ = try? await cacheStore.write(
            key: cacheKey, range: range, data: data,
            contentLength: contentLength, expectedEpoch: epoch)
    }

    /// 每个加载器只捕获一次写入代次，并发调用共享任务；清理后不重捕获，防止旧下载重新填充缓存。
    func captureEpochIfNeeded() async -> UInt64 {
        lock.lock()
        if didCaptureWriteEpoch {
            let value = writeEpoch
            lock.unlock()
            return value
        }
        // cancel 后不再新建 store 读取；返回已捕获值或 0（调用方 ensureUsable 会阻止写）。
        if cancelled {
            let value = writeEpoch
            lock.unlock()
            return value
        }
        let myToken: UInt64
        let taskToAwait: Task<UInt64, Never>
        if let existing = epochTask {
            myToken = epochTaskToken
            taskToAwait = existing
            lock.unlock()
        } else {
            epochTaskToken &+= 1
            myToken = epochTaskToken
            let task = Task<UInt64, Never> { [cacheStore] in
                await cacheStore.currentWriteEpoch()
            }
            epochTask = task
            taskToAwait = task
            lock.unlock()
        }
        let value = await taskToAwait.value
        lock.lock()
        // 取消会使任务身份失效；创建者与等待者都只能返回已确认的代次。
        if epochTaskToken == myToken && !cancelled && !didCaptureWriteEpoch {
            writeEpoch = value
            didCaptureWriteEpoch = true
            epochTask = nil
        }
        let committed = writeEpoch
        lock.unlock()
        return committed
    }

    private struct AudioResourceProbe: Sendable {
        enum Mode: Sendable, Equatable {
            case ranged
            case native
        }

        let mode: Mode
        let contentLength: Int64?
        let contentType: String?
        let sourceURL: URL
    }

    private struct MemorySegment: Sendable {
        let range: ByteRange
        let data: Data

        init(range: ByteRange, data: Data) {
            self.range = range
            self.data = data
        }
    }
}
