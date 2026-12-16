import Foundation

/// 商品资料按完整 RJ 批量获取；只丰富展示字段，不接管外源作品或播放身份。
/// 对外全局共享并发闸门、最小请求间隔与 429/503 冷却熔断，防止翻页与切站触发 DLsite 限流。
actor ExternalDLsiteMetadataClient {
    struct RateLimitPolicy: Sendable {
        let maximumConcurrentRequests: Int
        let minimumRequestIntervalNanoseconds: UInt64
        let failureCooldownSeconds: Int
        let enablesSupplementalFieldFallback: Bool
        let incompleteCacheTTLSeconds: TimeInterval

        init(
            maximumConcurrentRequests: Int,
            minimumRequestIntervalNanoseconds: UInt64,
            failureCooldownSeconds: Int,
            enablesSupplementalFieldFallback: Bool = false,
            incompleteCacheTTLSeconds: TimeInterval = 14 * 86_400
        ) {
            self.maximumConcurrentRequests = maximumConcurrentRequests
            self.minimumRequestIntervalNanoseconds = minimumRequestIntervalNanoseconds
            self.failureCooldownSeconds = failureCooldownSeconds
            self.enablesSupplementalFieldFallback = enablesSupplementalFieldFallback
            self.incompleteCacheTTLSeconds = incompleteCacheTTLSeconds
        }

        static let production = RateLimitPolicy(
            maximumConcurrentRequests: 2,
            minimumRequestIntervalNanoseconds: 300_000_000,
            failureCooldownSeconds: 30,
            enablesSupplementalFieldFallback: true,
            incompleteCacheTTLSeconds: 180
        )

        static let isolatedTest = RateLimitPolicy(
            maximumConcurrentRequests: 6,
            minimumRequestIntervalNanoseconds: 0,
            failureCooldownSeconds: 0,
            enablesSupplementalFieldFallback: false,
            incompleteCacheTTLSeconds: 14 * 86_400
        )
    }

    static let shared = ExternalDLsiteMetadataClient(
        session: ExternalSourceRequestFactory.makeSession(),
        policy: .production,
        diskCacheURL: defaultDiskCacheURL()
    )

    private static let cacheCapacity = 4096
    private static let ajaxCacheTTLSeconds: TimeInterval = 12 * 3600
    private static let richCacheTTLSeconds: TimeInterval = 14 * 86_400
    private let session: URLSession
    private let policy: RateLimitPolicy
    private let diskCacheURL: URL?
    private var cached: [String: CachedProduct] = [:]
    private var insertionOrder: [String] = []
    private var pending: [String: PendingProducts] = [:]
    private var richCached: [String: CachedRichProduct] = [:]
    private var richInsertionOrder: [String] = []
    private var richPending: [String: PendingRichProduct] = [:]
    private var richHTMLAttemptedKeys: Set<String> = []
    private var diskAjaxEntries: [String: DiskAjaxEntry] = [:]
    private var diskRichEntries: [String: DiskRichEntry] = [:]
    private var diskCacheLoaded = false
    private var persistTask: Task<Void, Never>?
    private var richFailedUntil: [String: ContinuousClock.Instant] = [:]
    private var ajaxFailedUntil: [String: ContinuousClock.Instant] = [:]
    private var rateLimitUntil: ContinuousClock.Instant?
    private var consecutiveRateLimits = 0
    private var consecutiveSuccesses = 0
    private var pacingMultiplier = 1
    private var activeRequests = 0
    private var slotWaiters: [SlotWaiter] = []
    private var nextEligibleAt: ContinuousClock.Instant?
    private var revision = 0
    private var keyInvalidationEpochs: [String: Int] = [:]

    private final class PendingProducts: @unchecked Sendable {
        let id = UUID()
        let task: Task<[String: ExternalDLsiteProduct], Error>
        var waiters: Set<UUID> = []

        init(task: Task<[String: ExternalDLsiteProduct], Error>) {
            self.task = task
        }
    }

    private final class PendingRichProduct: @unchecked Sendable {
        let id = UUID()
        let task: Task<ExternalDLsiteRichProduct?, Error>
        var waiters: Set<UUID> = []

        init(task: Task<ExternalDLsiteRichProduct?, Error>) {
            self.task = task
        }
    }

    private struct SlotWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct DiskAjaxEntry: Codable, Sendable {
        let cachedAt: Date
        let product: ExternalDLsiteProduct
    }

    private struct DiskRichEntry: Codable, Sendable {
        let cachedAt: Date
        let product: ExternalDLsiteRichProduct
    }

    private struct DiskCacheSnapshot: Codable {
        let version: Int
        let ajax: [String: DiskAjaxEntry]
        let rich: [String: DiskRichEntry]
    }

    private enum CachedProduct {
        case available(ExternalDLsiteProduct, cachedAt: Date)
        case unavailable(cachedAt: Date)

        var product: ExternalDLsiteProduct? {
            if case .available(let product, _) = self { return product }
            return nil
        }

        func isValid(now: Date, incompleteTTL: TimeInterval) -> Bool {
            switch self {
            case .available(let product, let cachedAt):
                if product.needsMetricsSupplement && now.timeIntervalSince(cachedAt) > incompleteTTL {
                    return false
                }
                return true
            case .unavailable(let cachedAt):
                return now.timeIntervalSince(cachedAt) <= incompleteTTL
            }
        }
    }

    private enum CachedRichProduct {
        case available(ExternalDLsiteRichProduct, cachedAt: Date)
        case unavailable(cachedAt: Date)

        var product: ExternalDLsiteRichProduct? {
            if case .available(let product, _) = self { return product }
            return nil
        }

        func isValid(now: Date, incompleteTTL: TimeInterval) -> Bool {
            switch self {
            case .available(let product, let cachedAt):
                if product.needsRichTextFallback && now.timeIntervalSince(cachedAt) > incompleteTTL {
                    return false
                }
                return true
            case .unavailable(let cachedAt):
                return now.timeIntervalSince(cachedAt) <= incompleteTTL
            }
        }
    }

    init(session: URLSession, policy: RateLimitPolicy = .isolatedTest, diskCacheURL: URL? = nil) {
        self.session = session
        self.policy = policy
        self.diskCacheURL = diskCacheURL
    }

    func products(for keys: [String]) async throws -> [String: ExternalDLsiteProduct] {
        try Task.checkCancellation()
        loadDiskCacheIfNeeded()
        guard keys.count <= 100 else { throw ExternalSourceError.invalidResponse }
        for key in keys {
            guard ExternalRJPattern.normalizedCatalogCode(key) == key, Int(key.dropFirst(2)) != nil else {
                throw ExternalSourceError.invalidResponse
            }
        }
        let requested = Set(keys)
        let currentDate = Date()
        var result: [String: ExternalDLsiteProduct] = [:]
        var validCacheHits = Set<String>()
        for key in requested {
            if let entry = cached[key],
               entry.isValid(now: currentDate, incompleteTTL: policy.incompleteCacheTTLSeconds) {
                validCacheHits.insert(key)
                if let product = entry.product { result[key] = product }
            }
        }
        if isRateLimitedNow() {
            return result
        }
        let now = ContinuousClock.now
        let missing = requested.filter { key in
            guard !validCacheHits.contains(key) else { return false }
            if let until = ajaxFailedUntil[key], now < until { return false }
            return true
        }.sorted()
        if !missing.isEmpty {
            let generation = revision
            let startEpochs = missing.reduce(into: [String: Int]()) { $0[$1] = keyInvalidationEpochs[$1] ?? 0 }
            let batchKey = missing.joined(separator: ",")
            let waiterID = UUID()
            let request: PendingProducts
            if let existing = pending[batchKey] {
                request = existing
            } else {
                request = PendingProducts(task: Task { try await self.requestProducts(missing) })
                pending[batchKey] = request
            }
            request.waiters.insert(waiterID)
            do {
                let products = try await withTaskCancellationHandler {
                    try await request.task.value
                } onCancel: {
                    Task { await self.cancelPendingProducts(batchKey: batchKey, requestID: request.id, waiterID: waiterID) }
                }
                request.waiters.remove(waiterID)
                try Task.checkCancellation()
                guard generation == revision else { throw CancellationError() }
                if pending[batchKey]?.id == request.id { pending[batchKey] = nil }
                let persistedAt = Date()
                var wroteDisk = false
                for key in missing where (keyInvalidationEpochs[key] ?? 0) == startEpochs[key] {
                    if let product = products[key] { result[key] = product }
                    ajaxFailedUntil[key] = nil
                    let entry: CachedProduct = products[key].map { .available($0, cachedAt: persistedAt) } ?? .unavailable(cachedAt: persistedAt)
                    storeAjaxCache(entry, for: key)
                    if let product = products[key] {
                        diskAjaxEntries[key] = DiskAjaxEntry(cachedAt: persistedAt, product: product)
                        wroteDisk = true
                    }
                }
                if wroteDisk {
                    scheduleDiskPersist()
                }
            } catch {
                request.waiters.remove(waiterID)
                if pending[batchKey]?.id == request.id && (request.waiters.isEmpty || !(error is CancellationError)) {
                    pending[batchKey] = nil
                }
                if !(error is CancellationError), !Self.isRateLimitedError(error), policy.failureCooldownSeconds > 0 {
                    let until = ContinuousClock.now.advanced(by: .seconds(policy.failureCooldownSeconds))
                    for key in missing { ajaxFailedUntil[key] = until }
                }
                throw error
            }
        }
        return result
    }

    func invalidateCache() {
        revision &+= 1
        pending.values.forEach { $0.task.cancel() }
        pending.removeAll()
        cached.removeAll()
        insertionOrder.removeAll()
        ajaxFailedUntil.removeAll()
        richPending.values.forEach { $0.task.cancel() }
        richPending.removeAll()
        richCached.removeAll()
        richInsertionOrder.removeAll()
        richFailedUntil.removeAll()
        richHTMLAttemptedKeys.removeAll()
        // 刷新保留全局 429/503 冷却窗口，避免反复拉刷撞击限流接口；
        // 同时彻底清理内存与磁盘缓存条目，确保整页刷新能够穿透旧档重新拉取。
        persistTask?.cancel()
        persistTask = nil
        diskAjaxEntries.removeAll()
        diskRichEntries.removeAll()
        diskCacheLoaded = true
        if let diskCacheURL {
            try? FileManager.default.removeItem(at: diskCacheURL)
        }
    }

    /// 仅清理指定目录编号列表的本地缓存与单作品失败冷却（保留其余站点已缓存数据与全局 429 熔断保护）。
    func invalidateCache(forKeys keys: [String]) {
        let normalizedKeys = Set(keys.compactMap { ExternalRJPattern.normalizedCatalogCode($0) })
        guard !normalizedKeys.isEmpty else { return }

        var modifiedDisk = false
        for key in normalizedKeys {
            keyInvalidationEpochs[key, default: 0] &+= 1
            cached[key] = nil
            ajaxFailedUntil[key] = nil
            if diskAjaxEntries.removeValue(forKey: key) != nil {
                modifiedDisk = true
            }
            for batchKey in Array(pending.keys) {
                let batchParts = Set(batchKey.split(separator: ",").map(String.init))
                if !batchParts.isDisjoint(with: normalizedKeys), let entry = pending.removeValue(forKey: batchKey) {
                    entry.task.cancel()
                }
            }
        }
        insertionOrder.removeAll { normalizedKeys.contains($0) }

        let richPrefixes = normalizedKeys.map { "\($0)|" }
        let matchingRichCacheKeys = Set(
            (Array(richCached.keys) + Array(richFailedUntil.keys) + Array(diskRichEntries.keys) + Array(richPending.keys))
                .filter { cacheKey in richPrefixes.contains(where: { cacheKey.hasPrefix($0) }) }
        )
        for cacheKey in matchingRichCacheKeys {
            richCached[cacheKey] = nil
            richFailedUntil[cacheKey] = nil
            richHTMLAttemptedKeys.remove(cacheKey)
            if let entry = richPending.removeValue(forKey: cacheKey) {
                entry.task.cancel()
            }
            if diskRichEntries.removeValue(forKey: cacheKey) != nil {
                modifiedDisk = true
            }
        }
        richInsertionOrder.removeAll { matchingRichCacheKeys.contains($0) }
        richHTMLAttemptedKeys = richHTMLAttemptedKeys.filter { key in
            !richPrefixes.contains(where: { key.hasPrefix($0) })
        }
        if modifiedDisk {
            scheduleDiskPersist()
        }
    }

    static func currentDLsiteLocale() -> String {
        let identifier = NeiroLocalization.currentIdentifier
        if identifier == "ja" { return "ja_JP" }
        if identifier == "en" { return "en_US" }
        return "zh_CN"
    }

    /// 返回当前全局 DLsite 限流剩余冷却秒数（无冷却返回 nil）。
    func cooldownRemainingSeconds() -> Int? {
        guard isRateLimitedNow() else { return nil }
        return remainingCooldownSeconds()
    }

    var isCooldownActive: Bool {
        isRateLimitedNow()
    }

    /// 按单个目录编号（RJ/VJ/BJ）与语言区域查询 `api/=/product.json`，获取社团、声优、本地化标签、评分与年龄分级。
    /// 列表批量丰富可将 `allowHTMLFallback` 设为 `false`，避免为补全单个缺失字段触发全页 HTML 抓取而被限流；详情页默认允许 HTML 兜底。
    func richProduct(for key: String, locale: String? = nil, allowHTMLFallback: Bool = true) async throws -> ExternalDLsiteRichProduct? {
        try Task.checkCancellation()
        loadDiskCacheIfNeeded()
        guard let normalized = ExternalRJPattern.normalizedCatalogCode(key),
              Int(normalized.dropFirst(2)) != nil else {
            throw ExternalSourceError.invalidResponse
        }
        let targetLocale = locale ?? Self.currentDLsiteLocale()
        let cacheKey = "\(normalized)|\(targetLocale)"
        if let hit = richCached[cacheKey],
           hit.isValid(now: Date(), incompleteTTL: policy.incompleteCacheTTLSeconds) {
            let needsHTMLUpgrade = policy.enablesSupplementalFieldFallback
                && allowHTMLFallback
                && !richHTMLAttemptedKeys.contains(cacheKey)
                && (hit.product?.needsRichTextFallback ?? true)
            if !needsHTMLUpgrade {
                return hit.product
            }
        }
        if isRateLimitedNow() {
            return nil
        }
        if let failedAt = richFailedUntil[cacheKey], ContinuousClock.now < failedAt {
            return nil
        }

        let generation = revision
        let startKeyEpoch = keyInvalidationEpochs[normalized] ?? 0
        let pendingKey = "\(cacheKey)|\(allowHTMLFallback ? "html" : "json")"
        let waiterID = UUID()
        let request: PendingRichProduct
        if let existing = richPending[pendingKey] {
            request = existing
        } else {
            request = PendingRichProduct(task: Task {
                try await self.requestRichProduct(normalized, locale: targetLocale, allowHTMLFallback: allowHTMLFallback)
            })
            richPending[pendingKey] = request
        }
        request.waiters.insert(waiterID)
        do {
            let product = try await withTaskCancellationHandler {
                try await request.task.value
            } onCancel: {
                Task { await self.cancelPendingRichProduct(cacheKey: pendingKey, requestID: request.id, waiterID: waiterID) }
            }
            request.waiters.remove(waiterID)
            try Task.checkCancellation()
            guard generation == revision, (keyInvalidationEpochs[normalized] ?? 0) == startKeyEpoch else {
                throw CancellationError()
            }
            if richPending[pendingKey]?.id == request.id { richPending[pendingKey] = nil }
            richFailedUntil[cacheKey] = nil
            if allowHTMLFallback {
                richHTMLAttemptedKeys.insert(cacheKey)
            }
            let persistedAt = Date()
            let cacheEntry: CachedRichProduct = product.map { .available($0, cachedAt: persistedAt) } ?? .unavailable(cachedAt: persistedAt)
            storeRichCache(cacheEntry, for: cacheKey)
            if let product {
                diskRichEntries[cacheKey] = DiskRichEntry(cachedAt: persistedAt, product: product)
                scheduleDiskPersist()
            }
            return product
        } catch {
            request.waiters.remove(waiterID)
            if richPending[pendingKey]?.id == request.id && (request.waiters.isEmpty || !(error is CancellationError)) {
                richPending[pendingKey] = nil
            }
            if !(error is CancellationError), !Self.isRateLimitedError(error), policy.failureCooldownSeconds > 0 {
                richFailedUntil[cacheKey] = ContinuousClock.now.advanced(
                    by: .seconds(policy.failureCooldownSeconds)
                )
            }
            throw error
        }
    }

    private func isRateLimitedNow() -> Bool {
        guard let until = rateLimitUntil else { return false }
        if ContinuousClock.now < until { return true }
        rateLimitUntil = nil
        return false
    }

    private func acquireGate() async throws {
        try Task.checkCancellation()
        if isRateLimitedNow() {
            throw ExternalSourceError.rateLimited(retryAfterSeconds: remainingCooldownSeconds())
        }
        while activeRequests >= max(1, policy.maximumConcurrentRequests) {
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    slotWaiters.append(SlotWaiter(id: waiterID, continuation: continuation))
                }
            } onCancel: {
                Task { await self.cancelSlotWaiter(id: waiterID) }
            }
        }
        activeRequests += 1
        if Task.isCancelled {
            releaseGate()
            throw CancellationError()
        }
        let spacedInterval = policy.minimumRequestIntervalNanoseconds &* UInt64(max(1, pacingMultiplier))
        if spacedInterval > 0 {
            let now = ContinuousClock.now
            if let eligible = nextEligibleAt, now < eligible {
                let delta = now.duration(to: eligible)
                nextEligibleAt = eligible.advanced(by: .nanoseconds(spacedInterval))
                do {
                    try await Task.sleep(for: delta)
                } catch {
                    releaseGate()
                    throw error
                }
            } else {
                nextEligibleAt = now.advanced(by: .nanoseconds(spacedInterval))
            }
        }
        if isRateLimitedNow() {
            releaseGate()
            throw ExternalSourceError.rateLimited(retryAfterSeconds: remainingCooldownSeconds())
        }
    }

    private func releaseGate() {
        activeRequests = max(0, activeRequests - 1)
        if !slotWaiters.isEmpty {
            let next = slotWaiters.removeFirst()
            next.continuation.resume()
        }
    }

    private func cancelSlotWaiter(id: UUID) {
        guard let index = slotWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = slotWaiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func cancelPendingProducts(batchKey: String, requestID: UUID, waiterID: UUID) {
        guard let request = pending[batchKey], request.id == requestID else { return }
        request.waiters.remove(waiterID)
        if request.waiters.isEmpty {
            pending[batchKey] = nil
            request.task.cancel()
        }
    }

    private func cancelPendingRichProduct(cacheKey: String, requestID: UUID, waiterID: UUID) {
        guard let request = richPending[cacheKey], request.id == requestID else { return }
        request.waiters.remove(waiterID)
        if request.waiters.isEmpty {
            richPending[cacheKey] = nil
            request.task.cancel()
        }
    }

    private static func isRateLimitedError(_ error: Error) -> Bool {
        if case ExternalSourceError.rateLimited = error { return true }
        return false
    }

    private func remainingCooldownSeconds() -> Int? {
        guard let until = rateLimitUntil else { return nil }
        let rem = ContinuousClock.now.duration(to: until)
        return max(1, Int(rem.components.seconds))
    }

    private func recordResponseStatus(_ response: URLResponse) {
        guard let status = ExternalHTTPValidator.statusCode(response) else { return }
        if status == 429 || (status == 503 && policy.failureCooldownSeconds > 0) {
            consecutiveRateLimits += 1
            consecutiveSuccesses = 0
            pacingMultiplier = min(4, max(2, pacingMultiplier * 2))
            let headerRetry = ExternalHTTPValidator.header(response, name: "Retry-After")
                .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            let backoff = min(120, 30 * (1 << min(2, consecutiveRateLimits - 1)))
            let seconds = max(5, min(120, headerRetry ?? backoff))
            rateLimitUntil = ContinuousClock.now.advanced(by: .seconds(seconds))
        } else if (200..<300).contains(status) {
            consecutiveRateLimits = 0
            consecutiveSuccesses += 1
            if consecutiveSuccesses >= 8 && pacingMultiplier > 1 {
                consecutiveSuccesses = 0
                pacingMultiplier = max(1, pacingMultiplier / 2)
            }
        }
    }

    private func storeAjaxCache(_ entry: CachedProduct, for key: String) {
        if cached[key] == nil {
            insertionOrder.append(key)
        }
        cached[key] = entry
        while insertionOrder.count > Self.cacheCapacity {
            cached[insertionOrder.removeFirst()] = nil
        }
    }

    private func storeRichCache(_ entry: CachedRichProduct, for key: String) {
        if richCached[key] == nil {
            richInsertionOrder.append(key)
        }
        richCached[key] = entry
        while richInsertionOrder.count > Self.cacheCapacity {
            richCached[richInsertionOrder.removeFirst()] = nil
        }
    }

    private static func defaultDiskCacheURL() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("NeiroDLsiteMetadataCache.json")
    }

    private func loadDiskCacheIfNeeded() {
        guard !diskCacheLoaded else { return }
        diskCacheLoaded = true
        guard let diskCacheURL,
              let data = try? Data(contentsOf: diskCacheURL),
              let snapshot = try? JSONDecoder().decode(DiskCacheSnapshot.self, from: data),
              snapshot.version == 1 else {
            return
        }
        let now = Date()
        for (key, entry) in snapshot.ajax {
            let ttl = entry.product.needsMetricsSupplement
                ? min(Self.ajaxCacheTTLSeconds, policy.incompleteCacheTTLSeconds)
                : Self.ajaxCacheTTLSeconds
            guard now.timeIntervalSince(entry.cachedAt) <= ttl else { continue }
            diskAjaxEntries[key] = entry
            if cached[key] == nil {
                storeAjaxCache(.available(entry.product, cachedAt: entry.cachedAt), for: key)
            }
        }
        for (key, entry) in snapshot.rich {
            let ttl = entry.product.needsRichTextFallback
                ? min(Self.richCacheTTLSeconds, policy.incompleteCacheTTLSeconds)
                : Self.richCacheTTLSeconds
            guard now.timeIntervalSince(entry.cachedAt) <= ttl else { continue }
            diskRichEntries[key] = entry
            if richCached[key] == nil {
                storeRichCache(.available(entry.product, cachedAt: entry.cachedAt), for: key)
            }
        }
    }

    private func scheduleDiskPersist() {
        guard diskCacheURL != nil else { return }
        persistTask?.cancel()
        persistTask = Task {
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            self.writeDiskCacheNow()
        }
    }

    private func writeDiskCacheNow() {
        guard let diskCacheURL else { return }
        let now = Date()
        diskAjaxEntries = diskAjaxEntries.filter {
            let ttl = $0.value.product.needsMetricsSupplement
                ? min(Self.ajaxCacheTTLSeconds, policy.incompleteCacheTTLSeconds)
                : Self.ajaxCacheTTLSeconds
            return now.timeIntervalSince($0.value.cachedAt) <= ttl
        }
        diskRichEntries = diskRichEntries.filter {
            let ttl = $0.value.product.needsRichTextFallback
                ? min(Self.richCacheTTLSeconds, policy.incompleteCacheTTLSeconds)
                : Self.richCacheTTLSeconds
            return now.timeIntervalSince($0.value.cachedAt) <= ttl
        }
        if diskAjaxEntries.count > Self.cacheCapacity {
            let trimmed = diskAjaxEntries.sorted { $0.value.cachedAt > $1.value.cachedAt }.prefix(Self.cacheCapacity)
            diskAjaxEntries = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
        }
        if diskRichEntries.count > Self.cacheCapacity {
            let trimmed = diskRichEntries.sorted { $0.value.cachedAt > $1.value.cachedAt }.prefix(Self.cacheCapacity)
            diskRichEntries = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
        }
        let snapshot = DiskCacheSnapshot(version: 1, ajax: diskAjaxEntries, rich: diskRichEntries)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(
            at: diskCacheURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: diskCacheURL, options: [.atomic])
    }

    private func fetchJSONData(for request: URLRequest) async throws -> Data {
        try await acquireGate()
        defer { releaseGate() }
        let (bytes, response) = try await AppNetworkSessions.shared.current(session).bytes(for: request)
        recordResponseStatus(response)
        if let status = ExternalHTTPValidator.statusCode(response), status == 429 {
            throw ExternalSourceError.rateLimited(retryAfterSeconds: remainingCooldownSeconds())
        }
        try ExternalHTTPValidator.validate(response, expectedContentTypePrefix: nil)
        if let rawType = ExternalHTTPValidator.header(response, name: "Content-Type")?.lowercased() {
            let mediaType = rawType.split(separator: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let isJsonLike = mediaType.isEmpty
                || mediaType == "application/json"
                || mediaType == "text/json"
                || mediaType == "text/javascript"
                || mediaType == "application/javascript"
                || mediaType == "application/x-javascript"
            guard isJsonLike else {
                throw ExternalSourceError.invalidResponse
            }
        }
        guard response.expectedContentLength <= Int64(ExternalHTTPValidator.maximumBodyBytes) else {
            throw ExternalSourceError.invalidResponse
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < ExternalHTTPValidator.maximumBodyBytes else {
                throw ExternalSourceError.invalidResponse
            }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }

    private static func siteSegment(for key: String) -> String {
        switch key.prefix(2) {
        case "VJ": return "pro"
        case "BJ": return "books"
        default: return "maniax"
        }
    }

    private func fetchRichProductJSON(_ key: String, site: String, locale: String) async throws -> ExternalDLsiteRichProduct? {
        var components = URLComponents(string: "https://www.dlsite.com/\(site)/api/=/product.json")!
        components.queryItems = [
            URLQueryItem(name: "workno", value: key),
            URLQueryItem(name: "locale", value: locale)
        ]
        guard let url = components.url else { throw ExternalSourceError.invalidResponse }
        var request = try ExternalSourceRequestFactory.makeGET(url, accept: "application/json")
        request.setValue("https://www.dlsite.com/", forHTTPHeaderField: "Referer")
        request.setValue(locale.replacingOccurrences(of: "_", with: "-"), forHTTPHeaderField: "Accept-Language")
        let data = try await fetchJSONData(for: request)
        let items = try JSONDecoder().decode([ExternalDLsiteRichProduct].self, from: data)
        guard let first = items.first else { return nil }
        try first.validate()
        return first
    }

    private func requestRichProduct(_ key: String, locale: String, allowHTMLFallback: Bool) async throws -> ExternalDLsiteRichProduct? {
        let primarySite = Self.siteSegment(for: key)
        var primaryError: Error?
        var merged: ExternalDLsiteRichProduct? = nil
        do {
            merged = try await fetchRichProductJSON(key, site: primarySite, locale: locale)
        } catch let error as ExternalSourceError where Self.isRateLimitedError(error) {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            primaryError = error
        }

        if !policy.enablesSupplementalFieldFallback {
            if let merged { return merged }
            if let primaryError { throw primaryError }
            let htmlFallback = allowHTMLFallback
                ? try await requestRichProductHTMLFallback(key, site: primarySite, locale: locale)
                : nil
            var jpFallback: ExternalDLsiteRichProduct? = nil

            func fetchLegacyFallbackJSON(site: String, targetLocale: String) async throws -> ExternalDLsiteRichProduct? {
                do {
                    return try await fetchRichProductJSON(key, site: site, locale: targetLocale)
                } catch let error as ExternalSourceError where Self.isRateLimitedError(error) {
                    throw error
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    return nil
                }
            }

            if locale != "ja_JP" {
                jpFallback = try await fetchLegacyFallbackJSON(site: primarySite, targetLocale: "ja_JP")
            }
            if htmlFallback == nil && jpFallback == nil && primarySite == "maniax" {
                jpFallback = try await fetchLegacyFallbackJSON(site: "home", targetLocale: locale)
                if jpFallback == nil && locale != "ja_JP" {
                    jpFallback = try await fetchLegacyFallbackJSON(site: "home", targetLocale: "ja_JP")
                }
            }
            if let htmlFallback, let jpFallback {
                return htmlFallback.mergingFallback(jpFallback)
            }
            return htmlFallback ?? jpFallback
        }

        func merge(_ candidate: ExternalDLsiteRichProduct?) {
            guard let candidate else { return }
            merged = merged?.mergingFallback(candidate) ?? candidate
        }

        func fetchFallbackJSON(site: String, targetLocale: String, targetKey: String = key) async throws -> ExternalDLsiteRichProduct? {
            do {
                return try await fetchRichProductJSON(targetKey, site: site, locale: targetLocale)
            } catch let error as ExternalSourceError where Self.isRateLimitedError(error) {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return nil
            }
        }

        // 先用轻量日文 JSON 补齐缺失的社团/声优/标签，仅在允许 HTML 兜底（详情页或单卡手动刷新）时再请求完整网页，防止百条列表页撞上限流。
        if (merged == nil || merged!.needsRichTextFallback) && locale != "ja_JP" {
            merge(try await fetchFallbackJSON(site: primarySite, targetLocale: "ja_JP"))
        }
        if allowHTMLFallback && (merged == nil || merged!.needsRichTextFallback) {
            merge(try await requestRichProductHTMLFallback(key, site: primarySite, locale: locale))
            if (merged == nil || merged!.needsRichTextFallback) && locale != "ja_JP" {
                merge(try await requestRichProductHTMLFallback(key, site: primarySite, locale: "ja_JP"))
            }
        }
        if merged == nil && primarySite == "maniax" {
            // 部分作品在桌面 maniax 无返回，依次回退触屏端 maniax-touch 与全年龄 home 分区。
            merge(try await fetchFallbackJSON(site: "maniax-touch", targetLocale: locale))
            if merged == nil && locale != "ja_JP" {
                merge(try await fetchFallbackJSON(site: "maniax-touch", targetLocale: "ja_JP"))
            }
            if merged == nil {
                merge(try await fetchFallbackJSON(site: "home", targetLocale: locale))
            }
            if (merged == nil || merged!.needsRichTextFallback) && locale != "ja_JP" {
                merge(try await fetchFallbackJSON(site: "home", targetLocale: "ja_JP"))
            }
            if allowHTMLFallback && (merged == nil || merged!.needsRichTextFallback) {
                merge(try await requestRichProductHTMLFallback(key, site: "home", locale: locale))
            }
        }
        if let current = merged,
           current.needsMetricsSupplement,
           let parentKey = current.translationParentWorkNo,
           parentKey != key {
            let parentSite = Self.siteSegment(for: parentKey)
            if let parentJSON = try await fetchFallbackJSON(site: parentSite, targetLocale: "ja_JP", targetKey: parentKey) {
                merged = current.mergingParentMetrics(parentJSON)
            }
        }
        if merged == nil, let primaryError {
            throw primaryError
        }
        return merged
    }

    private func requestRichProductHTMLFallback(_ key: String, site: String, locale: String) async throws -> ExternalDLsiteRichProduct? {
        guard !isRateLimitedNow() else { return nil }
        let candidates = [
            "https://www.dlsite.com/\(site)/work/=/product_id/\(key).html/?locale=\(locale)",
            "https://www.dlsite.com/\(site)/announce/=/product_id/\(key).html/?locale=\(locale)"
        ]
        for rawURL in candidates {
            guard let url = URL(string: rawURL) else { continue }
            var request = try ExternalSourceRequestFactory.makeGET(url, accept: "text/html,application/xhtml+xml")
            request.setValue("adultchecked=1; locale=\(Self.htmlLocaleCookie(locale))", forHTTPHeaderField: "Cookie")
            request.setValue(locale.replacingOccurrences(of: "_", with: "-"), forHTTPHeaderField: "Accept-Language")

            let data: Data
            let responseURL: URL?
            do {
                try await acquireGate()
                defer { releaseGate() }
                let (bytes, response) = try await AppNetworkSessions.shared.current(session).bytes(for: request)
                recordResponseStatus(response)
                if let status = ExternalHTTPValidator.statusCode(response), status == 429 {
                    throw ExternalSourceError.rateLimited(retryAfterSeconds: remainingCooldownSeconds())
                }
                guard let status = ExternalHTTPValidator.statusCode(response), (200..<300).contains(status),
                      response.expectedContentLength <= Int64(ExternalHTTPValidator.maximumBodyBytes) else {
                    continue
                }
                responseURL = response.url
                var buffer = Data()
                for try await byte in bytes {
                    guard buffer.count < ExternalHTTPValidator.maximumBodyBytes else { break }
                    buffer.append(byte)
                }
                try Task.checkCancellation()
                data = buffer
            } catch let error as ExternalSourceError where Self.isRateLimitedError(error) {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }

            guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .shiftJIS),
                  Self.matchesRequestedProductDocument(key: key, responseURL: responseURL, html: html),
                  let product = Self.parseRichProductFromHTML(html),
                  (try? product.validate()) != nil else {
                continue
            }
            return product
        }
        return nil
    }

    /// 防止区域屏蔽或风控跳转到首页、年龄确认页或其他作品页面导致张冠李戴。
    static func matchesRequestedProductDocument(key: String, responseURL: URL?, html: String) -> Bool {
        guard let expected = ExternalRJPattern.normalizedCatalogCode(key) else { return false }
        if let responseURL {
            let host = responseURL.host?.lowercased() ?? ""
            guard host == "dlsite.com" || host.hasSuffix(".dlsite.com") else {
                return false
            }
            guard let redirectedCode = extractProductIdentityCode(from: responseURL), redirectedCode == expected else {
                return false
            }
        }
        let identityPatterns = [
            #"<link\b[^>]*rel="canonical"[^>]*href="([^"]+)"[^>]*>"#,
            #"<meta\b[^>]*property="og:url"[^>]*content="([^"]+)"[^>]*>"#
        ]
        for pattern in identityPatterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
                continue
            }
            let matches = regex.matches(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html))
            for match in matches {
                guard match.numberOfRanges > 1,
                      let range = Range(match.range(at: 1), in: html),
                      let url = URL(string: String(html[range])),
                      let docCode = extractProductIdentityCode(from: url) else {
                    continue
                }
                if docCode != expected {
                    return false
                }
            }
        }
        return true
    }

    private static func extractProductIdentityCode(from url: URL) -> String? {
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let translation = components.queryItems?.first(where: { $0.name == "translation" })?.value,
           let normalizedTranslation = ExternalRJPattern.normalizedCatalogCode(translation) {
            return normalizedTranslation
        }
        let path = url.path
        guard let regex = try? NSRegularExpression(
            pattern: #"/(?:product_id)/((?:RJ|BJ|VJ)\d+)(?:\.html)?(?:/|$)"#,
            options: [.caseInsensitive]
        ),
              let match = regex.firstMatch(in: path, range: NSRange(path.startIndex..<path.endIndex, in: path)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: path) else {
            return nil
        }
        return ExternalRJPattern.normalizedCatalogCode(String(path[range]))
    }

    private static func htmlLocaleCookie(_ locale: String) -> String {
        switch locale {
        case "ja_JP": return "ja-jp"
        case "en_US": return "en-us"
        default: return "zh-cn"
        }
    }

    static func parseRichProductFromHTML(_ html: String) -> ExternalDLsiteRichProduct? {
        var ldTitle: String?
        var ldMaker: String?
        var ldPrice: Int?
        var ldAdult = false
        var ldImageURL: String?
        var ldRatingValue: Double?
        var ldRatingCount: Int?
        var ldReviewCount: Int?

        let pattern = #"<script[^>]*application/ld\+json[^>]*>(.*?)</script>"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            let range = NSRange(html.startIndex..<html.endIndex, in: html)
            for match in regex.matches(in: html, range: range) {
                guard match.numberOfRanges > 1,
                      let bodyRange = Range(match.range(at: 1), in: html),
                      let jsonData = String(html[bodyRange]).trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
                      let raw = try? JSONSerialization.jsonObject(with: jsonData) else {
                    continue
                }
                let candidates: [[String: Any]]
                if let dict = raw as? [String: Any] {
                    candidates = [dict]
                } else if let list = raw as? [[String: Any]] {
                    candidates = list
                } else {
                    continue
                }
                for object in candidates where (object["@type"] as? String) == "Product" {
                    ldTitle = (object["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let brand = object["brand"] as? [String: Any]
                    ldMaker = (brand?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let strImg = object["image"] as? String {
                        ldImageURL = strImg.trimmingCharacters(in: .whitespacesAndNewlines)
                    } else if let listImg = object["image"] as? [String], let firstImg = listImg.first {
                        ldImageURL = firstImg.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    let offers = object["offers"] as? [String: Any]
                    if let intPrice = offers?["price"] as? Int {
                        ldPrice = intPrice
                    } else if let doublePrice = offers?["price"] as? Double,
                              doublePrice.isFinite, doublePrice >= 0, doublePrice <= Double(Int.max).nextDown {
                        ldPrice = Int(doublePrice)
                    } else if let strPrice = offers?["price"] as? String {
                        ldPrice = Int(strPrice.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    if let agg = object["aggregateRating"] as? [String: Any] {
                        if let v = agg["ratingValue"] as? Double, v.isFinite {
                            ldRatingValue = v
                        } else if let v = agg["ratingValue"] as? Int {
                            ldRatingValue = Double(v)
                        } else if let s = agg["ratingValue"] as? String, let v = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)), v.isFinite {
                            ldRatingValue = v
                        }
                        if let c = agg["ratingCount"] as? Int {
                            ldRatingCount = c
                        } else if let s = agg["ratingCount"] as? String {
                            ldRatingCount = Int(s.trimmingCharacters(in: .whitespacesAndNewlines))
                        }
                        if let r = agg["reviewCount"] as? Int {
                            ldReviewCount = r
                        } else if let s = agg["reviewCount"] as? String {
                            ldReviewCount = Int(s.trimmingCharacters(in: .whitespacesAndNewlines))
                        }
                    }
                    ldAdult = (object["hasAdultConsideration"] as? String)?.contains("SexualContentConsideration") == true
                    break
                }
                if ldTitle != nil { break }
            }
        }

        // 从商品详情页正文的标题、社团、#work_outline、Microdata 与右侧信息区补齐 LD+JSON 缺失字段。
        let resolvedTitle = (ldTitle?.isEmpty == false ? ldTitle : nil) ?? extractHTMLWorkName(from: html)
        let resolvedMaker = (ldMaker?.isEmpty == false ? ldMaker : nil) ?? extractHTMLMakerName(from: html)
        let resolvedImageURL = (ldImageURL?.isEmpty == false ? ldImageURL : nil) ?? extractOGImageURL(from: html)
        let outlineGenres = extractOutlineGenres(from: html)
        let outlineVAs = extractOutlineVoiceActors(from: html)
        let outlineDate = extractOutlineReleaseDate(from: html)
        let outlineAge = extractOutlineAgeCategory(from: html)
        let microdataPrice = extractMicrodataInt(itemprop: "price", in: html)
        let microdataRating = extractMicrodataDouble(itemprop: "ratingValue", in: html)
        let microdataRateCount = extractMicrodataInt(itemprop: "ratingCount", in: html)
        let microdataReviewCount = extractMicrodataInt(itemprop: "reviewCount", in: html)
        let rightStats = extractRightInfoStats(from: html)

        let resolvedPrice = ldPrice ?? microdataPrice
        let resolvedRating = ldRatingValue ?? microdataRating ?? rightStats.rating
        let resolvedRateCount = ldRatingCount ?? microdataRateCount
        let resolvedReviewCount = ldReviewCount ?? microdataReviewCount ?? rightStats.reviewCount
        let resolvedDLCount = rightStats.dlCount

        guard resolvedTitle != nil || resolvedMaker != nil || !outlineGenres.isEmpty || !outlineVAs.isEmpty
                || resolvedDLCount != nil || resolvedRating != nil else {
            return nil
        }
        let resolvedAgeString: String? = outlineAge ?? (ldAdult ? "adult" : nil)
        let resolvedAgeCategory: Int? = {
            switch resolvedAgeString {
            case "adult": return 3
            case "r15": return 2
            case "general": return 1
            default: return ldAdult ? 3 : nil
            }
        }()

        return ExternalDLsiteRichProduct(
            workName: resolvedTitle,
            makerName: resolvedMaker,
            price: resolvedPrice,
            officialPrice: resolvedPrice,
            isSale: nil,
            discountRate: nil,
            ageCategory: resolvedAgeCategory,
            ageCategoryString: resolvedAgeString,
            registDate: outlineDate,
            genres: outlineGenres.isEmpty ? nil : outlineGenres.map { ExternalDLsiteRichProduct.Genre(name: $0) },
            creaters: outlineVAs.isEmpty ? nil : ExternalDLsiteRichProduct.Creators(
                voiceBy: outlineVAs.map { ExternalDLsiteRichProduct.Creators.Credit(name: $0) }
            ),
            dlCount: resolvedDLCount,
            rateAverage: resolvedRating,
            rateAverage2dp: resolvedRating,
            rateCount: resolvedRateCount,
            reviewCount: resolvedReviewCount,
            imageMainURL: resolvedImageURL
        )
    }

    private static func extractHTMLWorkName(from html: String) -> String? {
        if let regex = try? NSRegularExpression(
            pattern: #"<h1\b[^>]*id="work_name"[^>]*>(.*?)</h1>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ),
           let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html)),
           match.numberOfRanges > 1,
           let range = Range(match.range(at: 1), in: html) {
            let text = stripHTMLTags(String(html[range]))
            if !text.isEmpty { return text }
        }
        if let regex = try? NSRegularExpression(
            pattern: #"<meta\b[^>]*property="og:title"[^>]*content="([^"]+)"[^>]*>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ),
           let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html)),
           match.numberOfRanges > 1,
           let range = Range(match.range(at: 1), in: html) {
            var text = stripHTMLTags(String(html[range]))
            text = text.replacingOccurrences(of: #"\s*\[[^\]]+\]\s*\|\s*DLsite.*$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return nil
    }

    private static func extractHTMLMakerName(from html: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: #"<span\b[^>]*class="[^"]*maker_name[^"]*"[^>]*>(.*?)</span>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: html) else {
            return nil
        }
        let anchors = extractAnchorTexts(in: String(html[range]))
        if let first = anchors.first, !first.isEmpty { return first }
        let plain = stripHTMLTags(String(html[range]))
        return plain.isEmpty ? nil : plain
    }

    private static func extractOGImageURL(from html: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: #"<meta\b[^>]*property="og:image"[^>]*content="([^"]+)"[^>]*>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: html) else {
            return nil
        }
        let text = String(html[range]).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func extractMicrodataDouble(itemprop: String, in html: String) -> Double? {
        let escaped = NSRegularExpression.escapedPattern(for: itemprop)
        let patterns = [
            #"<meta\b[^>]*itemprop=""# + escaped + #""[^>]*content="([^"]+)"[^>]*>"#,
            #"<meta\b[^>]*content="([^"]+)"[^>]*itemprop=""# + escaped + #""[^>]*>"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
                  let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html)),
                  match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: html) else {
                continue
            }
            let raw = String(html[range]).replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            if let value = Double(raw), value.isFinite {
                return value
            }
        }
        return nil
    }

    private static func extractMicrodataInt(itemprop: String, in html: String) -> Int? {
        guard let value = extractMicrodataDouble(itemprop: itemprop, in: html),
              value >= Double(Int.min), value <= Double(Int.max).nextDown else {
            return nil
        }
        return Int(value)
    }

    private static func extractRightInfoStats(from html: String) -> (dlCount: Int?, reviewCount: Int?, rating: Double?) {
        guard let pairRegex = try? NSRegularExpression(
            pattern: #"<dt\b[^>]*>(.*?)</dt>\s*<dd\b[^>]*>(.*?)</dd>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else {
            return (nil, nil, nil)
        }
        var dlCount: Int?
        var reviewCount: Int?
        var rating: Double?
        let fullRange = NSRange(html.startIndex..<html.endIndex, in: html)
        for match in pairRegex.matches(in: html, range: fullRange) {
            guard match.numberOfRanges >= 3,
                  let dtRange = Range(match.range(at: 1), in: html),
                  let ddRange = Range(match.range(at: 2), in: html) else {
                continue
            }
            let label = stripHTMLTags(String(html[dtRange])).replacingOccurrences(of: "：", with: "").replacingOccurrences(of: ":", with: "")
            let valueText = stripHTMLTags(String(html[ddRange]))
            if dlCount == nil, ["售出数", "販売数", "DL数", "売上数", "Sales", "Downloads"].contains(where: { label.localizedCaseInsensitiveContains($0) }) {
                dlCount = extractFirstInt(in: valueText)
            } else if reviewCount == nil, ["レビュー数", "评论数", "評論數", "Reviews"].contains(where: { label.localizedCaseInsensitiveContains($0) }) {
                reviewCount = extractFirstInt(in: valueText)
            } else if rating == nil, ["評価", "评价", "評價", "Rating"].contains(where: { label.localizedCaseInsensitiveContains($0) }) {
                if let rRegex = try? NSRegularExpression(pattern: #"(\d+(?:\.\d+)?)"#),
                   let rm = rRegex.firstMatch(in: valueText, range: NSRange(valueText.startIndex..<valueText.endIndex, in: valueText)),
                   rm.numberOfRanges > 1,
                   let rRange = Range(rm.range(at: 1), in: valueText),
                   let parsed = Double(valueText[rRange]), parsed.isFinite, (0...5).contains(parsed) {
                    rating = parsed
                }
            }
        }
        return (dlCount, reviewCount, rating)
    }

    private static func extractFirstInt(in text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: #"([\d,]+)"#),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return Int(String(text[range]).replacingOccurrences(of: ",", with: ""))
    }

    private static func extractOutlineRows(from html: String) -> [(header: String, cellHTML: String)] {
        guard let rowRegex = try? NSRegularExpression(
            pattern: #"<tr\b[^>]*>\s*<th\b[^>]*>(.*?)</th>\s*<td\b[^>]*>(.*?)</td>\s*</tr>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else { return [] }
        let fullRange = NSRange(html.startIndex..<html.endIndex, in: html)
        return rowRegex.matches(in: html, range: fullRange).compactMap { match in
            guard match.numberOfRanges >= 3,
                  let thRange = Range(match.range(at: 1), in: html),
                  let tdRange = Range(match.range(at: 2), in: html) else {
                return nil
            }
            return (stripHTMLTags(String(html[thRange])), String(html[tdRange]))
        }
    }

    private static func extractOutlineGenres(from html: String) -> [String] {
        var seen = Set<String>()
        var results: [String] = []
        if let blockRegex = try? NSRegularExpression(
            pattern: #"<div[^>]*class="[^"]*(?:work_genre|main_genre)[^"]*"[^>]*>(.*?)</div>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) {
            let fullRange = NSRange(html.startIndex..<html.endIndex, in: html)
            for match in blockRegex.matches(in: html, range: fullRange) {
                guard match.numberOfRanges > 1,
                      let range = Range(match.range(at: 1), in: html) else {
                    continue
                }
                for item in extractAnchorTexts(in: String(html[range])) where seen.insert(item).inserted {
                    results.append(item)
                }
            }
        }
        if results.isEmpty {
            for row in extractOutlineRows(from: html) {
                let isGenreRow = ["ジャンル", "分类", "分類", "Genre"].contains {
                    row.header.localizedCaseInsensitiveContains($0)
                }
                guard isGenreRow else { continue }
                for item in extractAnchorTexts(in: row.cellHTML) where seen.insert(item).inserted {
                    results.append(item)
                }
            }
        }
        return results
    }

    private static func extractOutlineVoiceActors(from html: String) -> [String] {
        var seen = Set<String>()
        var results: [String] = []
        for row in extractOutlineRows(from: html) {
            let isVoiceActorRow = ["声優", "声优", "聲優", "Voice Actor", "CV"].contains {
                row.header.localizedCaseInsensitiveContains($0)
            }
            guard isVoiceActorRow else { continue }
            let anchors = extractAnchorTexts(in: row.cellHTML)
            let candidates: [String]
            if !anchors.isEmpty {
                candidates = anchors
            } else {
                let plain = stripHTMLTags(row.cellHTML)
                candidates = plain
                    .components(separatedBy: CharacterSet(charactersIn: "/／,，、\n"))
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            }
            for name in candidates where !name.isEmpty && seen.insert(name).inserted {
                results.append(name)
            }
        }
        return results
    }

    private static func extractOutlineReleaseDate(from html: String) -> String? {
        for row in extractOutlineRows(from: html) {
            let isDateRow = ["販売日", "発売日", "贩卖日", "販賣日", "发售日", "發售日", "Release"].contains {
                row.header.localizedCaseInsensitiveContains($0)
            }
            guard isDateRow else { continue }
            let plain = stripHTMLTags(row.cellHTML)
            if let dateRegex = try? NSRegularExpression(pattern: #"(\d{4})[年/\-](\d{1,2})[月/\-](\d{1,2})"#),
               let dm = dateRegex.firstMatch(in: plain, range: NSRange(plain.startIndex..<plain.endIndex, in: plain)),
               dm.numberOfRanges >= 4,
               let yR = Range(dm.range(at: 1), in: plain),
               let mR = Range(dm.range(at: 2), in: plain),
               let dR = Range(dm.range(at: 3), in: plain),
               let m = Int(plain[mR]), let d = Int(plain[dR]) {
                return String(format: "%@-%02d-%02d", String(plain[yR]), m, d)
            }
        }
        return nil
    }

    private static func extractOutlineAgeCategory(from html: String) -> String? {
        for row in extractOutlineRows(from: html) {
            let isAgeRow = ["年齢指定", "年龄指定", "年齡指定", "Age"].contains {
                row.header.localizedCaseInsensitiveContains($0)
            }
            guard isAgeRow else { continue }
            let text = stripHTMLTags(row.cellHTML).lowercased()
            if text.contains("18") || text.contains("adult") || text.contains("成人") { return "adult" }
            if text.contains("r15") || text.contains("r-15") || text.contains("15") { return "r15" }
            if text.contains("全年齢") || text.contains("全年龄") || text.contains("全年") || text.contains("all") { return "general" }
        }
        return nil
    }

    private static func extractAnchorTexts(in snippet: String) -> [String] {
        guard let aRegex = try? NSRegularExpression(
            pattern: #"<a[^>]*>(.*?)</a>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else { return [] }
        var seen = Set<String>()
        var results: [String] = []
        for match in aRegex.matches(in: snippet, range: NSRange(snippet.startIndex..<snippet.endIndex, in: snippet)) {
            guard match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: snippet) else { continue }
            let clean = stripHTMLTags(String(snippet[r]))
            if !clean.isEmpty, seen.insert(clean).inserted {
                results.append(clean)
            }
        }
        return results
    }

    private static func stripHTMLTags(_ raw: String) -> String {
        raw.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#039;", with: "'")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func fetchProductsEndpoint(site: String, keys: [String]) async throws -> [String: ExternalDLsiteProduct] {
        var components = URLComponents(string: "https://www.dlsite.com/\(site)/product/info/ajax")!
        components.queryItems = [URLQueryItem(name: "product_id", value: keys.joined(separator: ","))]
        guard let url = components.url else { throw ExternalSourceError.invalidResponse }
        var request = try ExternalSourceRequestFactory.makeGET(url, accept: "application/json")
        request.setValue("https://www.dlsite.com/", forHTTPHeaderField: "Referer")
        request.setValue("ja-JP", forHTTPHeaderField: "Accept-Language")
        let data = try await fetchJSONData(for: request)
        let envelope = try JSONDecoder().decode(ProductEnvelope.self, from: data)
        let requestedByNormalized = Dictionary(uniqueKeysWithValues: keys.compactMap { key in
            ExternalRJPattern.normalizedCatalogCode(key).map { ($0, key) }
        })
        var resolved: [String: ExternalDLsiteProduct] = [:]
        for (rawKey, product) in envelope.products {
            let canonical = requestedByNormalized[rawKey.uppercased()]
                ?? ExternalRJPattern.normalizedCatalogCode(rawKey).flatMap { requestedByNormalized[$0] }
            guard let targetKey = canonical, keys.contains(targetKey) else {
                throw ExternalSourceError.malformedResponse(endpoint: "DLsite product/info", field: "product_id")
            }
            guard (try? product.validate()) != nil else { continue }
            resolved[targetKey] = product
        }
        return resolved
    }

    private func requestProducts(_ keys: [String]) async throws -> [String: ExternalDLsiteProduct] {
        let grouped = Dictionary(grouping: keys) { Self.siteSegment(for: $0) }
        var merged: [String: ExternalDLsiteProduct] = [:]
        for site in grouped.keys.sorted() {
            guard let siteKeys = grouped[site], !siteKeys.isEmpty else { continue }
            var siteResolved: [String: ExternalDLsiteProduct] = [:]
            var primaryError: Error?
            do {
                siteResolved = try await fetchProductsEndpoint(site: site, keys: siteKeys)
            } catch let error as ExternalSourceError where Self.isRateLimitedError(error) {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard policy.enablesSupplementalFieldFallback && site == "maniax" else {
                    throw error
                }
                primaryError = error
            }
            if policy.enablesSupplementalFieldFallback && site == "maniax" {
                let missingForTouch = siteKeys.filter { siteResolved[$0] == nil }
                if !missingForTouch.isEmpty {
                    do {
                        let touchResolved = try await fetchProductsEndpoint(site: "maniax-touch", keys: missingForTouch)
                        for (k, v) in touchResolved { siteResolved[k] = v }
                        primaryError = nil
                    } catch let error as ExternalSourceError where Self.isRateLimitedError(error) {
                        throw error
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch { }
                }
                let missingForHome = siteKeys.filter { siteResolved[$0] == nil }
                if !missingForHome.isEmpty {
                    do {
                        let homeResolved = try await fetchProductsEndpoint(site: "home", keys: missingForHome)
                        for (k, v) in homeResolved { siteResolved[k] = v }
                        primaryError = nil
                    } catch let error as ExternalSourceError where Self.isRateLimitedError(error) {
                        throw error
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch { }
                }
                if let primaryError, siteResolved.isEmpty {
                    throw primaryError
                }
            }
            for (k, product) in siteResolved {
                merged[k] = product
            }
        }
        if policy.enablesSupplementalFieldFallback {
            let parentPairs: [(childKey: String, parentKey: String)] = merged.compactMap { key, product in
                guard product.needsMetricsSupplement,
                      let parentKey = product.translationParentWorkNo,
                      parentKey != key else { return nil }
                return (key, parentKey)
            }
            if !parentPairs.isEmpty {
                let parentKeys = Array(Set(parentPairs.map(\.parentKey))).sorted()
                let groupedParents = Dictionary(grouping: parentKeys) { Self.siteSegment(for: $0) }
                var parentProducts: [String: ExternalDLsiteProduct] = [:]
                for site in groupedParents.keys.sorted() {
                    guard let siteParents = groupedParents[site], !siteParents.isEmpty else { continue }
                    do {
                        let fetched = try await fetchProductsEndpoint(site: site, keys: siteParents)
                        for (k, v) in fetched { parentProducts[k] = v }
                    } catch let error as ExternalSourceError where Self.isRateLimitedError(error) {
                        throw error
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch { }
                }
                for (childKey, parentKey) in parentPairs {
                    if let child = merged[childKey], let parent = parentProducts[parentKey] {
                        merged[childKey] = child.mergingParentMetrics(parent)
                    }
                }
            }
        }
        return merged
    }

    private struct ProductEnvelope: Decodable {
        let products: [String: ExternalDLsiteProduct]

        init(from decoder: Decoder) throws {
            // 官方端点在全部番号不存在时返回 []，有命中时返回按 RJ 分组的对象。
            if let empty = try? decoder.unkeyedContainer() {
                guard empty.isAtEnd else {
                    throw ExternalSourceError.malformedResponse(endpoint: "DLsite product/info", field: "product_id")
                }
                products = [:]
            } else {
                products = try decoder.singleValueContainer().decode([String: ExternalDLsiteProduct].self)
            }
        }
    }
}

struct ExternalDLsiteRichProduct: Codable, Sendable {
    let workName: String?
    let makerName: String?
    let price: Int?
    let officialPrice: Int?
    let isSale: Bool?
    let discountRate: Int?
    let ageCategory: Int?
    let ageCategoryString: String?
    let registDate: String?
    let genres: [Genre]?
    let creaters: Creators?
    let dlCount: Int?
    let rateAverage: Double?
    let rateAverage2dp: Double?
    let rateCount: Int?
    let reviewCount: Int?
    let imageMainURL: String?
    let translationParentWorkNo: String?

    struct ImageRef: Codable, Sendable {
        let url: String?
    }

    struct Genre: Codable, Sendable {
        let name: String?
    }

    struct Creators: Codable, Sendable {
        let voiceBy: [Credit]?

        enum CodingKeys: String, CodingKey {
            case voiceBy = "voice_by"
        }

        struct Credit: Codable, Sendable {
            let name: String?
        }
    }

    struct TranslationInfo: Codable, Sendable {
        let isChild: Bool?
        let parentWorkno: String?
        let originalWorkno: String?

        enum CodingKeys: String, CodingKey {
            case isChild = "is_child"
            case parentWorkno = "parent_workno"
            case originalWorkno = "original_workno"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            isChild = c.decodeFlexibleBool(forKey: .isChild)
            parentWorkno = try? c.decodeIfPresent(String.self, forKey: .parentWorkno)
            originalWorkno = try? c.decodeIfPresent(String.self, forKey: .originalWorkno)
        }
    }

    enum CodingKeys: String, CodingKey {
        case workName = "work_name"
        case makerName = "maker_name"
        case price
        case officialPrice = "official_price"
        case isSale = "on_sale"
        case isSaleAlt = "is_sale"
        case discountRate = "discount_rate"
        case ageCategory = "age_category"
        case ageCategoryString = "age_category_string"
        case registDate = "regist_date"
        case genres
        case creaters
        case creators
        case dlCount = "dl_count"
        case rateAverage = "rate_average"
        case rateAverage2dp = "rate_average_2dp"
        case rateCount = "rate_count"
        case reviewCount = "review_count"
        case imageMain = "image_main"
        case imageMainURL = "image_main_url"
        case translationInfo = "translation_info"
        case translationParentWorkNo
    }

    init(
        workName: String?,
        makerName: String?,
        price: Int?,
        officialPrice: Int?,
        isSale: Bool?,
        discountRate: Int?,
        ageCategory: Int?,
        ageCategoryString: String?,
        registDate: String?,
        genres: [Genre]?,
        creaters: Creators?,
        dlCount: Int? = nil,
        rateAverage: Double? = nil,
        rateAverage2dp: Double? = nil,
        rateCount: Int? = nil,
        reviewCount: Int? = nil,
        imageMainURL: String? = nil,
        translationParentWorkNo: String? = nil
    ) {
        self.workName = workName
        self.makerName = makerName
        self.price = price
        self.officialPrice = officialPrice
        self.isSale = isSale
        self.discountRate = discountRate
        self.ageCategory = ageCategory
        self.ageCategoryString = ageCategoryString
        self.registDate = registDate
        self.genres = genres
        self.creaters = creaters
        self.dlCount = dlCount
        self.rateAverage = rateAverage
        self.rateAverage2dp = rateAverage2dp
        self.rateCount = rateCount
        self.reviewCount = reviewCount
        self.imageMainURL = imageMainURL
        self.translationParentWorkNo = translationParentWorkNo
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        workName = try? c.decodeIfPresent(String.self, forKey: .workName)
        makerName = try? c.decodeIfPresent(String.self, forKey: .makerName)
        price = c.decodeFlexibleInt(forKey: .price)
        officialPrice = c.decodeFlexibleInt(forKey: .officialPrice)
        isSale = c.decodeFlexibleBool(forKey: .isSale) ?? c.decodeFlexibleBool(forKey: .isSaleAlt)
        discountRate = c.decodeFlexibleInt(forKey: .discountRate)
        ageCategory = c.decodeFlexibleInt(forKey: .ageCategory)
        ageCategoryString = try? c.decodeIfPresent(String.self, forKey: .ageCategoryString)
        registDate = try? c.decodeIfPresent(String.self, forKey: .registDate)
        genres = try? c.decodeIfPresent([Genre].self, forKey: .genres)
        creaters = (try? c.decodeIfPresent(Creators.self, forKey: .creaters))
            ?? (try? c.decodeIfPresent(Creators.self, forKey: .creators))
        dlCount = c.decodeFlexibleInt(forKey: .dlCount)
        rateAverage = c.decodeFlexibleDouble(forKey: .rateAverage)
        rateAverage2dp = c.decodeFlexibleDouble(forKey: .rateAverage2dp)
        rateCount = c.decodeFlexibleInt(forKey: .rateCount)
        reviewCount = c.decodeFlexibleInt(forKey: .reviewCount)
        if let ref = try? c.decodeIfPresent(ImageRef.self, forKey: .imageMain),
           let raw = ref.url?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            imageMainURL = raw
        } else {
            imageMainURL = try? c.decodeIfPresent(String.self, forKey: .imageMainURL)
        }
        if let storedParent = try? c.decodeIfPresent(String.self, forKey: .translationParentWorkNo),
           let normalized = ExternalRJPattern.normalizedCatalogCode(storedParent) {
            translationParentWorkNo = normalized
        } else if let info = try? c.decodeIfPresent(TranslationInfo.self, forKey: .translationInfo),
                  info.isChild == true {
            let candidate = info.parentWorkno ?? info.originalWorkno
            translationParentWorkNo = candidate.flatMap { ExternalRJPattern.normalizedCatalogCode($0) }
        } else {
            translationParentWorkNo = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(workName, forKey: .workName)
        try c.encodeIfPresent(makerName, forKey: .makerName)
        try c.encodeIfPresent(price, forKey: .price)
        try c.encodeIfPresent(officialPrice, forKey: .officialPrice)
        try c.encodeIfPresent(isSale, forKey: .isSale)
        try c.encodeIfPresent(discountRate, forKey: .discountRate)
        try c.encodeIfPresent(ageCategory, forKey: .ageCategory)
        try c.encodeIfPresent(ageCategoryString, forKey: .ageCategoryString)
        try c.encodeIfPresent(registDate, forKey: .registDate)
        try c.encodeIfPresent(genres, forKey: .genres)
        try c.encodeIfPresent(creaters, forKey: .creaters)
        try c.encodeIfPresent(dlCount, forKey: .dlCount)
        try c.encodeIfPresent(rateAverage, forKey: .rateAverage)
        try c.encodeIfPresent(rateAverage2dp, forKey: .rateAverage2dp)
        try c.encodeIfPresent(rateCount, forKey: .rateCount)
        try c.encodeIfPresent(reviewCount, forKey: .reviewCount)
        try c.encodeIfPresent(imageMainURL, forKey: .imageMainURL)
        try c.encodeIfPresent(translationParentWorkNo, forKey: .translationParentWorkNo)
    }

    var normalizedCoverURL: URL? {
        ExternalDLsiteArtwork.normalizedRemoteImageURL(imageMainURL)
    }

    var needsRichTextFallback: Bool {
        normalizedTitle == nil
            || normalizedCircleName == nil
            || voiceActorNames.isEmpty
            || genreNames.isEmpty
            || normalizedAgeRating == nil
    }

    var needsMetricsSupplement: Bool {
        price == nil
            || (rateAverage2dp ?? rateAverage) == nil
            || rateCount == nil
            || dlCount == nil
            || reviewCount == nil
            || (translationParentWorkNo != nil && ((rateAverage2dp ?? rateAverage ?? 0) <= 0 || (dlCount ?? 0) <= 0))
    }

    var needsSupplementalFallback: Bool {
        needsRichTextFallback || needsMetricsSupplement
    }

    /// 优先保留当前本地化对象（如中文网页解析）的标题/标签/声优，缺失字段回退到日区 JSON。
    func mergingFallback(_ fallback: ExternalDLsiteRichProduct) -> ExternalDLsiteRichProduct {
        ExternalDLsiteRichProduct(
            workName: normalizedTitle ?? fallback.workName,
            makerName: normalizedCircleName ?? fallback.makerName,
            price: price ?? fallback.price,
            officialPrice: (officialPrice != nil && officialPrice != price) ? officialPrice : (fallback.officialPrice ?? officialPrice),
            isSale: isSale ?? fallback.isSale,
            discountRate: discountRate ?? fallback.discountRate,
            ageCategory: ageCategory ?? fallback.ageCategory,
            ageCategoryString: ageCategoryString ?? fallback.ageCategoryString,
            registDate: registDate ?? fallback.registDate,
            genres: genreNames.isEmpty ? fallback.genres : genres,
            creaters: voiceActorNames.isEmpty ? fallback.creaters : creaters,
            dlCount: dlCount ?? fallback.dlCount,
            rateAverage: rateAverage ?? fallback.rateAverage,
            rateAverage2dp: rateAverage2dp ?? fallback.rateAverage2dp,
            rateCount: rateCount ?? fallback.rateCount,
            reviewCount: reviewCount ?? fallback.reviewCount,
            imageMainURL: imageMainURL ?? fallback.imageMainURL,
            translationParentWorkNo: translationParentWorkNo ?? fallback.translationParentWorkNo
        )
    }

    /// 翻译版自身暂无评分或销量数据时，从官方原版补齐指标与社团兜底，保留当前语言的标题/标签/售价/分级。
    func mergingParentMetrics(_ parent: ExternalDLsiteRichProduct) -> ExternalDLsiteRichProduct {
        let currentRate = rateAverage2dp ?? rateAverage
        let useParentRating = (currentRate ?? 0) <= 0 && ((parent.rateAverage2dp ?? parent.rateAverage ?? 0) > 0)
        let useParentDL = (dlCount ?? 0) <= 0 && (parent.dlCount ?? 0) > 0
        let useParentReview = (reviewCount ?? 0) <= 0 && (parent.reviewCount ?? 0) > 0
        return ExternalDLsiteRichProduct(
            workName: normalizedTitle ?? parent.workName,
            makerName: normalizedCircleName ?? parent.makerName,
            price: price ?? parent.price,
            officialPrice: officialPrice ?? parent.officialPrice,
            isSale: isSale ?? parent.isSale,
            discountRate: discountRate ?? parent.discountRate,
            ageCategory: ageCategory ?? parent.ageCategory,
            ageCategoryString: ageCategoryString ?? parent.ageCategoryString,
            registDate: registDate ?? parent.registDate,
            genres: genreNames.isEmpty ? parent.genres : genres,
            creaters: voiceActorNames.isEmpty ? parent.creaters : creaters,
            dlCount: useParentDL ? parent.dlCount : (dlCount ?? parent.dlCount),
            rateAverage: useParentRating ? parent.rateAverage : (rateAverage ?? parent.rateAverage),
            rateAverage2dp: useParentRating ? parent.rateAverage2dp : (rateAverage2dp ?? parent.rateAverage2dp),
            rateCount: useParentRating ? parent.rateCount : (rateCount ?? parent.rateCount),
            reviewCount: useParentReview ? parent.reviewCount : (reviewCount ?? parent.reviewCount),
            imageMainURL: imageMainURL ?? parent.imageMainURL,
            translationParentWorkNo: translationParentWorkNo
        )
    }

    var normalizedTitle: String? {
        let t = workName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return t?.isEmpty == false ? t : nil
    }

    var normalizedCircleName: String? {
        let t = makerName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return t?.isEmpty == false ? t : nil
    }

    var voiceActorNames: [String] {
        var seen = Set<String>()
        return (creaters?.voiceBy ?? []).compactMap { entry -> String? in
            let trimmed = entry.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let trimmed, !trimmed.isEmpty, seen.insert(trimmed).inserted else { return nil }
            return trimmed
        }
    }

    var genreNames: [String] {
        var seen = Set<String>()
        return (genres ?? []).compactMap { entry -> String? in
            let trimmed = entry.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let trimmed, !trimmed.isEmpty, seen.insert(trimmed).inserted else { return nil }
            return trimmed
        }
    }

    var normalizedAgeRating: String? {
        if let raw = ageCategoryString?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !raw.isEmpty {
            return raw
        }
        switch ageCategory {
        case 1: return "general"
        case 2: return "r15"
        case 3: return "adult"
        default: return nil
        }
    }

    func validate() throws {
        let counts = [price, officialPrice, dlCount, rateCount, reviewCount].compactMap { $0 }
        let ratings = [rateAverage, rateAverage2dp].compactMap { $0 }
        guard counts.allSatisfy({ $0 >= 0 }),
              ratings.allSatisfy({ $0.isFinite && (0...5).contains($0) }),
              discountRate.map({ (0...100).contains($0) }) ?? true else {
            throw ExternalSourceError.malformedResponse(endpoint: "DLsite product.json", field: "product metadata")
        }
    }
}

struct ExternalDLsiteProduct: Codable, Sendable {
    let name: String?
    let price: Int?
    let officialPrice: Int?
    let isSale: Bool?
    let discountRate: Int?
    let dlCount: Int?
    let rateAverage: Double?
    let rateAverage2dp: Double?
    let rateCount: Int?
    let reviewCount: Int?
    let registDate: String?
    let translationParentWorkNo: String?

    enum CodingKeys: String, CodingKey {
        case name = "work_name"
        case price
        case officialPrice = "official_price"
        case isSale = "is_sale"
        case discountRate = "discount_rate"
        case dlCount = "dl_count"
        case rateAverage = "rate_average"
        case rateAverage2dp = "rate_average_2dp"
        case rateCount = "rate_count"
        case reviewCount = "review_count"
        case registDate = "regist_date"
        case translationInfo = "translation_info"
        case translationParentWorkNo
    }

    init(
        name: String?,
        price: Int?,
        officialPrice: Int?,
        isSale: Bool?,
        discountRate: Int?,
        dlCount: Int?,
        rateAverage: Double?,
        rateAverage2dp: Double?,
        rateCount: Int?,
        reviewCount: Int? = nil,
        registDate: String?,
        translationParentWorkNo: String? = nil
    ) {
        self.name = name
        self.price = price
        self.officialPrice = officialPrice
        self.isSale = isSale
        self.discountRate = discountRate
        self.dlCount = dlCount
        self.rateAverage = rateAverage
        self.rateAverage2dp = rateAverage2dp
        self.rateCount = rateCount
        self.reviewCount = reviewCount
        self.registDate = registDate
        self.translationParentWorkNo = translationParentWorkNo
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try? c.decodeIfPresent(String.self, forKey: .name)
        price = c.decodeFlexibleInt(forKey: .price)
        officialPrice = c.decodeFlexibleInt(forKey: .officialPrice)
        isSale = c.decodeFlexibleBool(forKey: .isSale)
        discountRate = c.decodeFlexibleInt(forKey: .discountRate)
        dlCount = c.decodeFlexibleInt(forKey: .dlCount)
        rateAverage = c.decodeFlexibleDouble(forKey: .rateAverage)
        rateAverage2dp = c.decodeFlexibleDouble(forKey: .rateAverage2dp)
        rateCount = c.decodeFlexibleInt(forKey: .rateCount)
        reviewCount = c.decodeFlexibleInt(forKey: .reviewCount)
        registDate = try? c.decodeIfPresent(String.self, forKey: .registDate)
        if let storedParent = try? c.decodeIfPresent(String.self, forKey: .translationParentWorkNo),
           let normalized = ExternalRJPattern.normalizedCatalogCode(storedParent) {
            translationParentWorkNo = normalized
        } else if let info = try? c.decodeIfPresent(ExternalDLsiteRichProduct.TranslationInfo.self, forKey: .translationInfo),
                  info.isChild == true {
            let candidate = info.parentWorkno ?? info.originalWorkno
            translationParentWorkNo = candidate.flatMap { ExternalRJPattern.normalizedCatalogCode($0) }
        } else {
            translationParentWorkNo = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(price, forKey: .price)
        try c.encodeIfPresent(officialPrice, forKey: .officialPrice)
        try c.encodeIfPresent(isSale, forKey: .isSale)
        try c.encodeIfPresent(discountRate, forKey: .discountRate)
        try c.encodeIfPresent(dlCount, forKey: .dlCount)
        try c.encodeIfPresent(rateAverage, forKey: .rateAverage)
        try c.encodeIfPresent(rateAverage2dp, forKey: .rateAverage2dp)
        try c.encodeIfPresent(rateCount, forKey: .rateCount)
        try c.encodeIfPresent(reviewCount, forKey: .reviewCount)
        try c.encodeIfPresent(registDate, forKey: .registDate)
        try c.encodeIfPresent(translationParentWorkNo, forKey: .translationParentWorkNo)
    }

    var needsMetricsSupplement: Bool {
        (rateAverage2dp ?? rateAverage) == nil
            || rateCount == nil
            || dlCount == nil
            || reviewCount == nil
            || (translationParentWorkNo != nil && ((rateAverage2dp ?? rateAverage ?? 0) <= 0 || (dlCount ?? 0) <= 0))
    }

    func mergingParentMetrics(_ parent: ExternalDLsiteProduct) -> ExternalDLsiteProduct {
        let currentRate = rateAverage2dp ?? rateAverage
        let useParentRating = (currentRate ?? 0) <= 0 && ((parent.rateAverage2dp ?? parent.rateAverage ?? 0) > 0)
        let useParentDL = (dlCount ?? 0) <= 0 && (parent.dlCount ?? 0) > 0
        let useParentReview = (reviewCount ?? 0) <= 0 && (parent.reviewCount ?? 0) > 0
        return ExternalDLsiteProduct(
            name: name ?? parent.name,
            price: price ?? parent.price,
            officialPrice: officialPrice ?? parent.officialPrice,
            isSale: isSale ?? parent.isSale,
            discountRate: discountRate ?? parent.discountRate,
            dlCount: useParentDL ? parent.dlCount : (dlCount ?? parent.dlCount),
            rateAverage: useParentRating ? parent.rateAverage : (rateAverage ?? parent.rateAverage),
            rateAverage2dp: useParentRating ? parent.rateAverage2dp : (rateAverage2dp ?? parent.rateAverage2dp),
            rateCount: useParentRating ? parent.rateCount : (rateCount ?? parent.rateCount),
            reviewCount: useParentReview ? parent.reviewCount : (reviewCount ?? parent.reviewCount),
            registDate: registDate ?? parent.registDate,
            translationParentWorkNo: translationParentWorkNo
        )
    }

    func validate() throws {
        let counts = [price, officialPrice, dlCount, rateCount, reviewCount].compactMap { $0 }
        let ratings = [rateAverage, rateAverage2dp].compactMap { $0 }
        guard counts.allSatisfy({ $0 >= 0 }), ratings.allSatisfy({ $0.isFinite && (0...5).contains($0) }),
              discountRate.map({ (0...100).contains($0) }) ?? true,
              name.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true else {
            throw ExternalSourceError.malformedResponse(endpoint: "DLsite product/info", field: "product metadata")
        }
    }
}

private extension KeyedDecodingContainer {
    func decodeFlexibleInt(forKey key: Key) -> Int? {
        if let v = try? decodeIfPresent(Int.self, forKey: key) { return v }
        if let v = try? decodeIfPresent(Double.self, forKey: key),
           v.isFinite, v >= Double(Int.min), v <= Double(Int.max).nextDown {
            return Int(v)
        }
        if let s = try? decodeIfPresent(String.self, forKey: key) {
            let trimmed = s.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            if let v = Int(trimmed) { return v }
            if let d = Double(trimmed),
               d.isFinite, d >= Double(Int.min), d <= Double(Int.max).nextDown {
                return Int(d)
            }
        }
        return nil
    }

    func decodeFlexibleDouble(forKey key: Key) -> Double? {
        if let v = try? decodeIfPresent(Double.self, forKey: key), v.isFinite { return v }
        if let v = try? decodeIfPresent(Int.self, forKey: key) { return Double(v) }
        if let s = try? decodeIfPresent(String.self, forKey: key) {
            let trimmed = s.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            if let d = Double(trimmed), d.isFinite { return d }
        }
        return nil
    }

    func decodeFlexibleBool(forKey key: Key) -> Bool? {
        if let v = try? decodeIfPresent(Bool.self, forKey: key) { return v }
        if let v = try? decodeIfPresent(Int.self, forKey: key) { return v != 0 }
        if let s = try? decodeIfPresent(String.self, forKey: key) {
            switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true": return true
            case "0", "false": return false
            default: return nil
            }
        }
        return nil
    }
}
