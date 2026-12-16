import Foundation
import Observation

/// 管理声海拾遗最近试听/跳过的作品足迹。
/// 最多保留 15 部作品，按时间倒序排重，独立 JSON 持久化。
@MainActor @Observable
final class FootprintsStore {
    static let shared = FootprintsStore(observeClearNotifications: true)

    static let maxCapacity = 15

    private(set) var footprints: [Work] = []

    @ObservationIgnored private var fileURL: URL?
    @ObservationIgnored private var observerToken: NSObjectProtocol?
    @ObservationIgnored private var persistGeneration: UInt64 = 0
    @ObservationIgnored private var persistTask: Task<Void, Never>?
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
        footprints.removeAll { $0.id == work.id }
        footprints.insert(work, at: 0)
        if footprints.count > Self.maxCapacity {
            footprints = Array(footprints.prefix(Self.maxCapacity))
        }
        persist()
    }

    func remove(workID: Int) {
        let originalCount = footprints.count
        footprints.removeAll { $0.id == workID }
        if footprints.count != originalCount {
            persist()
        }
    }

    func clear() {
        footprints.removeAll()
        persist()
    }

    /// 重新从磁盘载入足迹数据（供备份恢复后热更新）
    func reloadFromDisk() {
        guard let fileURL else { return }
        self.footprints = Self.loadEntries(at: fileURL, decoder: decoder)
    }

    /// 切换账户时重定向声海拾遗足迹文件目录并重载。
    func switchDirectory(_ newDirectory: URL?) {
        let resolved = newDirectory ?? Self.defaultDirectory()
        let nextURL = resolved?.appendingPathComponent("discovery_footprints.json", isDirectory: false)
        if nextURL == fileURL {
            reloadFromDisk()
            return
        }
        fileURL = nextURL
        footprints = []
        guard let fileURL else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        footprints = Self.loadEntries(at: fileURL, decoder: decoder)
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
        persistGeneration &+= 1
        let targetGeneration = persistGeneration
        let previousTask = persistTask
        persistTask = Task.detached(priority: .utility) { [weak self] in
            if let previousTask { await previousTask.value }
            let isLatest = await MainActor.run { [weak self] in
                self?.persistGeneration == targetGeneration
            }
            guard isLatest else { return }
            if let data = try? enc.encode(current) {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }

    private nonisolated static func loadEntries(at url: URL, decoder: JSONDecoder) -> [Work] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let data = try? Data(contentsOf: url) else { return [] }
        guard let decoded = try? decoder.decode([Work].self, from: data) else { return [] }
        return Array(decoded.prefix(maxCapacity))
    }

    /// 从指定作用域目录同步读取足迹记录（供跨作用域迁移备份扫描）。
    nonisolated static func readFootprints(inDirectory directory: URL) -> [Work] {
        let url = directory.appendingPathComponent("discovery_footprints.json", isDirectory: false)
        return loadEntries(at: url, decoder: JSONDecoder())
    }

    /// 同步将足迹记录写入指定作用域目录（供多作用域数据恢复，不依赖异步任务生命周期）。
    nonisolated static func writeFootprints(_ list: [Work], toDirectory directory: URL) {
        let url = directory.appendingPathComponent("discovery_footprints.json", isDirectory: false)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let clamped = Array(list.prefix(maxCapacity))
        if let data = try? encoder.encode(clamped) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
