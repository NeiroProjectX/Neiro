import Foundation

/// 单条音轨的缓存落库元数据；仅在字节数已知时提供，供聚合容量与写库使用。
struct WorkCacheEntryMetadata: Equatable {
    let title: String
    /// 时长，单位为秒；未知时为 nil。
    let duration: Double?
    /// 单轨字节数，来自 `TrackNode.size`；未知时为 nil。
    let size: Int?
}

/// 单个作品的离线缓存选择状态机。
///
/// `selectedHashes` 只存 trim 后非空的 hash 字符串，作品一致性由调用方通过 `AudioCacheKey(workId:hash:)` 保证；
/// 文件夹节点也可能带 hash，因此选择身份只取音频节点自身的 hash。
struct WorkCacheSelectionState {
    let workID: Int
    private(set) var selectedHashes: Set<String> = []
    /// 锁定保留：勾选后缓存内容在容量与保留期清理中优先保留。
    var pinned: Bool = false
    /// 已选 hash 到落库元数据的映射；取消选择的条目保留，供再次选中时复用。
    private var metadataByHash: [String: WorkCacheEntryMetadata] = [:]

    init(workID: Int) {
        self.workID = workID
    }

    // MARK: - 元数据

    func metadata(forHash hash: String) -> WorkCacheEntryMetadata? {
        metadataByHash[hash]
    }

    func title(forHash hash: String) -> String? {
        metadataByHash[hash]?.title
    }

    func isSelected(hash: String) -> Bool {
        guard let hash = Self.normalizedHash(hash) else { return false }
        return selectedHashes.contains(hash)
    }

    // MARK: - 选择

    /// 单条 hash 选择取反；切换作品或目录不会清空已选集合。非法 hash 不入册，与 `selectedKeys()` 判据一致。
    mutating func toggle(hash: String) {
        guard let hash = Self.normalizedHash(hash) else { return }
        if selectedHashes.contains(hash) {
            selectedHashes.remove(hash)
        } else {
            selectedHashes.insert(hash)
        }
    }

    mutating func toggle(node: TrackNode) {
        if node.isFolder {
            toggle(folder: node)
            return
        }
        guard node.isAudio, let hash = Self.normalizedHash(node.hash) else { return }
        record(node, hash: hash)
        toggle(hash: hash)
    }

    /// 文件夹级联：其下全部音频均已选中时整体取消，否则整体选中。
    private mutating func toggle(folder: TrackNode) {
        let audios = folder.flattenAudio()
        guard !audios.isEmpty else { return }
        let hashes = Self.hashes(of: audios)
        guard !hashes.isEmpty else { return }
        if hashes.allSatisfy({ selectedHashes.contains($0) }) {
            selectedHashes.subtract(hashes)
        } else {
            selectedHashes.formUnion(hashes)
        }
    }

    /// 目录切换只改变当前渲染集合，状态由父视图持有，故此处不清空选择。
    mutating func clear() {
        selectedHashes.removeAll()
    }

    // MARK: - 聚合

    var selectedCount: Int { selectedHashes.count }

    /// 已选总字节；累加溢出时饱和到 `Int64.max`。
    var selectedTotalBytes: Int64 {
        var total: Int64 = 0
        for hash in selectedHashes {
            guard let size = metadataByHash[hash]?.size, size > 0 else { continue }
            let (sum, overflow) = total.addingReportingOverflow(Int64(size))
            total = overflow ? Int64.max : sum
        }
        return total
    }

    /// 已选缓存身份；workId 或 hash 不合法时由 `AudioCacheKey` 过滤掉。
    func selectedKeys() -> [AudioCacheKey] {
        selectedHashes.compactMap { AudioCacheKey(workId: workID, hash: $0) }
    }

    // MARK: - 内部

    private mutating func record(_ node: TrackNode, hash: String) {
        metadataByHash[hash] = WorkCacheEntryMetadata(
            title: node.title,
            duration: node.duration,
            size: node.size
        )
    }

    private static func hashes(of nodes: [TrackNode]) -> Set<String> {
        Set(nodes.compactMap { normalizedHash($0.hash) })
    }

    /// 选择身份判据：hash 去首尾空白后必须非空，与 `AudioCacheKey(workId:hash:)` 一致。
    private static func normalizedHash(_ hash: String?) -> String? {
        guard let trimmed = hash?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
