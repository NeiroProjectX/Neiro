import Foundation
import Observation

/// 管理声海拾遗最近试听/跳过的作品足迹。
/// 最多保留 15 部作品，按时间倒序排重，独立 JSON 持久化。
@MainActor @Observable
final class FootprintsStore {
    static let shared = FootprintsStore(observeClearNotifications: true)

    static let maxCapacity = 15

    private(set) var footprints: [Work] = []

    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private var observerToken: NSObjectProtocol?
    @ObservationIgnored private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()
    @ObservationIgnored private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        return d
    }()

    init(directory: URL? = nil, observeClearNotifications: Bool = false) {
        let resolved = directory ?? Self.defaultDirectory()
        self.fileURL = resolved?.appendingPathComponent("discovery_footprints.json", isDirectory: false)
        if let fileURL {
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            self.footprints = Self.loadEntries(at: fileURL, decoder: decoder)
        } else {
            self.footprints = []
        }
        if observeClearNotifications {
            setupNotificationObserver()
        }
    }

    deinit {
        if let observerToken {
            NotificationCenter.default.removeObserver(observerToken)
        }
    }

    private static func defaultDirectory() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("NeiroDiscovery", isDirectory: true)
    }

    /// 记录一部试听或跳过的作品：按时间倒序排重并截断至上限 15 部。
    func record(work: Work) {
        // 先移除已有同 ID 记录（排重）
        footprints.removeAll { $0.id == work.id }
        // 插入到最前（倒序最新）
        footprints.insert(work, at: 0)
        // 最多保留 15 部作品
        if footprints.count > Self.maxCapacity {
            footprints = Array(footprints.prefix(Self.maxCapacity))
        }
        persist()
    }

    /// 移除单部作品记录
    func remove(workID: Int) {
        let originalCount = footprints.count
        footprints.removeAll { $0.id == workID }
        if footprints.count != originalCount {
            persist()
        }
    }

    /// 清空所有足迹记录
    func clear() {
        footprints.removeAll()
        persist()
    }

    /// 重新从磁盘载入足迹数据（供备份恢复后热更新）
    func reloadFromDisk() {
        guard let fileURL else { return }
        self.footprints = Self.loadEntries(at: fileURL, decoder: decoder)
    }

    /// 直接批量设置足迹（供数据恢复）
    func restoreFootprints(_ list: [Work]) {
        self.footprints = Array(list.prefix(Self.maxCapacity))
        persist()
    }

    private func setupNotificationObserver() {
        observerToken = NotificationCenter.default.addObserver(
            forName: WorkMetadataSnapshotStore.clearedNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let workID = note.userInfo?["workID"] as? Int {
                    self.remove(workID: workID)
                } else {
                    self.clear()
                }
            }
        }
    }

    private func persist() {
        guard let fileURL else { return }
        let current = footprints
        let enc = encoder
        Task.detached(priority: .utility) {
            if let data = try? enc.encode(current) {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }

    private static func loadEntries(at url: URL, decoder: JSONDecoder) -> [Work] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let data = try? Data(contentsOf: url) else { return [] }
        guard let decoded = try? decoder.decode([Work].self, from: data) else { return [] }
        return Array(decoded.prefix(maxCapacity))
    }
}
