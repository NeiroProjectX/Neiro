import Foundation

/// 商品资料按完整 RJ 批量获取；只丰富展示字段，不接管外源作品或播放身份。
/// 对外全局共享并发闸门、最小请求间隔与 429/503 冷却熔断，防止翻页与切站触发 DLsite 限流。
actor ExternalDLsiteMetadataClient {
    struct RateLimitPolicy: Sendable {
        let maximumConcurrentRequests: Int
        let minimumRequestIntervalNanoseconds: UInt64
        let failureCooldownSeconds: Int

        static let production = RateLimitPolicy(
            maximumConcurrentRequests: 2,
            minimumRequestIntervalNanoseconds: 250_000_000,
            failureCooldownSeconds: 30
        )

        static let isolatedTest = RateLimitPolicy(
            maximumConcurrentRequests: 6,
            minimumRequestIntervalNanoseconds: 0,
            failureCooldownSeconds: 0
        )
    }

    static let shared = ExternalDLsiteMetadataClient(
        session: ExternalSourceRequestFactory.makeSession(),
        policy: .production,
        diskCacheURL: defaultDiskCacheURL()
    )

    private static let cacheCapacity = 1024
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
        case available(ExternalDLsiteProduct)
        case unavailable

        var product: ExternalDLsiteProduct? {
            if case .available(let product) = self { return product }
            return nil
        }
    }

    private enum CachedRichProduct {
        case available(ExternalDLsiteRichProduct)
        case unavailable

        var product: ExternalDLsiteRichProduct? {
            if case .available(let product) = self { return product }
            return nil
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
            guard ExternalRJPattern.normalized(key) == key, Int(key.dropFirst(2)) != nil else {
                throw ExternalSourceError.invalidResponse
            }
        }
        let requested = Set(keys)
        var result = requested.reduce(into: [String: ExternalDLsiteProduct]()) { result, key in
            if let product = cached[key]?.product { result[key] = product }
        }
        if isRateLimitedNow() {
            return result
        }
        let now = ContinuousClock.now
        let missing = requested.filter { key in
            guard cached[key] == nil else { return false }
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
                    storeAjaxCache(products[key].map(CachedProduct.available) ?? .unavailable, for: key)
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
        // 刷新保留全局 429/503 冷却窗口，避免反复拉刷撞击限流接口；
        // 同时将有效富媒体磁盘缓存重置为未装载，使下次访问可在无网络消耗下兜底已有作品。
        diskCacheLoaded = false
    }

    /// 仅清理指定 RJ 列表的本地缓存与单作品失败冷却（保留其余站点已缓存数据与全局 429 熔断保护）。
    func invalidateCache(forKeys keys: [String]) {
        let normalizedKeys = Set(keys.compactMap { ExternalRJPattern.normalized($0) })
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
            if let entry = richPending.removeValue(forKey: cacheKey) {
                entry.task.cancel()
            }
            if diskRichEntries.removeValue(forKey: cacheKey) != nil {
                modifiedDisk = true
            }
        }
        richInsertionOrder.removeAll { matchingRichCacheKeys.contains($0) }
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

    /// 按单个 RJ 与语言区域查询 `api/=/product.json`，获取社团、声优、本地化标签与年龄分级。
    func richProduct(for key: String, locale: String? = nil) async throws -> ExternalDLsiteRichProduct? {
        try Task.checkCancellation()
        loadDiskCacheIfNeeded()
        guard let normalized = ExternalRJPattern.normalized(key),
              Int(normalized.dropFirst(2)) != nil else {
            throw ExternalSourceError.invalidResponse
        }
        let targetLocale = locale ?? Self.currentDLsiteLocale()
        let cacheKey = "\(normalized)|\(targetLocale)"
        if let hit = richCached[cacheKey] { return hit.product }
        if isRateLimitedNow() {
            return nil
        }
        if let failedAt = richFailedUntil[cacheKey], ContinuousClock.now < failedAt {
            return nil
        }

        let generation = revision
        let startKeyEpoch = keyInvalidationEpochs[normalized] ?? 0
        let waiterID = UUID()
        let request: PendingRichProduct
        if let existing = richPending[cacheKey] {
            request = existing
        } else {
            request = PendingRichProduct(task: Task { try await self.requestRichProduct(normalized, locale: targetLocale) })
            richPending[cacheKey] = request
        }
        request.waiters.insert(waiterID)
        do {
            let product = try await withTaskCancellationHandler {
                try await request.task.value
            } onCancel: {
                Task { await self.cancelPendingRichProduct(cacheKey: cacheKey, requestID: request.id, waiterID: waiterID) }
            }
            request.waiters.remove(waiterID)
            try Task.checkCancellation()
            guard generation == revision, (keyInvalidationEpochs[normalized] ?? 0) == startKeyEpoch else {
                throw CancellationError()
            }
            if richPending[cacheKey]?.id == request.id { richPending[cacheKey] = nil }
            richFailedUntil[cacheKey] = nil
            storeRichCache(product.map(CachedRichProduct.available) ?? .unavailable, for: cacheKey)
            if let product {
                diskRichEntries[cacheKey] = DiskRichEntry(cachedAt: Date(), product: product)
                scheduleDiskPersist()
            }
            return product
        } catch {
            request.waiters.remove(waiterID)
            if richPending[cacheKey]?.id == request.id && (request.waiters.isEmpty || !(error is CancellationError)) {
                richPending[cacheKey] = nil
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
        for (key, entry) in snapshot.ajax where now.timeIntervalSince(entry.cachedAt) <= Self.ajaxCacheTTLSeconds {
            diskAjaxEntries[key] = entry
            if cached[key] == nil {
                storeAjaxCache(.available(entry.product), for: key)
            }
        }
        for (key, entry) in snapshot.rich where now.timeIntervalSince(entry.cachedAt) <= Self.richCacheTTLSeconds {
            diskRichEntries[key] = entry
            if richCached[key] == nil {
                storeRichCache(.available(entry.product), for: key)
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
        diskAjaxEntries = diskAjaxEntries.filter { now.timeIntervalSince($0.value.cachedAt) <= Self.ajaxCacheTTLSeconds }
        diskRichEntries = diskRichEntries.filter { now.timeIntervalSince($0.value.cachedAt) <= Self.richCacheTTLSeconds }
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
        try ExternalHTTPValidator.validate(response, expectedContentTypePrefix: "application/json")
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

    private func requestRichProduct(_ key: String, locale: String) async throws -> ExternalDLsiteRichProduct? {
        var components = URLComponents(string: "https://www.dlsite.com/maniax/api/=/product.json")!
        components.queryItems = [
            URLQueryItem(name: "workno", value: key),
            URLQueryItem(name: "locale", value: locale)
        ]
        guard let url = components.url else { throw ExternalSourceError.invalidResponse }
        var request = try ExternalSourceRequestFactory.makeGET(url, accept: "application/json")
        request.setValue(locale.replacingOccurrences(of: "_", with: "-"), forHTTPHeaderField: "Accept-Language")
        let data = try await fetchJSONData(for: request)
        let items = try JSONDecoder().decode([ExternalDLsiteRichProduct].self, from: data)
        if let first = items.first {
            try first.validate()
            return first
        }
        // 部分作品在官方 JSON 端点返回 [] 但商品网页仍含 LD+JSON（如价格、社团与分级）
        return try await requestRichProductHTMLFallback(key, locale: locale)
    }

    private func requestRichProductHTMLFallback(_ key: String, locale: String) async throws -> ExternalDLsiteRichProduct? {
        guard !isRateLimitedNow(),
              let url = URL(string: "https://www.dlsite.com/maniax/work/=/product_id/\(key).html/?locale=\(locale)") else {
            return nil
        }
        var request = try ExternalSourceRequestFactory.makeGET(url, accept: "text/html,application/xhtml+xml")
        request.setValue("adultchecked=1; locale=\(Self.htmlLocaleCookie(locale))", forHTTPHeaderField: "Cookie")
        request.setValue(locale.replacingOccurrences(of: "_", with: "-"), forHTTPHeaderField: "Accept-Language")

        let data: Data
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
                return nil
            }
            var buffer = Data()
            for try await byte in bytes {
                guard buffer.count < ExternalHTTPValidator.maximumBodyBytes else { return nil }
                buffer.append(byte)
            }
            try Task.checkCancellation()
            data = buffer
        } catch let error as ExternalSourceError where Self.isRateLimitedError(error) {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }

        guard let html = String(data: data, encoding: .utf8),
              let product = Self.parseRichProductFromHTML(html),
              (try? product.validate()) != nil else {
            return nil
        }
        return product
    }

    private static func htmlLocaleCookie(_ locale: String) -> String {
        switch locale {
        case "ja_JP": return "ja-jp"
        case "en_US": return "en-us"
        default: return "zh-cn"
        }
    }

    static func parseRichProductFromHTML(_ html: String) -> ExternalDLsiteRichProduct? {
        let pattern = #"<script[^>]*application/ld\+json[^>]*>(.*?)</script>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return nil
        }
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
                let title = (object["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let brand = object["brand"] as? [String: Any]
                let maker = (brand?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let offers = object["offers"] as? [String: Any]
                let parsedPrice: Int? = {
                    if let intPrice = offers?["price"] as? Int { return intPrice }
                    if let doublePrice = offers?["price"] as? Double,
                       doublePrice.isFinite,
                       doublePrice >= 0,
                       doublePrice <= Double(Int.max).nextDown {
                        return Int(doublePrice)
                    }
                    if let strPrice = offers?["price"] as? String { return Int(strPrice.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    return nil
                }()
                let adultFlag = (object["hasAdultConsideration"] as? String)?.contains("SexualContentConsideration") == true
                return ExternalDLsiteRichProduct(
                    workName: title?.isEmpty == false ? title : nil,
                    makerName: maker?.isEmpty == false ? maker : nil,
                    price: parsedPrice,
                    officialPrice: parsedPrice,
                    isSale: nil,
                    discountRate: nil,
                    ageCategory: adultFlag ? 3 : nil,
                    ageCategoryString: adultFlag ? "adult" : nil,
                    registDate: nil,
                    genres: nil,
                    creaters: nil
                )
            }
        }
        return nil
    }

    private func requestProducts(_ keys: [String]) async throws -> [String: ExternalDLsiteProduct] {
        var components = URLComponents(string: "https://www.dlsite.com/maniax/product/info/ajax")!
        components.queryItems = [URLQueryItem(name: "product_id", value: keys.joined(separator: ","))]
        guard let url = components.url else { throw ExternalSourceError.invalidResponse }
        var request = try ExternalSourceRequestFactory.makeGET(url, accept: "application/json")
        request.setValue("ja-JP", forHTTPHeaderField: "Accept-Language")
        let data = try await fetchJSONData(for: request)
        let envelope = try JSONDecoder().decode(ProductEnvelope.self, from: data)
        guard Set(envelope.products.keys).isSubset(of: Set(keys)) else {
            throw ExternalSourceError.malformedResponse(endpoint: "DLsite product/info", field: "product_id")
        }
        for product in envelope.products.values { try product.validate() }
        return envelope.products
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

    enum CodingKeys: String, CodingKey {
        case workName = "work_name"
        case makerName = "maker_name"
        case price
        case officialPrice = "official_price"
        case isSale = "on_sale"
        case discountRate = "discount_rate"
        case ageCategory = "age_category"
        case ageCategoryString = "age_category_string"
        case registDate = "regist_date"
        case genres
        case creaters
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
        creaters: Creators?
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
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        workName = try? c.decodeIfPresent(String.self, forKey: .workName)
        makerName = try? c.decodeIfPresent(String.self, forKey: .makerName)
        price = try? c.decodeIfPresent(Int.self, forKey: .price)
        officialPrice = try? c.decodeIfPresent(Int.self, forKey: .officialPrice)
        if let boolSale = try? c.decodeIfPresent(Bool.self, forKey: .isSale) {
            isSale = boolSale
        } else if let intSale = try? c.decodeIfPresent(Int.self, forKey: .isSale) {
            isSale = intSale != 0
        } else {
            isSale = nil
        }
        discountRate = try? c.decodeIfPresent(Int.self, forKey: .discountRate)
        ageCategory = try? c.decodeIfPresent(Int.self, forKey: .ageCategory)
        ageCategoryString = try? c.decodeIfPresent(String.self, forKey: .ageCategoryString)
        registDate = try? c.decodeIfPresent(String.self, forKey: .registDate)
        genres = try? c.decodeIfPresent([Genre].self, forKey: .genres)
        creaters = try? c.decodeIfPresent(Creators.self, forKey: .creaters)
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
        let counts = [price, officialPrice].compactMap { $0 }
        guard counts.allSatisfy({ $0 >= 0 }),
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
    let registDate: String?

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
        case registDate = "regist_date"
    }

    func validate() throws {
        let counts = [price, officialPrice, dlCount, rateCount].compactMap { $0 }
        let ratings = [rateAverage, rateAverage2dp].compactMap { $0 }
        guard counts.allSatisfy({ $0 >= 0 }), ratings.allSatisfy({ $0.isFinite && (0...5).contains($0) }),
              discountRate.map({ (0...100).contains($0) }) ?? true,
              name.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true else {
            throw ExternalSourceError.malformedResponse(endpoint: "DLsite product/info", field: "product metadata")
        }
    }
}
