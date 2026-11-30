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

    private init() {}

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
        for key in keys {
            let identifier = key.stableIdentifier
            inFlightKeys[workID, default: []].insert(identifier)
            if fractions[identifier] == nil, !readyKeys.contains(identifier) {
                fractions[identifier] = 0
            }
        }
        activeWorkIDs.insert(workID)
    }

    /// 清理批次中因中途取消或中止未完成的排队标记，恢复为未在册。
    func cleanupUnfinished(keys: [AudioCacheKey], workID: Int) {
        for key in keys {
            let identifier = key.stableIdentifier
            guard !readyKeys.contains(identifier) else { continue }
            inFlightKeys[workID]?.remove(identifier)
            if fractions[identifier] == 0 {
                fractions.removeValue(forKey: identifier)
            }
        }
        if inFlightKeys[workID]?.isEmpty == true {
            inFlightKeys.removeValue(forKey: workID)
            activeWorkIDs.remove(workID)
        }
    }

    /// 标记单轨进入缓存；若传入已缓存初值，则优先以此为基线，避免断点续传时进度数字突变为 0。
    func begin(key: AudioCacheKey, workID: Int, initialFraction: Double? = nil) {
        let identifier = key.stableIdentifier
        let isNew = inFlightKeys[workID, default: []].insert(identifier).inserted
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
