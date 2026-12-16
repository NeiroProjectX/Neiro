import Foundation
import Observation

/// 声音打点与拾遗胶囊的独立本地存储库。
///
/// 采用独立 JSON 结构解耦 ModelContainer 存储，监听播放数据清理通知同步生命周期。
@Observable
@MainActor
final class SoundBookmarkStore {
    static let shared = SoundBookmarkStore()

    static let maximumEntries = 2_000
    static let maximumFileBytes = 16 * 1024 * 1024
    static let clearedNotification = Notification.Name("neiro.playbackDataCleared")

    private(set) var bookmarks: [SoundBookmark] = []
    private(set) var diagnostic: String?

    @ObservationIgnored private var fileURL: URL?
    @ObservationIgnored private let writeOperations: (Data, URL) throws -> Void
    @ObservationIgnored private var observerToken: NSObjectProtocol?

    private struct Envelope: Codable, Sendable {
        let version: Int
        let items: [SoundBookmark]
    }

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    init(directory: URL? = nil,
         writeOperations: ((Data, URL) throws -> Void)? = nil) {
        let resolved = directory ?? Self.defaultDirectory()
        self.fileURL = resolved?.appendingPathComponent("sound_bookmarks_v1.json", isDirectory: false)
        self.writeOperations = writeOperations ?? { data, url in
            try data.write(to: url, options: .atomic)
        }
        self.bookmarks = []
        if let fileURL {
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            let result = Self.readBookmarks(at: fileURL, decoder: decoder)
            self.bookmarks = result.items
            if let failure = result.failure { diagnostic = failure }
        }
        setupNotificationObserver()
    }

    /// 从磁盘重新加载书签与打点（供数据恢复后热更新）。
    func reloadFromDisk() {
        guard let fileURL else { return }
        let result = Self.readBookmarks(at: fileURL, decoder: decoder)
        self.bookmarks = result.items
        if let failure = result.failure { diagnostic = failure }
    }

    /// 切换账户时重定向声音打点存储目录并立即重载该账户的隔离数据。
    func switchDirectory(_ newDirectory: URL?) {
        let resolved = newDirectory ?? Self.defaultDirectory()
        let nextURL = resolved?.appendingPathComponent("sound_bookmarks_v1.json", isDirectory: false)
        if nextURL == fileURL {
            reloadFromDisk()
            return
        }
        fileURL = nextURL
        bookmarks = []
        diagnostic = nil
        guard let fileURL else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let result = Self.readBookmarks(at: fileURL, decoder: decoder)
        bookmarks = result.items
        if let failure = result.failure { diagnostic = failure }
    }

    deinit {
        if let observerToken {
            NotificationCenter.default.removeObserver(observerToken)
        }
    }

    nonisolated static func defaultDirectory() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("NeiroBookmarks", isDirectory: true)
    }

    // MARK: - 存储读写

    private struct ReadResult: Sendable {
        let items: [SoundBookmark]
        let failure: String?
    }

    private nonisolated static func readBookmarks(at url: URL, decoder: JSONDecoder) -> ReadResult {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ReadResult(items: [], failure: nil)
        }
        do {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            if let size = attributes?[.size] as? NSNumber, size.intValue > maximumFileBytes {
                return ReadResult(items: [], failure: "声音打点文件超出大小限制，已重置。")
            }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let envelope = try decoder.decode(Envelope.self, from: data)
            guard envelope.version == 1 else {
                return ReadResult(items: [], failure: "不支持的书签数据版本：\(envelope.version)")
            }
            return ReadResult(items: envelope.items, failure: nil)
        } catch {
            return ReadResult(items: [], failure: "读取声音打点失败：\(error.localizedDescription)")
        }
    }

    /// 从指定作用域目录同步读取打点收藏（供跨作用域迁移备份扫描）。
    nonisolated static func readBookmarks(inDirectory directory: URL) -> [SoundBookmark] {
        let url = directory.appendingPathComponent("sound_bookmarks_v1.json", isDirectory: false)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return readBookmarks(at: url, decoder: decoder).items
    }

    /// 同步将打点收藏写入指定作用域目录（供多作用域数据恢复）。
    @discardableResult
    nonisolated static func writeBookmarks(
        _ items: [SoundBookmark],
        toDirectory directory: URL,
        overwriteExisting: Bool
    ) -> Int {
        let url = directory.appendingPathComponent("sound_bookmarks_v1.json", isDirectory: false)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var targetItems = overwriteExisting ? [] : readBookmarks(at: url, decoder: decoder).items
        var existingIDs = Set(targetItems.map(\.id))
        var inserted = 0
        for item in items {
            guard !existingIDs.contains(item.id) else { continue }
            guard targetItems.count < maximumEntries else { break }
            let isDuplicateRange = targetItems.contains {
                $0.workID == item.workID &&
                $0.trackHash == item.trackHash &&
                abs($0.startMs - item.startMs) <= 500 &&
                (($0.endMs == nil && item.endMs == nil) ||
                 ($0.endMs != nil && item.endMs != nil && abs(($0.endMs ?? 0) - (item.endMs ?? 0)) <= 500))
            }
            guard !isDuplicateRange else { continue }
            targetItems.append(item)
            existingIDs.insert(item.id)
            inserted += 1
        }
        targetItems.sort { $0.createdAt > $1.createdAt }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let envelope = Envelope(version: 1, items: targetItems)
        if let data = try? encoder.encode(envelope), data.count <= maximumFileBytes {
            try? data.write(to: url, options: .atomic)
        }
        return inserted
    }

    private func persist() {
        guard let fileURL else { return }
        do {
            let envelope = Envelope(version: 1, items: bookmarks)
            let data = try encoder.encode(envelope)
            guard data.count <= Self.maximumFileBytes else {
                diagnostic = "书签数据已达存储上限，无法写入。"
                return
            }
            try writeOperations(data, fileURL)
            diagnostic = nil
        } catch {
            diagnostic = "保存声音打点失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 门禁判定

    /// 仅主站（asmr.one 官方及 100/200/300 镜像）有效音轨允许记录。
    func canRecord(track: AudioTrack) -> Bool {
        !track.mediaRoute.isExternal && track.sourceMount == nil && (track.workId ?? 0) > 0 && !(track.hash ?? "").isEmpty
    }

    // MARK: - 查询

    /// 查询某作品的所有打点与胶囊（按起始时间升序排列）。
    func bookmarks(forWorkID workID: Int) -> [SoundBookmark] {
        bookmarks.filter { $0.workID == workID }.sorted { $0.startMs < $1.startMs }
    }

    /// 查询某单轨的所有打点与胶囊（按起始时间升序排列）。
    func bookmarks(forWorkID workID: Int, trackHash: String) -> [SoundBookmark] {
        bookmarks.filter { $0.workID == workID && $0.trackHash == trackHash }.sorted { $0.startMs < $1.startMs }
    }

    /// 查询所有声音拾遗胶囊（按创建时间倒序）。
    func capsules() -> [SoundBookmark] {
        bookmarks.filter(\.isCapsule).sorted { $0.createdAt > $1.createdAt }
    }

    /// 查询所有整轨声音拾遗胶囊。
    func fullTrackCapsules() -> [SoundBookmark] {
        bookmarks.filter(\.isFullTrack).sorted { $0.createdAt > $1.createdAt }
    }

    // MARK: - 增删改

    /// 添加一条打点或胶囊。
    @discardableResult
    func add(_ item: SoundBookmark) -> Bool {
        // 排重：已存在同轨且相近区间（500ms 容差）时更新时间，置顶而不重复追加
        if let index = bookmarks.firstIndex(where: {
            $0.workID == item.workID &&
            $0.trackHash == item.trackHash &&
            abs($0.startMs - item.startMs) <= 500 &&
            (($0.endMs == nil && item.endMs == nil) || (abs(($0.endMs ?? 0) - (item.endMs ?? 0)) <= 500))
        }) {
            let existing = bookmarks[index]
            let updated = SoundBookmark(
                id: existing.id,
                workID: existing.workID,
                sourceID: existing.sourceID.isEmpty ? item.sourceID : existing.sourceID,
                workTitle: existing.workTitle.isEmpty ? item.workTitle : existing.workTitle,
                circleName: existing.circleName.isEmpty ? item.circleName : existing.circleName,
                trackHash: existing.trackHash,
                trackTitle: existing.trackTitle.isEmpty ? item.trackTitle : existing.trackTitle,
                trackDuration: existing.trackDuration > 0 ? existing.trackDuration : item.trackDuration,
                startMs: existing.startMs,
                endMs: existing.endMs,
                category: item.category,
                note: item.note.isEmpty ? existing.note : item.note,
                createdAt: Date()
            )
            bookmarks.remove(at: index)
            bookmarks.insert(updated, at: 0)
            persist()
            return true
        }

        guard bookmarks.count < Self.maximumEntries else {
            diagnostic = "打点收藏已达 \(Self.maximumEntries) 条上限，请先清理旧记录。"
            return false
        }
        bookmarks.insert(item, at: 0)
        persist()
        return true
    }

    /// 批量合并备份恢复的书签与打点，全部去重后再统一落盘一次。
    @discardableResult
    func mergeRestored(_ items: [SoundBookmark]) -> Int {
        guard !items.isEmpty else { return 0 }
        var existingIDs = Set(bookmarks.map(\.id))
        var inserted = 0
        for item in items {
            guard !existingIDs.contains(item.id) else { continue }
            guard bookmarks.count < Self.maximumEntries else {
                diagnostic = "打点收藏已达 \(Self.maximumEntries) 条上限，部分备份条目未导入。"
                break
            }
            let isDuplicateRange = bookmarks.contains {
                $0.workID == item.workID &&
                $0.trackHash == item.trackHash &&
                abs($0.startMs - item.startMs) <= 500 &&
                (($0.endMs == nil && item.endMs == nil) ||
                 ($0.endMs != nil && item.endMs != nil && abs(($0.endMs ?? 0) - (item.endMs ?? 0)) <= 500))
            }
            guard !isDuplicateRange else { continue }
            bookmarks.append(item)
            existingIDs.insert(item.id)
            inserted += 1
        }
        if inserted > 0 {
            bookmarks.sort { $0.createdAt > $1.createdAt }
            persist()
        }
        return inserted
    }

    /// 删除指定书签。
    func remove(id: UUID) {
        guard let index = bookmarks.firstIndex(where: { $0.id == id }) else { return }
        bookmarks.remove(at: index)
        persist()
    }

    /// 删除某作品的全部打点。
    func removeAll(forWorkID workID: Int) {
        let originalCount = bookmarks.count
        bookmarks.removeAll { $0.workID == workID }
        if bookmarks.count != originalCount {
            persist()
        }
    }

    /// 清空全部记录。
    func clearAll() {
        guard !bookmarks.isEmpty else { return }
        bookmarks.removeAll()
        persist()
    }

    /// 更新分类或备注。
    func updateBookmark(id: UUID, category: SoundBookmarkCategory, note: String) {
        guard let index = bookmarks.firstIndex(where: { $0.id == id }) else { return }
        bookmarks[index].category = category
        bookmarks[index].note = note
        persist()
    }

    // MARK: - 隐私清理联动

    private func setupNotificationObserver() {
        observerToken = NotificationCenter.default.addObserver(
            forName: Self.clearedNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let workID = note.userInfo?["workID"] as? Int {
                    self.removeAll(forWorkID: workID)
                } else {
                    self.clearAll()
                }
            }
        }
    }
}
