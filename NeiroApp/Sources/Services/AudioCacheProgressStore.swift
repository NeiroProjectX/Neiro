import Foundation
import Observation

// MARK: - 跨页面缓存进度发布源

/// 单轨缓存进度的跨页面发布源：预取协调器写入，文件行与展柜只读。
/// 键统一用 `AudioCacheKey.stableIdentifier`，避免逐行重复构造 key。
@MainActor
@Observable
final class AudioCacheProgressStore {
    static let shared = AudioCacheProgressStore()

    /// 单轨进度 0…1；已完整缓存的轨为 1。
    private(set) var fractions: [String: Double] = [:]
    /// 已完整缓存的单轨标识；供行内 O(1) 判定，替代逐行同步查盘。
    private(set) var readyKeys: Set<String> = []
    /// 正在缓存的作品；展柜据此显示顶部合计行。
    private(set) var activeWorkIDs: Set<Int> = []

    /// 进行中轨按作品分组：`begin`/`finish` 的成员真源，不参与 UI 观察。
    @ObservationIgnored private var inFlightKeys: [Int: Set<String>] = [:]
    /// 按作品递增的缓存生命周期代次，防止滞后的异步取消清理误伤用户重开的缓存会话。
    @ObservationIgnored private var workGenerations: [Int: UInt64] = [:]

    private init() {}

    func generation(for workID: Int) -> UInt64 {
        workGenerations[workID] ?? 0
    }

    // MARK: - 读取

    /// 单轨进度；nil 表示未开始或未知。
    func fraction(for key: AudioCacheKey) -> Double? {
        fractions[key.stableIdentifier]
    }

    /// 单轨是否已完整缓存。
    func isReady(_ key: AudioCacheKey) -> Bool {
        readyKeys.contains(key.stableIdentifier)
    }

    /// 作品是否正在缓存。
    func isActive(workID: Int) -> Bool {
        activeWorkIDs.contains(workID)
    }

    // MARK: - 批量对账

    /// 批量对账结果：进页或缓存结束后由后台扫描发布，替换就绪与在册快照。
    /// `scopedWorkIDs` 非 nil 时只替换这些作品的键，范围外条目原样保留；nil 保持全量替换语义。
    /// 进行中轨的实时进度与其所属作品并入快照，避免对账把行内进度条抹掉。
    func publish(ready: Set<String>, active: Set<Int>, scopedWorkIDs: Set<Int>? = nil) {
        // 范围裁剪先于快照构建：范围外就绪键不参与替换，避免窄范围对账抹掉其他作品的标记。
        let scopedReady = scopedWorkIDs.map { scope in
            ready.filter { Self.belongs($0, to: scope) }
        } ?? ready
        var snapshot: [String: Double] = [:]
        for identifier in scopedReady {
            snapshot[identifier] = 1
        }
        for group in inFlightKeys.values {
            for identifier in group where snapshot[identifier] == nil {
                if let live = fractions[identifier] {
                    snapshot[identifier] = live
                }
            }
        }
        var nextReady = scopedReady
        if let scope = scopedWorkIDs {
            // 范围外条目原样保留：已完成值取旧快照，进行中值已由上面并入。
            for (identifier, value) in fractions where !Self.belongs(identifier, to: scope) {
                if snapshot[identifier] == nil { snapshot[identifier] = value }
            }
            for identifier in readyKeys where !Self.belongs(identifier, to: scope) {
                nextReady.insert(identifier)
            }
        }
        fractions = snapshot
        readyKeys = nextReady
        activeWorkIDs = active.union(inFlightKeys.keys)
    }

    /// 判定标识符是否属于给定作品集合。标识符为 `"workId/hash"`，hash 可含 `/`，
    /// 故只取首个分隔符前的前缀解析 workId；前缀非法时按不属于任何范围处理。
    private static func belongs(_ identifier: String, to workIDs: Set<Int>) -> Bool {
        guard let separator = identifier.firstIndex(of: "/"),
              let workID = Int(identifier[identifier.startIndex..<separator]) else { return false }
        return workIDs.contains(workID)
    }

    // MARK: - 增量写入

    /// 批量预登记排队音轨，使其在下载前立即显示 0 进度条，避免多选时仅首轨有反馈。
    func enqueue(keys: [AudioCacheKey], workID: Int) {
        workGenerations[workID, default: 0] &+= 1
        var hasPending = false
        for key in keys {
            let identifier = key.stableIdentifier
            guard !readyKeys.contains(identifier) else { continue }
            inFlightKeys[workID, default: []].insert(identifier)
            hasPending = true
            if fractions[identifier] == nil {
                fractions[identifier] = 0
            }
        }
        if hasPending {
            activeWorkIDs.insert(workID)
        }
    }

    /// 清理批次中因中途取消或中止未完成的排队标记，恢复为未在册。
    func cleanupUnfinished(keys: [AudioCacheKey], workID: Int) {
        for key in keys {
            let identifier = key.stableIdentifier
            // 已就绪键也必须从进行中集合移出，防止部分完成的批次把作品永久卡在 activeWorkIDs。
            inFlightKeys[workID]?.remove(identifier)
            guard !readyKeys.contains(identifier) else { continue }
            if fractions[identifier] == 0 {
                fractions.removeValue(forKey: identifier)
            }
        }
        if inFlightKeys[workID]?.isEmpty == true {
            inFlightKeys.removeValue(forKey: workID)
            activeWorkIDs.remove(workID)
        }
    }

    /// 启动时从持久化后台下载队列恢复正在进行中的进度映射，保持 UI 进度条衔接。
    func restoreActive(fractions restoredFractions: [String: Double], inFlightByWork: [Int: Set<String>]) {
        for (workID, identifiers) in inFlightByWork where !identifiers.isEmpty {
            let pending = identifiers.filter { !readyKeys.contains($0) }
            guard !pending.isEmpty else { continue }
            inFlightKeys[workID, default: []].formUnion(pending)
            activeWorkIDs.insert(workID)
            for identifier in pending {
                if let fraction = restoredFractions[identifier], fraction.isFinite {
                    fractions[identifier] = Swift.min(Swift.max(fraction, 0), 1)
                } else if fractions[identifier] == nil {
                    fractions[identifier] = 0
                }
            }
        }
    }

    /// 标记单轨进入缓存；若传入已缓存初值，则优先以此为基线，避免断点续传时进度数字突变为 0。
    func begin(key: AudioCacheKey, workID: Int, initialFraction: Double? = nil) {
        let identifier = key.stableIdentifier
        let isNew = inFlightKeys[workID, default: []].insert(identifier).inserted
        if isNew {
            workGenerations[workID, default: 0] &+= 1
        }
        if fractions[identifier] == nil {
            fractions[identifier] = initialFraction ?? 0
        } else if let initial = initialFraction, (fractions[identifier] ?? 0) < initial {
            fractions[identifier] = initial
        }
        guard isNew else { return }
        activeWorkIDs.insert(workID)
    }

    /// 更新单轨进度；入参夹紧到 0…1。
    func advance(key: AudioCacheKey, fraction: Double) {
        // 非有限值（NaN/∞）统一收敛为 0，避免非法宽度进入 SwiftUI 布局。
        let clamped = fraction.isFinite ? Swift.min(Swift.max(fraction, 0), 1) : 0
        fractions[key.stableIdentifier] = clamped
    }

    /// 结束单轨：完整则置 1 并计入就绪，未完整只保留已记录进度。
    /// 作品内已无进行中轨时移出在册作品。
    func finish(key: AudioCacheKey, workID: Int, complete: Bool) {
        let identifier = key.stableIdentifier
        if complete {
            fractions[identifier] = 1
            readyKeys.insert(identifier)
        }
        guard let group = inFlightKeys[workID] else { return }
        var remaining = group
        remaining.remove(identifier)
        if remaining.isEmpty {
            inFlightKeys.removeValue(forKey: workID)
            activeWorkIDs.remove(workID)
        } else {
            inFlightKeys[workID] = remaining
        }
    }

    /// 取消作品全部在途缓存标记：清理尚未写盘的排队项并移出活跃列表，供 UI 取消按钮即时响应。
    func cancelWork(workID: Int) {
        workGenerations[workID, default: 0] &+= 1
        if let group = inFlightKeys.removeValue(forKey: workID) {
            for identifier in group where !readyKeys.contains(identifier) {
                if fractions[identifier] == 0 {
                    fractions.removeValue(forKey: identifier)
                }
            }
        }
        activeWorkIDs.remove(workID)
    }

    /// 取消作品全部在途缓存并修剪尚无已缓存字节的未完成条目，同时给出浅/深色自适应提示。
    static func cancelCaching(
        workID: Int,
        coordinator: AudioPrefetchCoordinator?,
        diskCache: AudioDiskCache?
    ) {
        shared.cancelWork(workID: workID)
        let cancelGeneration = shared.generation(for: workID)
        ClipboardFeedback.showToast(message: NeiroLocalization.string("已取消缓存"))

        Task {
            await coordinator?.cancel(workID: workID)
            guard shared.generation(for: workID) == cancelGeneration else { return }
            // 等待在途任务退出后再二次清理活跃状态，防止临界区内的 `begin` 重新入册。
            shared.cancelWork(workID: workID)
            let postCleanupGeneration = shared.generation(for: workID)
            let latestSnapshot = CachedWorkMetadataStore.shared.snapshot(for: workID)
            let targetHashes = latestSnapshot?.tracks.compactMap { hash, track -> String? in
                guard !track.isComplete, (track.progress ?? 0) <= 0 else { return nil }
                return hash
            } ?? []
            guard !targetHashes.isEmpty else { return }
            let emptyHashes: [String]
            if let diskCache {
                emptyHashes = await Task.detached(priority: .utility) {
                    targetHashes.filter { hash in
                        guard let key = AudioCacheKey(workId: workID, hash: hash),
                              let manifest = try? diskCache.manifest(for: key) else {
                            return true
                        }
                        return manifest.cachedBytes <= 0 && !manifest.isFullyCached
                    }
                }.value
            } else {
                emptyHashes = targetHashes
            }
            guard shared.generation(for: workID) == postCleanupGeneration else { return }
            if !emptyHashes.isEmpty {
                CachedWorkMetadataStore.shared.removeTracks(workID: workID, hashes: emptyHashes)
            }
        }
    }

    /// 删除作品或清空缓存后同步：移除进度与就绪标记，并清理对应在册状态。
    func remove(keys: [AudioCacheKey]) {
        for key in keys {
            let identifier = key.stableIdentifier
            fractions.removeValue(forKey: identifier)
            readyKeys.remove(identifier)
            guard var group = inFlightKeys[key.workId] else { continue }
            group.remove(identifier)
            if group.isEmpty {
                inFlightKeys.removeValue(forKey: key.workId)
                activeWorkIDs.remove(key.workId)
            } else {
                inFlightKeys[key.workId] = group
            }
        }
    }
}
