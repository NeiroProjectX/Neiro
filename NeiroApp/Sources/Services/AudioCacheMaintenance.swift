import Foundation
import Observation

// MARK: - 音频缓存维护
// 后台串行执行重 I/O；运行时保护与用户保留标记共同阻止淘汰。

/// 维护触发原因。
enum AudioCacheMaintenanceTrigger: Sendable, Equatable {
    case appLaunch
    case playbackEnd
    case cacheWrite
    case settingsChange
    case storageViewOpen
    case bestEffortBackground
}

/// 单次维护运行结果（waitForNextRun 返回值， 终态唤醒）。
/// 成功与失败都填充此结构唤醒等待者，避免失败时永久挂起。
struct AudioCacheMaintenanceRunResult: Sendable, Equatable {
    /// 唤醒时的累计成功运行次数。
    let runCount: UInt64
    /// 本次运行是否成功（失败/cancel 也唤醒，succeeded=false）。
    let succeeded: Bool
}

/// 缓存完整性校验报告
struct CacheIntegrityReport: Sendable, Equatable {
    let totalChecked: Int
    let healthyCount: Int
    let corruptedKeys: [AudioCacheKey]

    var corruptedCount: Int { corruptedKeys.count }
    var isHealthy: Bool { corruptedKeys.isEmpty }

    init(totalChecked: Int, healthyCount: Int, corruptedKeys: [AudioCacheKey]) {
        self.totalChecked = totalChecked
        self.healthyCount = healthyCount
        self.corruptedKeys = corruptedKeys
    }
}

/// 音频缓存维护协调器：按 `debounceInterval`（默认 2 秒）聚合触发，通过 single-flight 串行化后台对账与淘汰；
/// 若运行中再次触发则置 `pendingAfterInflight`，当前轮结束后补跑一次，重 I/O 循环通过 `Task.isCancelled` 协作取消。
@MainActor
@Observable
final class AudioCacheMaintenance {

    private let cache: AudioDiskCache
    private let settings: AudioCacheSettings
    let debounceInterval: TimeInterval

    /// 运行时保护引用计数（当前播放/正在写入的 key 为唯一真源）。
    @ObservationIgnored private var protectionCounts: [AudioCacheKey: Int] = [:]

    /// 受保护 key 视图：计数大于 0 视为受保护。
    var protectedKeys: Set<AudioCacheKey> { Set(protectionCounts.keys) }

    /// 最近一次维护**成功**完成时间（UI 可观察）。失败不更新。
    private(set) var lastRunAt: Date?
    /// 最近一次维护是否成功（UI/测试可观察）。
    private(set) var lastRunSucceeded: Bool?
    /// 累计成功运行次数（测试门闩用）。
    private(set) var runCount: UInt64 = 0

    private var debounceTask: Task<Void, Never>?
    /// debounce identity token：仅当前 token 可清槽并运行，防迟到旧 debounce 污染。
    private var debounceToken: UInt64 = 0
    /// 当前 inflight 重 I/O 任务（single-flight 槽位）。
    private var inflight: Task<Bool, Never>?
    /// inflight 运行期间又有新触发时置 true，运行结束后补跑一次。
    private var pendingAfterInflight = false
    /// 取消令牌：递增使旧 inflight 迟到完成不污染新状态（与 StorageAccounting 同模式）。
    private var runGeneration: UInt64 = 0
    /// waitForNextRun 等待者（测试门闩）。performRun 成功或失败都唤醒（终态唤醒）。
    private var runWaiters: [CheckedContinuation<AudioCacheMaintenanceRunResult, Never>] = []
    /// runOnceNow 的 idle 等待者：协调器到达 idle（inflight=nil && pending=false）时唤醒。
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    #if DEBUG
    /// 测试缝：performRun 设置 inflight 后、await task.value 前等待此门闩，
    /// 使 inflight 可控延长以测试 inflight 期间触发 trailing-run。
    var _testInflightGate: (@Sendable () async -> Void)?
    /// 测试缝：当前 runWaiters 数量，供测试确定性确认 waiter 已注册再触发/cancel。
    var _testRunWaiterCount: Int { runWaiters.count }
    #endif

    init(cache: AudioDiskCache,
         settings: AudioCacheSettings,
         debounceInterval: TimeInterval = 2.0) {
        self.cache = cache
        self.settings = settings
        self.debounceInterval = debounceInterval
        settings.onSettingsChanged = { [weak self] in
            self?.trigger(.settingsChange)
        }
    }

    // MARK: - 运行时保护

    /// 增加一次运行时保护引用；同一 key 的多个持方各自持有独立引用。
    func markProtected(_ key: AudioCacheKey) {
        protectionCounts[key, default: 0] += 1
    }

    /// 递减一次运行时保护引用，计数归零才移出保护集。
    /// 未受保护的 key 为安全 no-op，重复调用无副作用。
    func unmarkProtected(_ key: AudioCacheKey) {
        guard let count = protectionCounts[key] else { return }
        if count <= 1 {
            protectionCounts[key] = nil
        } else {
            protectionCounts[key] = count - 1
        }
    }

    /// 当前保护引用计数；未受保护的 key 返回 0。
    func protectionCount(for key: AudioCacheKey) -> Int {
        protectionCounts[key] ?? 0
    }

    // MARK: - 触发调度

    /// 触发一次维护（debounce 聚合）。
    func trigger(_ trigger: AudioCacheMaintenanceTrigger) {
        if inflight != nil {
            pendingAfterInflight = true
            return
        }
        debounceTask?.cancel()
        debounceToken &+= 1
        let myToken = debounceToken
        let interval = debounceInterval
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.performDebouncedRun(token: myToken)
        }
    }

    /// debounce 回调：仅当前 token 可清槽并运行，防迟到旧 debounce 污染。
    private func performDebouncedRun(token: UInt64) async {
        guard debounceToken == token else { return }
        debounceTask = nil
        await performRun()
    }

    /// 立即执行一次维护（绕过 debounce）。等待协调器完全 idle（inflight=nil 且 pending=false，
    /// 含 trailing-run）后返回，满足“立即维护完成”语义。用于测试、存储页打开后的即时核对。
    func runOnceNow() async {
        // 已有 inflight 或 pending：等待 idle 后返回（不重复调度，trailing-run 由在途任务承担）。
        if inflight != nil || pendingAfterInflight {
            await waitForIdle()
            return
        }
        await performRun()
        // performRun 可能触发 trailing-run；等到真正 idle 再返回（边界：await 点并发触发）。
        while inflight != nil || pendingAfterInflight {
            await waitForIdle()
        }
    }

    /// 等待协调器到达 idle（inflight=nil && pending=false）。performRun 到达 idle 时唤醒。
    private func waitForIdle() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            idleWaiters.append(c)
        }
    }

    /// 取消所有调度中的任务（debounce + inflight + pending）。
    /// 递增 generation 使旧 inflight 迟到完成不污染新槽。
    /// 受控唤醒所有等待者（避免挂起）：旧 inflight 迟到 guard return 不唤醒，cancel 必须手动唤醒。
    func cancel() {
        runGeneration &+= 1
        debounceToken &+= 1
        debounceTask?.cancel()
        debounceTask = nil
        inflight?.cancel()
        inflight = nil
        pendingAfterInflight = false
        let runners = runWaiters
        runWaiters = []
        for w in runners { w.resume(returning: AudioCacheMaintenanceRunResult(runCount: runCount, succeeded: false)) }
        let idlers = idleWaiters
        idleWaiters = []
        for w in idlers { w.resume() }
    }

    // MARK: - 清理

    /// 清空全部音频缓存（存储页调用）。绕过 single-flight，await 完成。
    /// 删除或重建失败向调用方传播，不以零释放量表示成功；无论成败都移除本次被删 key 的进度标记。
    func clearAll() async throws -> Int64 {
        // 清空会删除全部清单：先取本次被删 key，避免清空后无从还原归属。
        let keys = await Task.detached(priority: .utility) { [cache] in
            (try? cache.listAllManifests().map(\.key)) ?? []
        }.value
        defer { AudioCacheProgressStore.shared.remove(keys: keys) }
        let freedBytes = try await Task.detached(priority: .utility) { [cache] in
            try cache.clearAllCoordinated()
        }.value
        NeiroLogger(category: "Cache").info("已清空音频缓存 (\(keys.count) 项，释放 \(freedBytes) 字节)")
        return freedBytes
    }

    // MARK: - 测试门闩（确定性等待，不依赖固定 sleep）

    /// await 到下一次维护运行终态（成功或失败），返回结果（runCount + succeeded）。
    /// 成功与失败都唤醒：避免失败时永久挂起。cancel 同样唤醒并返回失败结果。
    func waitForNextRun() async -> AudioCacheMaintenanceRunResult {
        await withCheckedContinuation { (c: CheckedContinuation<AudioCacheMaintenanceRunResult, Never>) in
            runWaiters.append(c)
        }
    }

    // MARK: - 内部执行

    /// 执行一次 reconcile + evict。single-flight：已有 inflight 则标记补跑并返回。
    private func performRun() async {
        if inflight != nil {
            pendingAfterInflight = true
            return
        }

        let generation = runGeneration
        let snapshot = captureSnapshot()

        // 捕获本次 task；detach 后不跨 suspension 再读可变 inflight。
        let task = Task.detached(priority: .utility) { [cache] () -> Bool in
            do {
                try cache.reconcile()
                try cache.evictIfNeeded(capacity: snapshot.capacity,
                                         retention: snapshot.retention,
                                         protectedKeys: snapshot.protectedKeys)
                return true
            } catch {
                // 维护失败时保留下次触发重试。
                NeiroLogger(category: "Cache").warning("音频缓存后台维护失败，将在下次触发重试", detail: error.localizedDescription)
                return false
            }
        }
        inflight = task
        #if DEBUG
        if let gate = _testInflightGate { await gate() }
        #endif
        let success = await task.value

        // 仅当前 generation 可清槽/更新状态（防迟到旧任务污染）。
        guard generation == runGeneration else { return }
        inflight = nil

        if success {
            lastRunAt = Date()
            lastRunSucceeded = true
            runCount &+= 1
        } else {
            lastRunSucceeded = false
        }
        let runners = runWaiters
        runWaiters = []
        for w in runners { w.resume(returning: AudioCacheMaintenanceRunResult(runCount: runCount, succeeded: success)) }

        if pendingAfterInflight {
            pendingAfterInflight = false
            // 补跑不走 debounce，直接立即执行（尾触发已被聚合）。
            await performRun()
        } else {
            let idlers = idleWaiters
            idleWaiters = []
            for w in idlers { w.resume() }
        }
    }

    // MARK: - 缓存完整性检查与自动修复 (Cache Integrity Auto-Heal)

    /// 校验本地已缓存文件的文件头与完整长度，返回损坏与残缺音轨列表。
    /// - Parameter targetWorkIDs: 可选限制仅校验指定作品 ID 集合（如离线缓存展柜已纳管作品），避免受未纳管的流媒体播放临时缓冲干扰。
    func checkCacheIntegrity(forWorkIDs targetWorkIDs: Set<Int>? = nil) async throws -> CacheIntegrityReport {
        let (checkedManifests, corrupted) = try await Task.detached(priority: .utility) { [cache] () -> ([AudioCacheManifest], [AudioCacheKey]) in
            try cache.reconcile()
            let all = try cache.listAllManifests()
            let targetList: [AudioCacheManifest]
            if let targetWorkIDs {
                targetList = all.filter { targetWorkIDs.contains($0.key.workId) }
            } else {
                targetList = all
            }
            var corrupt: [AudioCacheKey] = []

            for manifest in targetList {
                if Task.isCancelled { break }
                let key = manifest.key
                guard manifest.contentLength > 0 else {
                    corrupt.append(key)
                    continue
                }

                // 已标记完整或用户保留的条目若实际字节数低于总长，判为残缺损坏
                if manifest.isUserRetained || manifest.isFullyCached {
                    if manifest.cachedBytes < manifest.contentLength {
                        corrupt.append(key)
                        continue
                    }
                }

                // 仅在完整/受保留或清单确实覆盖文件头区间时校验文件头，避免误伤从中间开始流式缓存的片段。
                let headerLength = min(manifest.contentLength, 32)
                guard let headerRange = ByteRange(lower: 0, upper: headerLength - 1) else {
                    corrupt.append(key)
                    continue
                }
                let shouldVerifyHeader = manifest.isFullyCached
                    || manifest.isUserRetained
                    || manifest.cachedRanges.covers(headerRange)
                if shouldVerifyHeader {
                    do {
                        guard let data = try cache.cachedData(for: key, range: headerRange),
                              data.count == Int(headerLength) else {
                            corrupt.append(key)
                            continue
                        }
                        let allZero = data.allSatisfy { $0 == 0 }
                        if allZero && headerLength >= 16 {
                            corrupt.append(key)
                            continue
                        }
                    } catch {
                        corrupt.append(key)
                        continue
                    }
                }
            }

            return (targetList, corrupt)
        }.value

        let healthy = max(0, checkedManifests.count - corrupted.count)
        return CacheIntegrityReport(totalChecked: checkedManifests.count,
                                    healthyCount: healthy,
                                    corruptedKeys: corrupted)
    }

    /// 重新下载并补全损坏或残缺音轨的缺失片段。
    /// 纯离线模式下直接返回 0；损坏条目先清理再分块 Range 重下，所有磁盘 I/O 在后台执行。
    func healMissingFragments(for keys: [AudioCacheKey],
                              api: AsmrAPI?,
                              session: URLSession = AppNetworkSessions.defaultSession,
                              chunkBytes: Int64 = 2 * 1024 * 1024) async -> Int {
        guard !APIClient.isPureOfflineMode, !keys.isEmpty, let api else { return 0 }
        let effectiveChunkBytes = Swift.max(1, chunkBytes)
        let redirectDelegate = AudioCacheRedirectDelegate()
        var healedCount = 0

        for key in keys {
            if Task.isCancelled { break }
            let parts = key.hash.split(separator: "/")
            let fileID = parts.count == 2 ? String(parts[1]) : key.hash
            let streamURL = api.client.streamURL(workId: key.workId, fileId: fileID)

            markProtected(key)
            defer { unmarkProtected(key) }

            let plan = await Task.detached(priority: .utility) { [cache] () -> HealPlan in
                let manifest = try? cache.manifest(for: key)
                let wasUserRetained = manifest?.isUserRetained ?? false
                guard let manifest else {
                    return HealPlan(wasUserRetained: false,
                                    totalLength: nil,
                                    missingRanges: [],
                                    expectedEpoch: cache.currentWriteEpoch())
                }
                guard manifest.contentLength > 0,
                      let fullBounds = ByteRange(lower: 0, upper: manifest.contentLength - 1) else {
                    _ = try? cache.clearEntry(for: key)
                    return HealPlan(wasUserRetained: wasUserRetained,
                                    totalLength: nil,
                                    missingRanges: [],
                                    expectedEpoch: cache.currentWriteEpoch())
                }
                let missing = manifest.cachedRanges.gaps(within: fullBounds)
                let headerLength = Swift.min(manifest.contentLength, 32)
                let headerCorrupt: Bool = {
                    guard let headerRange = ByteRange(lower: 0, upper: headerLength - 1),
                          manifest.cachedRanges.covers(headerRange) else { return false }
                    guard let data = try? cache.cachedData(for: key, range: headerRange),
                          data.count == Int(headerLength) else { return true }
                    return headerLength >= 16 && data.allSatisfy { $0 == 0 }
                }()
                if missing.isEmpty || headerCorrupt {
                    _ = try? cache.clearEntry(for: key)
                    return HealPlan(wasUserRetained: wasUserRetained,
                                    totalLength: nil,
                                    missingRanges: [],
                                    expectedEpoch: cache.currentWriteEpoch())
                }
                return HealPlan(wasUserRetained: wasUserRetained,
                                totalLength: manifest.contentLength,
                                missingRanges: missing,
                                expectedEpoch: cache.currentWriteEpoch())
            }.value

            if Task.isCancelled { break }

            var resolvedTotalLength = plan.totalLength
            var missingRanges = plan.missingRanges
            var wroteAny = false
            var keyFailed = false

            // 无清单或已清理损坏条目：先发起首块 Range 请求重新探测总长并落盘首段数据
            if resolvedTotalLength == nil {
                guard let firstChunk = ByteRange(lower: 0, upper: effectiveChunkBytes - 1) else { continue }
                var probeReq = Self.makeHealRequest(url: streamURL, range: firstChunk)
                probeReq.timeoutInterval = 20
                do {
                    let activeSession = try AppNetworkSessions.shared.current(session)
                    let (data, resp) = try await activeSession.data(for: probeReq, delegate: redirectDelegate)
                    guard let http = resp as? HTTPURLResponse else { continue }
                    if http.statusCode == 206,
                       let rangeHeader = http.value(forHTTPHeaderField: "Content-Range"),
                       let parsed = AudioResourceHTTPPolicy.parseContentRange(rangeHeader),
                       parsed.contentLength > 0,
                       parsed.range.lower == 0,
                       let fullBounds = ByteRange(lower: 0, upper: parsed.contentLength - 1) {
                        let writtenUpper = Swift.min(parsed.range.upper, firstChunk.upper)
                        guard let writtenRange = ByteRange(lower: 0, upper: writtenUpper),
                              data.count >= Int(writtenRange.length) else { continue }
                        let payload = data.count == Int(writtenRange.length)
                            ? data
                            : data.subdata(in: 0..<Int(writtenRange.length))
                        try await Task.detached(priority: .utility) { [cache] in
                            try cache.writeRange(key: key,
                                                 contentLength: parsed.contentLength,
                                                 range: writtenRange,
                                                 data: payload,
                                                 expectedEpoch: plan.expectedEpoch)
                        }.value
                        wroteAny = true
                        resolvedTotalLength = parsed.contentLength
                        missingRanges = RangeSet([writtenRange]).gaps(within: fullBounds)
                    } else if http.statusCode == 200,
                              !data.isEmpty,
                              Int64(data.count) <= effectiveChunkBytes {
                        let expectedLen = http.expectedContentLength
                        if expectedLen > 0 && expectedLen != Int64(data.count) { continue }
                        let total = Int64(data.count)
                        guard let fullBounds = ByteRange(lower: 0, upper: total - 1) else { continue }
                        try await Task.detached(priority: .utility) { [cache] in
                            try cache.writeRange(key: key,
                                                 contentLength: total,
                                                 range: fullBounds,
                                                 data: data,
                                                 expectedEpoch: plan.expectedEpoch)
                        }.value
                        wroteAny = true
                        resolvedTotalLength = total
                        missingRanges = []
                    } else {
                        continue
                    }
                } catch {
                    continue
                }
            }

            guard let totalLength = resolvedTotalLength,
                  totalLength > 0,
                  let fullBounds = ByteRange(lower: 0, upper: totalLength - 1) else {
                continue
            }

            for missing in missingRanges {
                if Task.isCancelled || keyFailed { break }
                var cursor = missing.lower
                while cursor <= missing.upper {
                    if Task.isCancelled { keyFailed = true; break }
                    let (end, overflow) = cursor.addingReportingOverflow(effectiveChunkBytes - 1)
                    let upper = overflow ? missing.upper : Swift.min(missing.upper, end)
                    guard let chunk = ByteRange(lower: cursor, upper: upper) else {
                        keyFailed = true
                        break
                    }
                    var req = Self.makeHealRequest(url: streamURL, range: chunk)
                    req.timeoutInterval = 20

                    do {
                        let activeSession = try AppNetworkSessions.shared.current(session)
                        let (data, resp) = try await activeSession.data(for: req, delegate: redirectDelegate)
                        guard let http = resp as? HTTPURLResponse else {
                            keyFailed = true
                            break
                        }
                        if http.statusCode == 206 {
                            guard let rangeHeader = http.value(forHTTPHeaderField: "Content-Range"),
                                  let parsed = AudioResourceHTTPPolicy.parseContentRange(rangeHeader),
                                  parsed.contentLength == totalLength,
                                  parsed.range.lower <= chunk.lower,
                                  parsed.range.upper >= chunk.upper else {
                                keyFailed = true
                                break
                            }
                            let start = Int(chunk.lower - parsed.range.lower)
                            let count = Int(chunk.length)
                            guard start >= 0, count > 0, start + count <= data.count else {
                                keyFailed = true
                                break
                            }
                            let payload = (start == 0 && count == data.count)
                                ? data
                                : data.subdata(in: start..<(start + count))
                            try await Task.detached(priority: .utility) { [cache] in
                                try cache.writeRange(key: key,
                                                     contentLength: totalLength,
                                                     range: chunk,
                                                     data: payload,
                                                     expectedEpoch: plan.expectedEpoch)
                            }.value
                            wroteAny = true
                        } else if http.statusCode == 200,
                                  missing == fullBounds,
                                  cursor == fullBounds.lower,
                                  Int64(data.count) == totalLength {
                            try await Task.detached(priority: .utility) { [cache] in
                                try cache.writeRange(key: key,
                                                     contentLength: totalLength,
                                                     range: fullBounds,
                                                     data: data,
                                                     expectedEpoch: plan.expectedEpoch)
                            }.value
                            wroteAny = true
                            break
                        } else {
                            keyFailed = true
                            break
                        }
                    } catch {
                        keyFailed = true
                        break
                    }

                    if chunk.upper == missing.upper { break }
                    cursor = chunk.upper + 1
                }
            }

            if !keyFailed, !Task.isCancelled, wroteAny {
                if plan.wasUserRetained {
                    await Task.detached(priority: .utility) { [cache] in
                        try? cache.setUserRetained(key, retained: true)
                    }.value
                }
                healedCount += 1
            }
        }

        await Task.detached(priority: .utility) { [cache] in
            try? cache.reconcile()
        }.value
        return healedCount
    }

    private static func makeHealRequest(url: URL, range: ByteRange) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("bytes=\(range.lower)-\(range.upper)", forHTTPHeaderField: "Range")
        AudioCacheHTTPHeaders.apply(to: &req)
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        return req
    }

    /// 快照当前策略与保护集（跨 actor 边界传给 detached task，值拷贝安全）。
    private func captureSnapshot() -> MaintenanceSnapshot {
        MaintenanceSnapshot(capacity: settings.capacity,
                            retention: settings.retention,
                            protectedKeys: protectedKeys)
    }
}

/// 维护执行快照：跨 actor 传递的策略 + 保护集（值类型，Sendable）。
private struct MaintenanceSnapshot: Sendable {
    let capacity: AudioCacheCapacity
    let retention: AudioCacheRetention
    let protectedKeys: Set<AudioCacheKey>
}

/// 单条音轨修复计划：在后台读取清单与写入代次后传回执行层。
private struct HealPlan: Sendable {
    let wasUserRetained: Bool
    let totalLength: Int64?
    let missingRanges: [ByteRange]
    let expectedEpoch: UInt64
}
