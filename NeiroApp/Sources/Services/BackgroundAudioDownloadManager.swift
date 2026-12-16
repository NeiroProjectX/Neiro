import Foundation
import UIKit

// MARK: - 后台离线下载传输策略

enum BackgroundDownloadFallbackReason: Equatable, Sendable {
    case pureOffline
    case socks5Proxy
    case authenticatedProxy
    case partialRangeResume
}

enum BackgroundDownloadTransportDecision: Equatable, Sendable {
    /// 可交由系统 `nsurlsessiond` 在锁屏与退后台后持续下载整轨。
    case backgroundSession
    /// 走进程内分块预取（SOCKS5/需鉴权代理无法由 `nsurlsessiond` 稳定透传，或已有部分分片需断点补块）。
    case inProcessPrefetch(BackgroundDownloadFallbackReason)
}

enum BackgroundDownloadTransportPolicy {
    /// 按当前离线态、代理形态与磁盘既有清单判定是否交给系统后台会话。
    static func resolve(
        isPureOffline: Bool,
        proxy: AppProxySettings,
        existingManifest: AudioCacheManifest?
    ) -> BackgroundDownloadTransportDecision {
        if isPureOffline {
            return .inProcessPrefetch(.pureOffline)
        }
        switch proxy.mode {
        case .socks5:
            return .inProcessPrefetch(.socks5Proxy)
        case .http:
            if proxy.username != nil || proxy.password != nil {
                return .inProcessPrefetch(.authenticatedProxy)
            }
        case .direct:
            break
        }
        if let existingManifest, !existingManifest.isFullyCached, existingManifest.cachedBytes > 0 {
            return .inProcessPrefetch(.partialRangeResume)
        }
        return .backgroundSession
    }
}

// MARK: - 持久化下载队列模型

struct BackgroundAudioDownloadJob: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        case queued
        case downloading
    }

    let key: AudioCacheKey
    let sourceURL: URL
    let candidateURLs: [URL]
    var candidateIndex: Int
    let workID: Int
    let sourceID: String
    let title: String
    let circleName: String
    let coverURLString: String
    let tracks: [CachedTrackMetadata]
    let pinRetained: Bool
    let expectedEpoch: UInt64
    var state: State
    var taskIdentifier: Int?
    var bytesDownloaded: Int64
    var totalBytes: Int64

    var currentCandidateURL: URL? {
        guard candidateURLs.indices.contains(candidateIndex) else { return nil }
        return candidateURLs[candidateIndex]
    }
}

/// 后台下载队列的原子 JSON 持久化存储。
final class BackgroundAudioDownloadQueueStore: @unchecked Sendable {
    let fileURL: URL
    private let fileManager: FileManager
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(fileURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        self.fileURL = fileURL ?? Self.defaultFileURL(fileManager: fileManager)
        encoder.outputFormatting = [.sortedKeys]
    }

    private static func defaultFileURL(fileManager: FileManager) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base.appendingPathComponent("NeiroCachedWorks", isDirectory: true)
            .appendingPathComponent("download_queue_v1.json")
    }

    func load() -> [BackgroundAudioDownloadJob] {
        lock.withLock {
            guard fileManager.fileExists(atPath: fileURL.path),
                  let data = try? Data(contentsOf: fileURL),
                  let jobs = try? decoder.decode([BackgroundAudioDownloadJob].self, from: data) else {
                return []
            }
            return jobs
        }
    }

    func save(_ jobs: [BackgroundAudioDownloadJob]) {
        lock.withLock {
            do {
                try fileManager.createDirectory(
                    at: fileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let data = try encoder.encode(jobs)
                try data.write(to: fileURL, options: .atomic)
            } catch {
                // 队列快照写入失败不中断当前内存中的下载调度。
            }
        }
    }
}

// MARK: - 后台下载管理器

/// 基于 `URLSessionConfiguration.background` 的真后台离线下载管理器：
/// 支持 2 并发滑动窗口调度、跨 302 重定向头保留、多镜像失败轮换与零拷贝落盘提交。
final class BackgroundAudioDownloadManager: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let sessionIdentifier = "com.neiro.audio.bg-download"
    static let maxConcurrentDownloads = 2
    private static let progressMinStepInterval: TimeInterval = 0.45

    private let diskCache: AudioDiskCache
    private let maintenance: AudioCacheMaintenance
    private let metadataStore: CachedWorkMetadataStore
    private let progressStore: AudioCacheProgressStore
    private let queueStore: BackgroundAudioDownloadQueueStore
    private let resolver: AudioStreamEndpointResolver
    private let fileManager: FileManager
    private let stagingDirectory: URL
    private let isPureOffline: @Sendable () -> Bool
    private let proxyProvider: @Sendable () throws -> AppProxySettings
    private let sessionFactory: (@Sendable (URLSessionConfiguration, URLSessionDownloadDelegate) -> URLSession)?

    private struct CompletionBox: @unchecked Sendable {
        let call: () -> Void
    }

    private let lock = NSLock()
    private var jobs: [BackgroundAudioDownloadJob] = []
    private var lastProgressPublishAt: [AudioCacheKey: TimeInterval] = [:]
    private var waiters: [AudioCacheKey: [CheckedContinuation<PrefetchOutcome, Never>]] = [:]
    private var backgroundSession: URLSession?
    private var sessionProxySnapshot: AppProxySettings?
    private var systemCompletionHandlers: [CompletionBox] = []

    init(
        diskCache: AudioDiskCache,
        maintenance: AudioCacheMaintenance,
        metadataStore: CachedWorkMetadataStore,
        progressStore: AudioCacheProgressStore,
        queueStore: BackgroundAudioDownloadQueueStore = BackgroundAudioDownloadQueueStore(),
        resolver: AudioStreamEndpointResolver = .default,
        fileManager: FileManager = .default,
        stagingDirectory: URL? = nil,
        isPureOffline: @escaping @Sendable () -> Bool = { APIClient.isPureOfflineMode },
        proxyProvider: @escaping @Sendable () throws -> AppProxySettings = { try AppProxySettings.read() },
        sessionFactory: (@Sendable (URLSessionConfiguration, URLSessionDownloadDelegate) -> URLSession)? = nil
    ) {
        self.diskCache = diskCache
        self.maintenance = maintenance
        self.metadataStore = metadataStore
        self.progressStore = progressStore
        self.queueStore = queueStore
        self.resolver = resolver
        self.fileManager = fileManager
        self.stagingDirectory = stagingDirectory ?? diskCache.rootURL.appendingPathComponent("bg-staging", isDirectory: true)
        self.isPureOffline = isPureOffline
        self.proxyProvider = proxyProvider
        self.sessionFactory = sessionFactory
        super.init()
        try? fileManager.createDirectory(at: self.stagingDirectory, withIntermediateDirectories: true)
        self.jobs = queueStore.load()
    }

    // MARK: - 生命周期与冷启动恢复

    /// 冷启动恢复持久化队列进度到 UI，并重新接入既有或遗留的后台下载任务。
    func restoreOnLaunch() {
        let restoredJobs = lock.withLock { jobs }
        if !restoredJobs.isEmpty {
            var restoredFractions: [String: Double] = [:]
            var inFlightByWork: [Int: Set<String>] = [:]
            for job in restoredJobs {
                let identifier = job.key.stableIdentifier
                inFlightByWork[job.workID, default: []].insert(identifier)
                if job.totalBytes > 0 {
                    restoredFractions[identifier] = Double(job.bytesDownloaded) / Double(job.totalBytes)
                }
            }
            let snapshotFractions = restoredFractions
            let snapshotInFlight = inFlightByWork
            Task { @MainActor [progressStore] in
                progressStore.restoreActive(fractions: snapshotFractions, inFlightByWork: snapshotInFlight)
            }
        }
        guard !restoredJobs.isEmpty else { return }
        _ = activeSessionIfNeeded()
        reconcileSystemTasksAndSchedule()
    }

    /// 接入 `UIApplicationDelegate.application(_:handleEventsForBackgroundURLSession:completionHandler:)`。
    func handleBackgroundEvents(completionHandler: @escaping () -> Void) {
        let box = CompletionBox(call: completionHandler)
        lock.withLock {
            systemCompletionHandlers.append(box)
        }
        _ = activeSessionIfNeeded()
        reconcileSystemTasksAndSchedule()
    }

    // MARK: - 入队、等待与取消

    /// 过滤出适合走真后台会话的请求并入队等待全部完成；不适用者交回调用方走进程内分块预取。
    func splitRequests(_ requests: [AudioPrefetchRequest]) -> (background: [AudioPrefetchRequest], inProcess: [AudioPrefetchRequest]) {
        let offline = isPureOffline()
        let proxy = (try? proxyProvider()) ?? AppProxySettings(mode: .direct, host: "", port: 0, username: nil, password: nil)

        var background: [AudioPrefetchRequest] = []
        var inProcess: [AudioPrefetchRequest] = []
        for request in requests {
            let manifest = try? diskCache.manifest(for: request.key)
            if let manifest, manifest.isFullyCached {
                inProcess.append(request)
                continue
            }
            switch BackgroundDownloadTransportPolicy.resolve(
                isPureOffline: offline,
                proxy: proxy,
                existingManifest: manifest
            ) {
            case .backgroundSession:
                background.append(request)
            case .inProcessPrefetch:
                inProcess.append(request)
            }
        }
        return (background, inProcess)
    }

    /// 将后台合规音轨加入持久化滑动窗口队列，并挂起等待该批完结或取消。
    func enqueueAndAwait(requests: [AudioPrefetchRequest], workID: Int) async -> PrefetchOutcome {
        guard !requests.isEmpty else { return .upToDate }
        let epoch = diskCache.currentWriteEpoch()

        let outcomes = await withTaskGroup(of: PrefetchOutcome.self) { group in
            for request in requests where request.workID == workID {
                group.addTask {
                    await self.enqueueSingleAndAwait(request, expectedEpoch: epoch)
                }
            }
            var worst = PrefetchOutcome.upToDate
            for await outcome in group {
                if outcome.severity > worst.severity {
                    worst = outcome
                }
            }
            return worst
        }
        return outcomes
    }

    private func enqueueSingleAndAwait(_ request: AudioPrefetchRequest, expectedEpoch: UInt64) async -> PrefetchOutcome {
        if let manifest = try? diskCache.manifest(for: request.key), manifest.isFullyCached {
            if request.pinRetained {
                try? diskCache.setUserRetained(request.key, retained: true)
            }
            await publishFinish(key: request.key, workID: request.workID, complete: true)
            return .upToDate
        }

        let candidates = resolver.candidates(for: request.sourceURL)
        guard !candidates.isEmpty else { return .workAborted }
        let isLowDisk = diskCache.availableDiskBytes() == nil || diskCache.isLowDiskMode
        guard !isLowDisk else { return .workAborted }

        await MainActor.run {
            let existing = metadataStore.snapshot(for: request.workID)?.tracks ?? [:]
            let merged = request.tracks.map { track -> CachedTrackMetadata in
                if let stored = existing[track.hash] { return track.withProgress(stored.progress) }
                return track.withProgress(track.progress ?? 0)
            }
            metadataStore.recordTracks(
                workID: request.workID,
                sourceID: request.sourceID,
                title: request.title,
                circleName: request.circleName,
                coverURLString: request.coverURLString,
                tracks: merged
            )
            progressStore.begin(key: request.key, workID: request.workID, initialFraction: nil)
        }
        if request.pinRetained {
            try? diskCache.setUserRetained(request.key, retained: true)
        }

        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                waiters[request.key, default: []].append(continuation)
                if !jobs.contains(where: { $0.key == request.key }) {
                    let job = BackgroundAudioDownloadJob(
                        key: request.key,
                        sourceURL: request.sourceURL,
                        candidateURLs: candidates,
                        candidateIndex: 0,
                        workID: request.workID,
                        sourceID: request.sourceID,
                        title: request.title,
                        circleName: request.circleName,
                        coverURLString: request.coverURLString,
                        tracks: request.tracks,
                        pinRetained: request.pinRetained,
                        expectedEpoch: expectedEpoch,
                        state: .queued,
                        taskIdentifier: nil,
                        bytesDownloaded: 0,
                        totalBytes: 0
                    )
                    jobs.append(job)
                    queueStore.save(jobs)
                }
                lock.unlock()
                scheduleNextTasks()
            }
        } onCancel: {
            // 注意：只有调用方主动调用 `cancel(workID:)` 才终止后台传输；页面离页造成的 Task 取消仅解除等待，后台继续下载。
        }
        return outcome
    }

    /// 显式取消指定作品的全部后台队列及系统下载任务。
    func cancel(workID: Int) async {
        var taskIDsToCancel: [Int] = []
        var removedWaiters: [CheckedContinuation<PrefetchOutcome, Never>] = []
        var removedKeys: [AudioCacheKey] = []

        lock.lock()
        let matching = jobs.filter { $0.workID == workID }
        jobs.removeAll { $0.workID == workID }
        for job in matching {
            removedKeys.append(job.key)
            if let taskID = job.taskIdentifier {
                taskIDsToCancel.append(taskID)
            }
            if let pending = waiters.removeValue(forKey: job.key) {
                removedWaiters.append(contentsOf: pending)
            }
            lastProgressPublishAt.removeValue(forKey: job.key)
        }
        queueStore.save(jobs)
        let session = backgroundSession
        lock.unlock()

        for continuation in removedWaiters {
            continuation.resume(returning: .cancelled)
        }
        if let session, !taskIDsToCancel.isEmpty {
            let idSet = Set(taskIDsToCancel)
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                session.getAllTasks { tasks in
                    for task in tasks where idSet.contains(task.taskIdentifier) {
                        task.cancel()
                    }
                    done.resume()
                }
            }
        }
        await MainActor.run { [progressStore] in
            progressStore.cleanupUnfinished(keys: removedKeys, workID: workID)
        }
        scheduleNextTasks()
    }

    // MARK: - 滑动窗口调度与会话管理

    private func activeSessionIfNeeded() -> URLSession? {
        let offline = isPureOffline()
        if offline { return nil }
        let proxy = (try? proxyProvider()) ?? AppProxySettings(mode: .direct, host: "", port: 0, username: nil, password: nil)

        return lock.withLock {
            if let existing = backgroundSession, sessionProxySnapshot == proxy {
                return existing
            }
            let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
            config.sessionSendsLaunchEvents = true
            config.isDiscretionary = false
            config.httpMaximumConnectionsPerHost = Self.maxConcurrentDownloads
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 3600
            // 显式注入会话级固定头，保证 App 挂起后由 nsurlsessiond 跟进 302 CDN 重定向时仍保留 Referer/UA。
            config.httpAdditionalHeaders = [
                "User-Agent": AudioCacheHTTPHeaders.userAgent,
                "Referer": AudioCacheHTTPHeaders.referer,
                "Accept": "*/*"
            ]
            if proxy.mode == .http, proxy.username == nil, proxy.password == nil {
                try? proxy.apply(to: config)
            }
            let session: URLSession
            if let sessionFactory {
                session = sessionFactory(config, self)
            } else {
                session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            }
            backgroundSession = session
            sessionProxySnapshot = proxy
            return session
        }
    }

    private func reconcileSystemTasksAndSchedule() {
        guard let session = activeSessionIfNeeded() else { return }
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            let liveIDs = Set(tasks.filter { $0.state == .running || $0.state == .suspended }.map(\.taskIdentifier))
            self.lock.lock()
            var changed = false
            for idx in self.jobs.indices where self.jobs[idx].state == .downloading {
                if let tid = self.jobs[idx].taskIdentifier, !liveIDs.contains(tid) {
                    self.jobs[idx].state = .queued
                    self.jobs[idx].taskIdentifier = nil
                    changed = true
                }
            }
            if changed { self.queueStore.save(self.jobs) }
            self.lock.unlock()
            self.scheduleNextTasks()
        }
    }

    private func scheduleNextTasks() {
        guard let session = activeSessionIfNeeded() else { return }
        lock.lock()
        let activeCount = jobs.filter { $0.state == .downloading }.count
        var slotsAvailable = max(0, Self.maxConcurrentDownloads - activeCount)
        var tasksToResume: [URLSessionDownloadTask] = []

        if slotsAvailable > 0 {
            for idx in jobs.indices where jobs[idx].state == .queued && slotsAvailable > 0 {
                guard let targetURL = jobs[idx].currentCandidateURL else { continue }
                var request = URLRequest(url: targetURL)
                request.httpMethod = "GET"
                AudioCacheHTTPHeaders.apply(to: &request)
                request.setValue("*/*", forHTTPHeaderField: "Accept")
                let task = session.downloadTask(with: request)
                task.taskDescription = jobs[idx].key.stableIdentifier
                jobs[idx].state = .downloading
                jobs[idx].taskIdentifier = task.taskIdentifier
                tasksToResume.append(task)
                slotsAvailable -= 1
            }
            queueStore.save(jobs)
        }
        lock.unlock()

        for task in tasksToResume {
            task.resume()
        }
    }

    // MARK: - URLSessionDownloadDelegate

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        var targetKey: AudioCacheKey?

        lock.lock()
        if let idx = jobs.firstIndex(where: { $0.taskIdentifier == downloadTask.taskIdentifier }) {
            jobs[idx].bytesDownloaded = totalBytesWritten
            jobs[idx].totalBytes = totalBytesExpectedToWrite
            let key = jobs[idx].key
            let last = lastProgressPublishAt[key] ?? 0
            if now - last >= Self.progressMinStepInterval || totalBytesWritten >= totalBytesExpectedToWrite {
                lastProgressPublishAt[key] = now
                targetKey = key
            }
        }
        lock.unlock()

        if let targetKey {
            let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            Task { @MainActor [progressStore] in
                progressStore.advance(key: targetKey, fraction: fraction)
            }
        }
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // iOS 会在本方法返回后立即移除临时 location，必须在此同步将文件搬入安全暂存区。
        let stagedURL = stagingDirectory.appendingPathComponent("\(UUID().uuidString).audio")
        do {
            try fileManager.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: stagedURL.path) {
                try fileManager.removeItem(at: stagedURL)
            }
            try fileManager.moveItem(at: location, to: stagedURL)
        } catch {
            try? fileManager.removeItem(at: stagedURL)
            handleTaskFailure(taskIdentifier: downloadTask.taskIdentifier, shouldRotateMirror: true)
            return
        }

        if let http = downloadTask.response as? HTTPURLResponse {
            let finalURL = http.url ?? downloadTask.originalRequest?.url
            let isBadStatus = !(200...299).contains(http.statusCode)
            let isHLS = finalURL.map { AudioResourceHTTPPolicy.isHLS(contentType: http.mimeType, url: $0) } ?? false
            if isBadStatus || isHLS {
                try? fileManager.removeItem(at: stagedURL)
                let shouldRotate = AudioResourceHTTPPolicy.shouldFallback(statusCode: http.statusCode)
                handleTaskFailure(taskIdentifier: downloadTask.taskIdentifier, shouldRotateMirror: shouldRotate)
                return
            }
        }

        guard let job = popCompletedJob(for: downloadTask.taskIdentifier) else {
            try? fileManager.removeItem(at: stagedURL)
            return
        }

        let expectedLength = (downloadTask.response as? HTTPURLResponse).flatMap { http -> Int64? in
            let len = http.expectedContentLength
            return len > 0 ? len : nil
        }

        do {
            try diskCache.commitDownloadedFile(
                key: job.key,
                sourceFileURL: stagedURL,
                contentLength: expectedLength,
                expectedEpoch: job.expectedEpoch,
                isUserRetained: job.pinRetained
            )
            Task { @MainActor [metadataStore, maintenance, progressStore] in
                let existing = metadataStore.snapshot(for: job.workID)?.tracks ?? [:]
                let updatedTracks = job.tracks.map { track -> CachedTrackMetadata in
                    if track.hash == job.key.hash {
                        return track.withProgress(nil)
                    }
                    if let stored = existing[track.hash] {
                        return track.withProgress(stored.progress)
                    }
                    return track.withProgress(track.progress ?? 0)
                }
                metadataStore.recordTracks(
                    workID: job.workID,
                    sourceID: job.sourceID,
                    title: job.title,
                    circleName: job.circleName,
                    coverURLString: job.coverURLString,
                    tracks: updatedTracks
                )
                maintenance.trigger(.cacheWrite)
                progressStore.finish(key: job.key, workID: job.workID, complete: true)
            }
            resumeWaiters(for: job.key, outcome: .completed)
        } catch let error as AudioDiskCacheError where error == .staleEpoch || error == .lowDiskDegraded || error == .availabilityUnknown {
            try? fileManager.removeItem(at: stagedURL)
            Task { @MainActor [progressStore] in
                progressStore.finish(key: job.key, workID: job.workID, complete: false)
            }
            resumeWaiters(for: job.key, outcome: .workAborted)
        } catch {
            try? fileManager.removeItem(at: stagedURL)
            Task { @MainActor [progressStore] in
                progressStore.finish(key: job.key, workID: job.workID, complete: false)
            }
            resumeWaiters(for: job.key, outcome: .partial)
        }
        scheduleNextTasks()
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let error else { return }
        if AudioResourceHTTPPolicy.isCancellation(error) {
            return
        }
        let statusCode = (task.response as? HTTPURLResponse)?.statusCode
        let shouldRotate = AudioResourceHTTPPolicy.shouldFallback(statusCode: statusCode)
        handleTaskFailure(taskIdentifier: task.taskIdentifier, shouldRotateMirror: shouldRotate)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let handlers = lock.withLock { () -> [CompletionBox] in
            let captured = systemCompletionHandlers
            systemCompletionHandlers.removeAll()
            return captured
        }
        guard !handlers.isEmpty else { return }
        DispatchQueue.main.async {
            for handler in handlers {
                handler.call()
            }
        }
    }

    // MARK: - 镜像轮换与收尾辅助

    private func popCompletedJob(for taskIdentifier: Int) -> BackgroundAudioDownloadJob? {
        lock.withLock {
            guard let idx = jobs.firstIndex(where: { $0.taskIdentifier == taskIdentifier }) else {
                return nil
            }
            let job = jobs.remove(at: idx)
            lastProgressPublishAt.removeValue(forKey: job.key)
            queueStore.save(jobs)
            return job
        }
    }

    private func handleTaskFailure(taskIdentifier: Int, shouldRotateMirror: Bool) {
        var failedJob: BackgroundAudioDownloadJob?
        lock.withLock {
            guard let idx = jobs.firstIndex(where: { $0.taskIdentifier == taskIdentifier }) else { return }
            if shouldRotateMirror, jobs[idx].candidateIndex + 1 < jobs[idx].candidateURLs.count {
                // 切换镜像时舍弃旧镜像/旧 CDN 的续传上下文，重新排入下一候选端点。
                jobs[idx].candidateIndex += 1
                jobs[idx].state = .queued
                jobs[idx].taskIdentifier = nil
                jobs[idx].bytesDownloaded = 0
                jobs[idx].totalBytes = 0
                queueStore.save(jobs)
            } else {
                let job = jobs.remove(at: idx)
                lastProgressPublishAt.removeValue(forKey: job.key)
                queueStore.save(jobs)
                failedJob = job
            }
        }
        if let failedJob {
            Task { @MainActor [progressStore] in
                progressStore.finish(key: failedJob.key, workID: failedJob.workID, complete: false)
            }
            resumeWaiters(for: failedJob.key, outcome: .partial)
        }
        scheduleNextTasks()
    }

    private func resumeWaiters(for key: AudioCacheKey, outcome: PrefetchOutcome) {
        let continuations = lock.withLock { waiters.removeValue(forKey: key) ?? [] }
        for continuation in continuations {
            continuation.resume(returning: outcome)
        }
    }

    private func publishFinish(key: AudioCacheKey, workID: Int, complete: Bool) async {
        await MainActor.run { [progressStore] in
            progressStore.finish(key: key, workID: workID, complete: complete)
        }
    }
}

// MARK: - 无头全局缓存运行时（脱离 SwiftUI 生命周期存活）

/// 在 AppDelegate 后台唤醒期无需等 WindowGroup 构建即可承载磁盘缓存与后台下载回调。
@MainActor
final class AppAudioCacheRuntime {
    static let shared = AppAudioCacheRuntime()

    let routingPolicy: EndpointRoutingPolicy
    let stack: AudioCacheStack
    let backgroundDownloadManager: BackgroundAudioDownloadManager
    let prefetchCoordinator: AudioPrefetchCoordinator

    private init() {
        let routingPolicy = EndpointRoutingPolicy()
        self.routingPolicy = routingPolicy
        let diskCache = AudioDiskCache()
        let settings = AudioCacheSettings()
        let stack = AudioCacheStack(
            candidateProvider: { routingPolicy.resolveCandidates(for: .mediaRead) },
            diskCache: diskCache,
            settings: settings
        )
        self.stack = stack
        let bgManager = BackgroundAudioDownloadManager(
            diskCache: stack.diskCache,
            maintenance: stack.maintenance,
            metadataStore: .shared,
            progressStore: .shared,
            resolver: stack.resolver
        )
        self.backgroundDownloadManager = bgManager
        self.prefetchCoordinator = AudioPrefetchCoordinator(
            diskCache: stack.diskCache,
            maintenance: stack.maintenance,
            metadataStore: .shared,
            httpClient: AudioPrefetchCoordinator.makeHTTPClient(),
            resolver: stack.resolver,
            ownsSession: true,
            backgroundDownloadManager: bgManager
        )
        bgManager.restoreOnLaunch()
    }
}
