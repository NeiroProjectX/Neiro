import Foundation

/// 原子文件是待命状态的唯一写入源；旧存储仅在迁移时读取。
@MainActor
final class StandbyQueueStore {
    static let trackKey = "neiro.standby.track.v1"
    static let queueKey = "neiro.standby.queue.v2"
    static let legacyQueueKey = "neiro.standby.queue"
    private static let legacyTrackKey = "neiro.player.standbyTrack"

    private let directory: URL
    private let legacyCacheDirectory: URL?
    private let defaults: UserDefaults
    private let enableLegacyFallback: Bool
    private var observerToken: NSObjectProtocol?
    private var fileURL: URL { directory.appendingPathComponent("neiro_standby_queue_v3.json") }

    init(directory: URL, defaults: UserDefaults, legacyCacheDirectory: URL? = nil,
         observeClearNotifications: Bool = false, enableLegacyFallback: Bool = true) {
        self.directory = directory
        self.defaults = defaults
        self.legacyCacheDirectory = legacyCacheDirectory
        self.enableLegacyFallback = enableLegacyFallback
        if observeClearNotifications {
            setupNotificationObserver()
        }
    }

    deinit {
        if let observerToken {
            NotificationCenter.default.removeObserver(observerToken)
        }
    }

    static func production(directory: URL? = nil, enableLegacyFallback: Bool = true) -> StandbyQueueStore {
        StandbyQueueStore(
            directory: directory ?? URL.applicationSupportDirectory,
            defaults: .standard,
            legacyCacheDirectory: enableLegacyFallback ? URL.cachesDirectory : nil,
            observeClearNotifications: true,
            enableLegacyFallback: enableLegacyFallback
        )
    }

    func load() throws -> StandbyQueueSnapshot? {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let snapshot = try JSONDecoder().decode(StandbyQueueSnapshot.self, from: Data(contentsOf: fileURL))
            try validate(snapshot)
            return snapshot
        }
        guard enableLegacyFallback else { return nil }
        for source in legacySources {
            let data: Data?
            switch source {
            case .file(let url):
                if FileManager.default.fileExists(atPath: url.path) { data = try Data(contentsOf: url) }
                else { data = nil }
            case .defaults(let key): data = defaults.data(forKey: key)
            }
            guard let data else { continue }
            let snapshot = try JSONDecoder().decode(StandbyQueueSnapshot.self, from: data)
            try validate(snapshot)
            try save(snapshot)
            return snapshot
        }
        if let data = defaults.data(forKey: Self.trackKey) ?? defaults.data(forKey: Self.legacyTrackKey) {
            let track = try JSONDecoder().decode(StandbyTrackSnapshot.self, from: data)
            let snapshot = StandbyQueueSnapshot(tracks: [track], currentIndex: 0,
                                               position: track.position ?? 0, queueIsComplete: false)
            try save(snapshot)
            return snapshot
        }
        return nil
    }

    func save(_ snapshot: StandbyQueueSnapshot) throws {
        try validate(snapshot)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: fileURL, options: .atomic)
        try discardLegacy()
    }

    func clear(workID: Int? = nil) throws {
        guard let workID else {
            // 先清旧源，避免中途失败后从旧存储重新迁移。
            try discardLegacy()
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
            return
        }
        guard let snapshot = try load() else { return }
        if snapshot.tracks[snapshot.currentIndex].workId == workID {
            try clear()
            return
        }
        let retained = snapshot.tracks.enumerated().filter { $0.element.workId != workID }
        guard retained.count != snapshot.tracks.count else { return }
        guard let index = retained.firstIndex(where: { $0.offset == snapshot.currentIndex }) else {
            try clear()
            return
        }
        try save(StandbyQueueSnapshot(tracks: retained.map(\.element), currentIndex: index,
                                      position: snapshot.position, queueIsComplete: snapshot.queueIsComplete))
    }

    private enum LegacySource { case file(URL), defaults(String) }

    private var legacySources: [LegacySource] {
        var sources: [LegacySource] = [.file(directory.appendingPathComponent("neiro_standby_queue_v2.json")),
                                       .defaults(Self.queueKey)]
        if let legacyCacheDirectory {
            sources.append(.file(legacyCacheDirectory.appendingPathComponent("neiro_standby_queue_v2.json")))
        }
        sources += [.defaults(Self.legacyQueueKey), .defaults("neiro.standby.queue.v1")]
        if let legacyCacheDirectory {
            sources.append(.file(legacyCacheDirectory.appendingPathComponent("neiro_standby_queue.json")))
        }
        return sources
    }

    private var legacyFiles: [URL] {
        var seen = Set<URL>()
        return legacySources.compactMap { source -> URL? in
            guard case .file(let url) = source, seen.insert(url).inserted else { return nil }
            return url
        }
    }

    private func discardLegacy() throws {
        guard enableLegacyFallback else { return }
        for url in legacyFiles where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        for key in [Self.trackKey, Self.queueKey, Self.legacyQueueKey, "neiro.standby.queue.v1", Self.legacyTrackKey] {
            defaults.removeObject(forKey: key)
        }
    }

    private func setupNotificationObserver() {
        observerToken = NotificationCenter.default.addObserver(
            forName: WorkMetadataSnapshotStore.clearedNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                try? self.clear(workID: note.userInfo?["workID"] as? Int)
            }
        }
    }

    private func validate(_ snapshot: StandbyQueueSnapshot) throws {
        guard !snapshot.tracks.isEmpty, snapshot.tracks.indices.contains(snapshot.currentIndex),
              snapshot.position.isFinite, snapshot.position >= 0,
              snapshot.tracks.allSatisfy({ !$0.id.isEmpty && ($0.duration.map { $0.isFinite && $0 >= 0 } ?? true) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    /// 从指定隔离作用域目录读取已保存的待命队列快照，供全量备份使用。
    nonisolated static func readSnapshot(inDirectory directory: URL) -> StandbyQueueSnapshot? {
        let targetURL = directory.appendingPathComponent("neiro_standby_queue_v3.json", isDirectory: false)
        guard FileManager.default.fileExists(atPath: targetURL.path),
              let data = try? Data(contentsOf: targetURL),
              let snapshot = try? JSONDecoder().decode(StandbyQueueSnapshot.self, from: data),
              !snapshot.tracks.isEmpty,
              snapshot.tracks.indices.contains(snapshot.currentIndex),
              snapshot.position.isFinite,
              snapshot.position >= 0 else {
            return nil
        }
        return snapshot
    }

    /// 将备份中的待命队列快照写入指定隔离作用域目录；覆盖模式且快照为空时清理旧文件。
    nonisolated static func writeSnapshot(
        _ snapshot: StandbyQueueSnapshot?,
        toDirectory directory: URL,
        overwriteExisting: Bool
    ) {
        let fm = FileManager.default
        let targetURL = directory.appendingPathComponent("neiro_standby_queue_v3.json", isDirectory: false)
        guard let snapshot,
              !snapshot.tracks.isEmpty,
              snapshot.tracks.indices.contains(snapshot.currentIndex),
              snapshot.position.isFinite,
              snapshot.position >= 0 else {
            if overwriteExisting, fm.fileExists(atPath: targetURL.path) {
                try? fm.removeItem(at: targetURL)
            }
            return
        }
        if !overwriteExisting, fm.fileExists(atPath: targetURL.path) {
            return
        }
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: targetURL, options: .atomic)
        }
    }
}
