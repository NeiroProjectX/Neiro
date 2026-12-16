import Foundation

// MARK: - 预取契约

/// 单条主站音轨的离线预取输入；作品级元数据同时供快照落库使用。
struct AudioPrefetchRequest: Sendable {
    /// 缓存身份（workId + 资源 hash）。
    let key: AudioCacheKey
    /// 主站端点源地址；host 须在 `EndpointID.allEndpoints` 内。
    let sourceURL: URL
    /// 主站 `Work.id`。
    let workID: Int
    /// 真实 RJ 番号，来自 `Work.sourceId`。
    let sourceID: String
    let title: String
    let circleName: String
    /// 完整绝对封面 URL，离线展示原样复用。
    let coverURLString: String
    /// 作品完整音轨元数据；写入成功后整表交给 `CachedWorkMetadataStore.recordTracks`。
    let tracks: [CachedTrackMetadata]
    /// 完成后是否写入用户保留标记。
    let pinRetained: Bool

    init?(key: AudioCacheKey,
          sourceURL: URL,
          workID: Int,
          sourceID: String,
          title: String,
          circleName: String,
          coverURLString: String,
          tracks: [CachedTrackMetadata],
          pinRetained: Bool) {
        guard workID > 0 else { return nil }
        guard AudioPrefetchRequest.isHTTPURL(sourceURL) else { return nil }
        self.key = key
        self.sourceURL = sourceURL
        self.workID = workID
        self.sourceID = sourceID
        self.title = title
        self.circleName = circleName
        self.coverURLString = coverURLString
        self.tracks = tracks
        self.pinRetained = pinRetained
    }

    private static func isHTTPURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }
}

/// 单条音轨的预取终态。单轨网络失败与缺块归类为 `partial`，逐块原因只用于内部判断。
enum PrefetchOutcome: Sendable, Equatable {
    /// 已完整缓存，未产生网络流量。
    case upToDate
    /// 资源已完整写入并提交清单。
    case completed
    /// 缺块或区间不可服务：该轨缓存仍为部分状态，同作品其余音轨仍可继续尝试。
    case partial
    /// 非主站地址、低盘熔断或代次失效：同作品后续音轨必然同样失败，批次应提前结束。
    case workAborted
    case cancelled
}

/// 主站音频离线预取协调器：补齐区间、落库元数据并联动缓存维护。
///
/// 并发上限由内部信号量显式约束（actor 重入本身不限制并行）；
/// `AudioDiskCache` 的同步方法经 `Task.detached` 执行，`AudioCacheMaintenance`
/// 一律经 `MainActor.run` 调用，二者都不占用本 actor 的执行器。
actor AudioPrefetchCoordinator {

    /// 单次分块请求的字节上限（4 MB）；每个缺口按该粒度切分为闭区间依次拉取并落盘。
    static let chunkBytes: Int64 = 1024 * 1024 * 4

    /// 首次探测的 range 字节数：取整块大小，使探测与补块共用同一响应上界预算。
    /// 该区间上界可越过文件末尾，服务端按 RFC 7233 夹紧后仍由区间相交校验接受。
    private static let probeBytes: Int64 = 1024 * 1024 * 4

    /// 单次预取响应的内存接收上限（6 MB，须 ≥ `chunkBytes`）；单轨内按缺口串行分块，跨轨并发上限为 2。
    private static let maxChunkResponseBytes: Int64 = 6 * 1024 * 1024

    /// 进度发布的最小字节间隔：与 1% 台阶取较大者，限制单轨跨 MainActor 的发布次数。
    private static let progressMinStepBytes: Int64 = 2 * 1024 * 1024

    /// 进度发布的最小时间间隔：字节台阶未跨过时按该时间门限补发，避免长时间无进度更新。
    private static let progressMinStepInterval: Duration = .milliseconds(500)

    /// 单次请求的最大重试次数（首次尝试之外），只覆盖超时与连接类瞬时错误。
    private static let maxRetryCount = 2

    /// 重试退避基数：第 n 次重试等待 `base × 2^(n-1)` 加随机抖动。
    private static let retryBackoff: Duration = .seconds(1)

    /// `AudioDiskCache` 同步调用的执行优先级，避免阻塞 actor 执行器。
    private static let cachePriority = TaskPriority.utility

    private let diskCache: AudioDiskCache
    private let maintenance: AudioCacheMaintenance
    private let metadataStore: CachedWorkMetadataStore
    private let httpClient: AudioCacheHTTPClient
    /// 端点候选解析：与播放链路一致地重写镜像 host，使镜像不可用时仍能完成预取。
    private let resolver: AudioStreamEndpointResolver
    /// 生效并发上限：入参夹紧到 [1, 2]。
    let maxConcurrent: Int
    /// 由协调器自建并在释放时回收的网络会话；外部注入测试会话保持原生命周期。
    private let ownedSession: URLSession?
    /// 真后台离线下载管理器；注入后将符合条件的整轨离线下载交由系统后台会话。
    private let backgroundDownloadManager: BackgroundAudioDownloadManager?

    private let limiter: AudioPrefetchLimiter
    private var inFlight: [AudioCacheKey: Task<PrefetchOutcome, Never>] = [:]
    private var inFlightWaiterCounts: [AudioCacheKey: Int] = [:]
    private var activeBatches: [UUID: Int] = [:]
    private var cancelledBatches: Set<UUID> = []

    init(diskCache: AudioDiskCache,
         maintenance: AudioCacheMaintenance,
         metadataStore: CachedWorkMetadataStore,
         httpClient: AudioCacheHTTPClient,
         resolver: AudioStreamEndpointResolver = .default,
         maxConcurrent: Int = 2,
         ownsSession: Bool = false,
         backgroundDownloadManager: BackgroundAudioDownloadManager? = nil) {
        self.diskCache = diskCache
        self.maintenance = maintenance
        self.metadataStore = metadataStore
        self.httpClient = httpClient
        self.resolver = resolver
        let limit = Swift.max(1, Swift.min(maxConcurrent, 2))
        self.maxConcurrent = limit
        self.limiter = AudioPrefetchLimiter(limit: limit)
        self.ownedSession = ownsSession ? httpClient.session : nil
        self.backgroundDownloadManager = backgroundDownloadManager
    }

    deinit {
        if let ownedSession {
            AppNetworkSessions.shared.invalidate(ownedSession)
        }
    }

    /// 创建预取专用 HTTP 客户端（20 秒请求空闲超时 / 600 秒资源总超时），配合重定向代理保留 Range 与自定义请求头。
    static func makeHTTPClient() -> AudioCacheHTTPClient {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 600
        configuration.httpMaximumConnectionsPerHost = 8
        let delegate = AudioCacheRedirectDelegate()
        let session = AppNetworkSessions.shared.make(configuration: configuration, delegate: delegate)
        return AudioCacheHTTPClient(session: session)
    }

    // MARK: - 预取

    /// 预取一部作品的若干音轨；返回其中最终态最严重的一条。
    /// 在作品级失败（低盘熔断 / 代次失效 / 非主站）或整批取消时提前结束，单轨普通失败不阻断其余音轨。
    func prefetch(workID: Int, requests: [AudioPrefetchRequest]) async -> PrefetchOutcome {
        let batchID = UUID()
        activeBatches[batchID] = workID
        let inProcessRequests: [AudioPrefetchRequest]
        let backgroundRequests: [AudioPrefetchRequest]
        if let backgroundDownloadManager {
            let split = backgroundDownloadManager.splitRequests(requests)
            backgroundRequests = split.background
            inProcessRequests = split.inProcess
        } else {
            backgroundRequests = []
            inProcessRequests = requests
        }
        defer {
            activeBatches.removeValue(forKey: batchID)
            cancelledBatches.remove(batchID)
            let unfinishedKeys = inProcessRequests.map(\.key)
            Task { @MainActor in
                AudioCacheProgressStore.shared.cleanupUnfinished(keys: unfinishedKeys, workID: workID)
            }
        }
        var worst = PrefetchOutcome.upToDate
        if !backgroundRequests.isEmpty, let backgroundDownloadManager {
            let bgOutcome = await backgroundDownloadManager.enqueueAndAwait(requests: backgroundRequests, workID: workID)
            if bgOutcome.severity > worst.severity { worst = bgOutcome }
            if bgOutcome == .workAborted || bgOutcome == .cancelled { return worst }
        }
        for request in inProcessRequests {
            if Task.isCancelled || cancelledBatches.contains(batchID) {
                if PrefetchOutcome.cancelled.severity > worst.severity { worst = .cancelled }
                break
            }
            let outcome = await prefetch(request, workID: workID)
            if outcome.severity > worst.severity { worst = outcome }
            if outcome == .workAborted || outcome == .cancelled { break }
        }
        return worst
    }

    /// 预取单条音轨：同一缓存身份已有在途任务时共享其结果；调用方取消时向下透传给在途任务。
    @discardableResult
    func prefetch(_ request: AudioPrefetchRequest, workID: Int) async -> PrefetchOutcome {
        guard request.workID == workID else { return .partial }
        let task: Task<PrefetchOutcome, Never>
        if let existing = inFlight[request.key] {
            task = existing
            inFlightWaiterCounts[request.key, default: 0] += 1
        } else {
            let created = Task<PrefetchOutcome, Never> { [weak self] in
                guard let self else { return PrefetchOutcome.cancelled }
                return await self.run(request)
            }
            inFlight[request.key] = created
            inFlightWaiterCounts[request.key] = 1
            task = created
        }
        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { await self.releaseWaiterAndCancelIfUnused(for: request.key, task: task) }
        }
        releaseWaiter(for: request.key, task: task)
        return outcome
    }

    private func releaseWaiterAndCancelIfUnused(for key: AudioCacheKey, task: Task<PrefetchOutcome, Never>) {
        guard inFlight[key] != nil else { return }
        let remaining = (inFlightWaiterCounts[key] ?? 1) - 1
        if remaining <= 0 {
            inFlightWaiterCounts[key] = 0
            task.cancel()
        } else {
            inFlightWaiterCounts[key] = remaining
        }
    }

    private func releaseWaiter(for key: AudioCacheKey, task: Task<PrefetchOutcome, Never>) {
        guard inFlight[key] != nil else { return }
        if let remaining = inFlightWaiterCounts[key], remaining > 1 {
            inFlightWaiterCounts[key] = remaining - 1
        } else {
            inFlightWaiterCounts.removeValue(forKey: key)
            inFlight.removeValue(forKey: key)
        }
    }

    /// 取消该作品全部在途预取与外层批次并等待收尾，`clearWork` / 剪枝前调用以避免迟到写入竞态。
    func cancel(workID: Int) async {
        for (batchID, batchWorkID) in activeBatches where batchWorkID == workID {
            cancelledBatches.insert(batchID)
        }
        var tasks: [Task<PrefetchOutcome, Never>] = []
        for (key, task) in inFlight where key.workId == workID {
            task.cancel()
            tasks.append(task)
        }
        for task in tasks {
            _ = await task.value
        }
        await backgroundDownloadManager?.cancel(workID: workID)
    }

    // MARK: - 单条执行

    /// 单条预取时序：边界校验 → 并发槽 → 保护 → 进度入册 → 缺块补写 → 元数据 → 释放保护。
    func run(_ request: AudioPrefetchRequest) async -> PrefetchOutcome {
        guard !Task.isCancelled else { return .cancelled }
        // 主站边界：解析出的候选 host 必须全在端点白名单内，外源地址不得进入该链路
        // （`AudioCacheKey` 无法替代此校验）。
        let candidates = fetchCandidates(for: request.sourceURL)
        guard !candidates.isEmpty else { return .workAborted }
        // 低盘熔断：空间未知或已低于阈值时拒绝，不产生任何网络流量。
        let isLowDisk = await Task.detached(priority: Self.cachePriority) { [diskCache] in
            diskCache.availableDiskBytes() == nil || diskCache.isLowDiskMode
        }.value
        guard !isLowDisk else { return .workAborted }

        // 并发槽与运行时保护必须成对：取消等待中的任务时槽位由 limiter 归还。
        guard await limiter.acquire() else { return .cancelled }
        await MainActor.run { [maintenance] in maintenance.markProtected(request.key) }

        // 代次在任何写入前捕获；清空后捕获到旧代次的任务会以 staleEpoch 被拒。
        let epoch = await currentWriteEpoch()
        let manifest = try? await fetchManifest(for: request.key)
        guard !Task.isCancelled else {
            await release(request, limiterSlot: true)
            return .cancelled
        }

        // 前置守卫全部通过，真正下载前入册；若清单已有缓存字节，则带入初值基线，避免断点续传时进度归零跳变。
        let initialFraction: Double? = manifest.flatMap { m in
            guard m.contentLength > 0 else { return nil }
            return Double(m.cachedBytes) / Double(m.contentLength)
        }
        await AudioCacheProgressStore.shared.begin(key: request.key, workID: request.workID, initialFraction: initialFraction)

        if let manifest {
            guard manifest.contentLength > 0,
                  let full = ByteRange(lower: 0, upper: manifest.contentLength - 1) else {
                await finishProgress(request, complete: false)
                await release(request, limiterSlot: true)
                return .partial
            }
            let gaps = manifest.cachedRanges.gaps(within: full)
            return await finish(request, contentLength: manifest.contentLength, epoch: epoch,
                                gaps: gaps, limiterSlot: true)
        }

        // 无清单：先探测一次取 contentLength，并顺带落盘首块。
        switch await probe(request, epoch: epoch) {
        case .stale:
            // 清空已失效：安全退出，不重试也不复活条目；同作品后续音轨同样必然失败。
            // 取消与代次失效共用该终态，以取消状态优先，避免把用户取消计为作品级失败。
            await finishProgress(request, complete: false)
            await release(request, limiterSlot: true)
            return Task.isCancelled ? .cancelled : .workAborted
        case .failed:
            // 探测无可用响应：本轨记部分状态并落库，不升级为作品级失败。
            return await partialExit(request)
        case .lengthOnly(let contentLength):
            // 冷对象只返回整曲 200 且响应体不可用：按已知长度转入缺块补写，字节由 206 区间路径取回。
            guard let full = ByteRange(lower: 0, upper: contentLength - 1) else {
                return await partialExit(request)
            }
            return await finish(request, contentLength: contentLength, epoch: epoch,
                                gaps: [full], limiterSlot: true)
        case .written(let contentLength, let remaining):
            return await finish(request, contentLength: contentLength, epoch: epoch,
                                gaps: remaining, limiterSlot: true)
        }
    }

    /// 收尾：补缺口 → 进度出口 → 用户保留 → 元数据落库（未补满同样落库并携带进度）→ 触发维护 → 释放保护与槽位。
    /// `defer` 不能 await，故所有出口显式成对释放。
    private func finish(_ request: AudioPrefetchRequest,
                        contentLength: Int64,
                        epoch: UInt64,
                        gaps: [ByteRange],
                        limiterSlot: Bool) async -> PrefetchOutcome {
        let gapResult = await downloadGaps(gaps, request: request,
                                           contentLength: contentLength, epoch: epoch)
        guard gapResult == .filled else {
            await finishProgress(request, complete: false)
            await release(request, limiterSlot: limiterSlot)
            if Task.isCancelled { return .cancelled }
            if gapResult == .stale { return .workAborted }
            if gapResult == .lengthChanged {
                // 丢弃与远端已不一致的陈旧清单（用 clearEntry 而非 clearKeys：不推进代次，
                // 避免连带作废其他预取）。下次尝试会重新探测并按新长度补齐，使条目能够收敛。
                let key = request.key
                await Task.detached(priority: Self.cachePriority) { [diskCache] in
                    _ = try? diskCache.clearEntry(for: key)
                }.value
            }
            // 未补满也落库：部分完成的音轨据此在展柜可见，重新发起即从缺口续传。
            let partialProgress = await cachedProgress(for: request.key, contentLength: contentLength)
            await recordMetadata(request, progress: partialProgress)
            return .partial
        }

        // 收尾复核：分块期间可能被代次未变的删除重建清单，只有清单确认完整才判为完成。
        let closingManifest = (try? await fetchManifest(for: request.key)).flatMap { $0 }
        let isFullyCached = closingManifest?.isFullyCached ?? false
        guard isFullyCached else {
            // 未完整：按当前清单落部分进度（清单已消失记 0），条目保留在展柜中可继续缓存。
            if !Task.isCancelled {
                let partialProgress = closingManifest.map { Self.progressFraction($0) } ?? 0
                await recordMetadata(request, progress: partialProgress)
            }
            await finishProgress(request, complete: false)
            await release(request, limiterSlot: limiterSlot)
            return Task.isCancelled ? .cancelled : .partial
        }

        if request.pinRetained {
            try? await Task.detached(priority: Self.cachePriority) { [diskCache] in
                try diskCache.setUserRetained(request.key, retained: true)
            }.value
        }

        await recordMetadata(request, progress: nil)
        await MainActor.run { [maintenance] in maintenance.trigger(.cacheWrite) }
        await finishProgress(request, complete: true)
        await release(request, limiterSlot: limiterSlot)
        return .completed
    }

    /// 逐缺口按 `chunkBytes` 分块补写；每写入一块即推进进度发布，任一块失败即停止。
    /// 进度经 500ms 时间门限与字节台阶取或后发布；此处不再回读清单，占比由内存游标与清单已缓存字节推出。
    private func downloadGaps(_ gaps: [ByteRange],
                              request: AudioPrefetchRequest,
                              contentLength: Int64,
                              epoch: UInt64) async -> GapFillResult {
        // 步长取 1% 与 2MB 的较大者，单轨发布次数收敛到百次量级。
        let stepBytes = Swift.max(Self.progressMinStepBytes, contentLength / 100)
        let baseline = baselineCachedBytes(for: gaps, contentLength: contentLength)
        var written: Int64 = 0
        var publishedBytes: Int64 = 0
        var publishedFraction = 0.0
        var publishedAny = false
        var lastPublish = ContinuousClock.now

        for gap in gaps {
            var cursor = gap.lower
            while cursor <= gap.upper {
                guard !Task.isCancelled else { return .interrupted }
                let (end, overflow) = cursor.addingReportingOverflow(Self.chunkBytes - 1)
                let upper = overflow ? gap.upper : Swift.min(gap.upper, end)
                guard let chunk = ByteRange(lower: cursor, upper: upper) else { return .unavailable }
                switch await writeChunk(chunk, request: request,
                                        contentLength: contentLength, epoch: epoch) {
                case .written:
                    written += chunk.length
                    let now = ContinuousClock.now
                    if !publishedAny
                        || written - publishedBytes >= stepBytes
                        || now - lastPublish >= Self.progressMinStepInterval {
                        publishedFraction = await advanceProgress(request,
                                                                  fraction: Self.writtenFraction(baseline: baseline,
                                                                                                 written: written,
                                                                                                 contentLength: contentLength),
                                                                  notBelow: publishedFraction)
                        publishedBytes = written
                        publishedAny = true
                        lastPublish = now
                    }
                case .failed:
                    if publishedAny, written > publishedBytes {
                        _ = await advanceProgress(request,
                                                  fraction: Self.writtenFraction(baseline: baseline,
                                                                                 written: written,
                                                                                 contentLength: contentLength),
                                                  notBelow: publishedFraction)
                    }
                    return .unavailable
                case .stale:
                    return .stale
                case .lengthChanged:
                    return .lengthChanged
                }
                cursor = chunk.upper + 1
            }
        }
        if written > publishedBytes {
            _ = await advanceProgress(request,
                                      fraction: Self.writtenFraction(baseline: baseline,
                                                                     written: written,
                                                                     contentLength: contentLength),
                                      notBelow: publishedFraction)
        }
        return .filled
    }

    /// 补写单个 4MB 分块：候选依次尝试，单个候选最多重试 `maxRetryCount` 次。
    /// 镜像间长度不一致只影响候选选择，全部候选均长度不一致才判定资源被替换。
    private func writeChunk(_ chunk: ByteRange,
                            request: AudioPrefetchRequest,
                            contentLength: Int64,
                            epoch: UInt64) async -> ChunkOutcome {
        let candidates = fetchCandidates(for: request.sourceURL)
        guard !candidates.isEmpty else { return .failed }
        var sawLengthMismatch = false
        var sawOtherFailure = false

        for candidate in candidates {
            var retries = 0
            while true {
                if Task.isCancelled { return .stale }
                do {
                    let response = try await fetch(url: candidate, range: chunk)
                    if response.statusCode == 200, retries < Self.maxRetryCount {
                        // 冷对象首个请求可能忽略 Range，同候选重试一次以获得 206
                        retries += 1
                        await backoff(retries)
                        continue
                    }
                    guard response.statusCode == 206,
                          let header = response.contentRange,
                          let parsed = AudioResourceHTTPPolicy.parseContentRange(header) else {
                        sawOtherFailure = true
                        break
                    }
                    guard parsed.contentLength == contentLength else {
                        sawLengthMismatch = true
                        break
                    }
                    guard parsed.range.lower <= chunk.lower,
                          parsed.range.upper >= chunk.upper else {
                        sawOtherFailure = true
                        break
                    }

                    let start = Int(chunk.lower - parsed.range.lower)
                    let count = Int(chunk.length)
                    guard start >= 0, count > 0, start + count <= response.data.count else {
                        sawOtherFailure = true
                        break
                    }
                    let payload = response.data.subdata(in: start..<(start + count))

                    do {
                        try await Task.detached(priority: Self.cachePriority) { [diskCache] in
                            try diskCache.writeRange(key: request.key,
                                                     contentLength: contentLength,
                                                     range: chunk,
                                                     data: payload,
                                                     expectedEpoch: epoch)
                        }.value
                        return .written
                    } catch AudioDiskCacheError.staleEpoch {
                        return .stale
                    } catch {
                        sawOtherFailure = true
                        break
                    }
                } catch {
                    if Task.isCancelled { return .stale }
                    if Self.isRetryableNetworkError(error), retries < Self.maxRetryCount {
                        retries += 1
                        await backoff(retries)
                        continue
                    }
                    sawOtherFailure = true
                    break
                }
            }
        }
        return sawLengthMismatch && !sawOtherFailure ? .lengthChanged : .failed
    }

    /// 清单已缓存字节等于资源总长减去本次全部缺口长度；进度占比据此在内存中推出，不必回读清单。
    private func baselineCachedBytes(for gaps: [ByteRange], contentLength: Int64) -> Int64 {
        var gapBytes: Int64 = 0
        for gap in gaps {
            let (sum, overflow) = gapBytes.addingReportingOverflow(gap.length)
            gapBytes = overflow ? contentLength : sum
        }
        return Swift.max(0, contentLength - Swift.min(gapBytes, contentLength))
    }

    /// 已缓存占比：内存游标加已写字节，夹紧到 0…1。
    private static func writtenFraction(baseline: Int64,
                                       written: Int64,
                                       contentLength: Int64) -> Double {
        guard contentLength > 0 else { return 0 }
        let total = Swift.min(baseline + written, contentLength)
        return Swift.min(Swift.max(Double(total) / Double(contentLength), 0), 1)
    }

    /// 指数退避：`1s → 2s` 逐次翻倍并叠加 0…250ms 抖动，避免多轨同时重连。
    private func backoff(_ attempt: Int) async {
        let multiplier = Int64(1) << Int64(Swift.max(0, attempt - 1))
        let base = Self.retryBackoff * multiplier
        let jitter = Duration.milliseconds(Int64.random(in: 0...250))
        try? await Task.sleep(for: base + jitter)
    }

    /// 只重试超时与连接类瞬时错误；纯离线模式、取消与 HTTP 语义错误一律不重试。
    private static func isRetryableNetworkError(_ error: Error) -> Bool {
        guard !APIClient.isPureOfflineMode else { return false }
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost:
            return true
        default:
            return false
        }
    }

    /// 无清单时首次探测：由首个 206 响应确定 contentLength，并落盘请求区间与响应区间的交集。
    /// 响应上界允许被服务端按 EOF 夹紧，只校验实际区间覆盖请求下界且长度非零。
    /// 冷对象可能忽略 Range 返回整曲 200（其响应体被传输层丢弃），对同一候选重发一次该区间；
    /// 仍为 200 时只采纳 `Content-Length` 作为长度，字节交由缺块补写经 206 路径取回。
    private func probe(_ request: AudioPrefetchRequest, epoch: UInt64) async -> ProbeOutcome {
        guard let first = ByteRange(lower: 0, upper: Self.probeBytes - 1) else { return .failed }
        let candidates = fetchCandidates(for: request.sourceURL)
        guard !candidates.isEmpty else { return .failed }
        // 冷对象已探到的整曲长度：任一候选给出 206 时以 206 为准。
        var lengthOnly: Int64?

        for candidate in candidates {
            guard !Task.isCancelled else { return .stale }
            guard let response = try? await fetch(url: candidate, range: first) else { continue }
            var usable = response
            if let total = Self.fullFileLength(response) {
                lengthOnly = lengthOnly ?? total
                guard let retried = try? await fetch(url: candidate, range: first),
                      retried.statusCode == 206 else {
                    if Task.isCancelled { return .stale }
                    continue
                }
                usable = retried
            }
            let outcome = await stageProbe(usable, request: request, epoch: epoch, first: first)
            if case .failed = outcome { continue }
            return outcome
        }

        guard !Task.isCancelled else { return .stale }
        if let lengthOnly { return .lengthOnly(contentLength: lengthOnly) }
        return .failed
    }

    /// 整曲 200 的长度：状态码 200、无「可解析的 Content-Range」且 `Content-Length` 为正时成立。
    private static func fullFileLength(_ response: AudioHTTPResponse) -> Int64? {
        guard response.statusCode == 200 else { return nil }
        if let header = response.contentRange,
           AudioResourceHTTPPolicy.parseContentRange(header) != nil {
            return nil
        }
        guard let length = response.contentLength, length > 0 else { return nil }
        return length
    }

    /// 消费一次探测响应：校验 206 与 `Content-Range` 后落盘请求区间与响应区间的交集。
    private func stageProbe(_ response: AudioHTTPResponse,
                            request: AudioPrefetchRequest,
                            epoch: UInt64,
                            first: ByteRange) async -> ProbeOutcome {
        guard response.statusCode == 206,
              let header = response.contentRange,
              let parsed = AudioResourceHTTPPolicy.parseContentRange(header),
              parsed.contentLength > 0,
              let full = ByteRange(lower: 0, upper: parsed.contentLength - 1),
              parsed.range.lower <= first.lower else {
            return .failed
        }
        // 夹紧后的响应可能短于请求：payload 长度、落盘区间与剩余缺口一律按实际交集计算。
        let lower = Swift.max(parsed.range.lower, first.lower)
        let upper = Swift.min(parsed.range.upper, first.upper)
        guard lower <= upper, let written = ByteRange(lower: lower, upper: upper) else { return .failed }

        let start = Int(lower - parsed.range.lower)
        let count = Int(written.length)
        guard start >= 0, count > 0, start + count <= response.data.count else { return .failed }
        let payload = response.data.subdata(in: start..<(start + count))
        do {
            try await Task.detached(priority: Self.cachePriority) { [diskCache] in
                try diskCache.writeRange(key: request.key,
                                         contentLength: parsed.contentLength,
                                         range: written,
                                         data: payload,
                                         expectedEpoch: epoch)
            }.value
        } catch AudioDiskCacheError.staleEpoch {
            return .stale
        } catch {
            return .failed
        }
        return .written(contentLength: parsed.contentLength,
                        remaining: RangeSet([written]).gaps(within: full))
    }

    // MARK: - 协作组件

    /// 先按主站端点白名单校验源 host，再按解析器返回的优先级保序去重，避免外源被重写到主站镜像。
    internal func fetchCandidates(for sourceURL: URL) -> [URL] {
        let allowedHosts = Set(EndpointID.allEndpoints.compactMap { $0.host?.lowercased() })
        guard let sourceHost = sourceURL.host?.lowercased(),
              allowedHosts.contains(sourceHost) else {
            return []
        }
        var ordered: [URL] = []
        var seen = Set<String>()
        for url in resolver.candidates(for: sourceURL) {
            guard let host = url.host?.lowercased(), allowedHosts.contains(host) else { continue }
            if seen.insert(url.absoluteString).inserted {
                ordered.append(url)
            }
        }
        return ordered
    }

    /// 拉取单个 Range 分块；独立创建 `AudioBoundedHTTPTransfer` 以应用 6 MB 上限（`AudioCacheHTTPClient` 固定为 2 MB）。
    private func fetch(url: URL, range: ByteRange) async throws -> AudioHTTPResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("bytes=\(range.lower)-\(range.upper)", forHTTPHeaderField: "Range")
        AudioCacheHTTPHeaders.apply(to: &request)
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        let transfer = AudioBoundedHTTPTransfer(maximumBytes: Self.maxChunkResponseBytes)
        let session = httpClient.session
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                transfer.start(session: session, request: request, continuation: continuation)
            }
        }, onCancel: {
            transfer.cancel()
        })
    }

    /// 在后台执行器读取写入代次。
    private func currentWriteEpoch() async -> UInt64 {
        await Task.detached(priority: Self.cachePriority) { [diskCache] in
            diskCache.currentWriteEpoch()
        }.value
    }

    /// 在后台执行器读取清单；读取失败按无清单处理，由探测重新确定长度。
    private func fetchManifest(for key: AudioCacheKey) async throws -> AudioCacheManifest? {
        try await Task.detached(priority: Self.cachePriority) { [diskCache] in
            try diskCache.manifest(for: key)
        }.value
    }

    /// 整表落库，只改写本次音轨的进度：已有库内条目保留原进度，尚未落库的同批音轨记为未完成（0）而非已完成。
    private func recordMetadata(_ request: AudioPrefetchRequest, progress: Double?) async {
        let workID = request.workID
        let sourceID = request.sourceID
        let title = request.title
        let circleName = request.circleName
        let coverURLString = request.coverURLString
        let updatedHash = request.key.hash
        let tracks = request.tracks
        await MainActor.run { [metadataStore] in
            let existing = metadataStore.snapshot(for: workID)?.tracks ?? [:]
            let merged = tracks.map { track -> CachedTrackMetadata in
                if track.hash == updatedHash { return track.withProgress(progress) }
                if let stored = existing[track.hash] { return track.withProgress(stored.progress) }
                return track.withProgress(track.progress ?? 0)
            }
            metadataStore.recordTracks(workID: workID,
                                       sourceID: sourceID,
                                       title: title,
                                       circleName: circleName,
                                       coverURLString: coverURLString,
                                       tracks: merged)
        }
    }

    /// 按清单折算本次音轨进度：完整返回 nil，清单或长度缺失返回 0，其余为已缓存占比。
    private func cachedProgress(for key: AudioCacheKey, contentLength: Int64) async -> Double? {
        guard contentLength > 0 else { return 0 }
        let manifest = (try? await fetchManifest(for: key)).flatMap { $0 }
        guard let manifest else { return 0 }
        return manifest.isFullyCached ? nil : Self.progressFraction(manifest)
    }

    /// 已缓存字节占比，夹紧到 0…1；长度无效时按 0 计。
    private static func progressFraction(_ manifest: AudioCacheManifest) -> Double {
        guard manifest.contentLength > 0 else { return 0 }
        let fraction = Double(manifest.cachedBytes) / Double(manifest.contentLength)
        return Swift.min(Swift.max(fraction, 0), 1)
    }

    /// 单轨部分状态出口：落库部分进度、闭合进度、释放并发槽与运行时保护。
    private func partialExit(_ request: AudioPrefetchRequest) async -> PrefetchOutcome {
        await recordPartialMetadata(request)
        await finishProgress(request, complete: false)
        await release(request, limiterSlot: true)
        return .partial
    }

    /// 无长度可依时的部分进度：清单完整记 nil、清单存在按占比、无清单记 0，与 `cachedProgress` 同判据。
    private func recordPartialMetadata(_ request: AudioPrefetchRequest) async {
        let manifest = (try? await fetchManifest(for: request.key)).flatMap { $0 }
        guard let manifest else {
            await recordMetadata(request, progress: 0)
            return
        }
        await recordMetadata(request, progress: manifest.isFullyCached ? nil : Self.progressFraction(manifest))
    }

    /// 单轨进度出口：与 `begin` 成对；完整置 1 并计入就绪，未完整只保留已发布进度。
    private func finishProgress(_ request: AudioPrefetchRequest, complete: Bool) async {
        await AudioCacheProgressStore.shared.finish(key: request.key,
                                                    workID: request.workID,
                                                    complete: complete)
    }

    /// 发布一次在途进度：占比由调用方的内存游标给出，不回读清单；夹住不低于 `notBelow` 以免回退。
    private func advanceProgress(_ request: AudioPrefetchRequest,
                                 fraction: Double,
                                 notBelow: Double) async -> Double {
        let value = Swift.max(fraction, notBelow)
        await AudioCacheProgressStore.shared.advance(key: request.key, fraction: value)
        return value
    }

    /// 释放一次运行时保护引用（与 `markProtected` 成对），并按需归还并发槽位。
    private func release(_ request: AudioPrefetchRequest, limiterSlot: Bool) async {
        await MainActor.run { [maintenance] in maintenance.unmarkProtected(request.key) }
        if limiterSlot { await limiter.release() }
    }
}

// MARK: - 内部状态

/// 显式并发上限：等待者按 FIFO 唤醒；`acquire` 被取消时归还排队令牌，避免永久挂起。
private actor AudioPrefetchLimiter {
    private let limit: Int
    private var active = 0
    private var waiters: [UInt64: CheckedContinuation<Bool, Never>] = [:]
    private var nextToken: UInt64 = 0

    init(limit: Int) {
        self.limit = limit
    }

    /// 取得一个槽位；返回 false 表示等待期间任务已取消。
    func acquire() async -> Bool {
        if active < limit {
            active += 1
            return true
        }
        if Task.isCancelled { return false }
        let token = await register()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                // 已注册的等待者由 cancel(token:) 唤醒；未持有的令牌不可能存在于表中。
                waiters[token] = continuation
            }
        } onCancel: {
            Task { await self.cancel(token: token) }
        }
    }

    func release() {
        if waiters.isEmpty {
            active = Swift.max(0, active - 1)
            return
        }
        let token = waiters.keys.min() ?? 0
        if let continuation = waiters.removeValue(forKey: token) { continuation.resume(returning: true) }
    }

    /// 唤醒指定等待者并令其放弃槽位；槽位未增减，无需补偿。
    func cancel(token: UInt64) {
        guard let continuation = waiters.removeValue(forKey: token) else { return }
        continuation.resume(returning: false)
    }

    private func register() -> UInt64 {
        nextToken &+= 1
        return nextToken
    }
}

/// 单块补写终态。
private enum ChunkOutcome {
    case written
    case failed
    case stale
    case lengthChanged
}

/// 缺口补写终态：区分「补满」「该轨取不到数据」「缓存已清空」与「资源已被替换」。
private enum GapFillResult: Equatable {
    case filled
    /// 任务被取消，不得据此判定作品级失败。
    case interrupted
    /// 区间不可服务或传输失败（含 URLSession 级取消）：仅该轨为部分状态。
    case unavailable
    /// 任务取消或代次失效：前者由 `finish` 覆盖为取消终态，后者中止整批。
    case stale
    /// 远端长度已变：陈旧清单该被丢弃，其余音轨仍可继续。
    case lengthChanged
}

/// 无清单时首次探测的终态。
private enum ProbeOutcome {
    /// 首块已落盘，`remaining` 为仍缺的区间。
    case written(contentLength: Int64, remaining: [ByteRange])
    /// 冷对象只返回整曲 200：长度已确定但无可用字节，整段缺口交由缺块补写按 Range 取回。
    case lengthOnly(contentLength: Int64)
    /// 代次失效：安全退出。
    case stale
    case failed
}

extension PrefetchOutcome {
    /// 批量聚合排序：workAborted > partial > cancelled > completed > upToDate。
    var severity: Int {
        switch self {
        case .workAborted: return 4
        case .partial: return 3
        case .cancelled: return 2
        case .completed: return 1
        case .upToDate: return 0
        }
    }
}
