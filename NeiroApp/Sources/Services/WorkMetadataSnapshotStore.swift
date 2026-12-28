import Foundation
import Observation

/// 主站作品画像元数据的本地 JSONL 快照存储（标签、声优与社团），仅记录主站作品。
@Observable
@MainActor
final class WorkMetadataSnapshotStore {
    static let shared = WorkMetadataSnapshotStore(observeClearNotifications: true)

    /// 与播放数据清理通知对齐：全量清理时不带 `workID` 键。
    static let clearedNotification = Notification.Name("neiro.playbackDataCleared")

    nonisolated static let maximumEntries = 8_000
    nonisolated static let currentLineVersion = 1
    nonisolated static let maximumFileBytes = 32 * 1024 * 1024
    nonisolated static let maximumStaleDays = 180

    private(set) var diagnostic: String?

    @ObservationIgnored private var entries: [Int: WorkTasteMetadata]
    @ObservationIgnored private var fileURL: URL?
    @ObservationIgnored private let writeOperations: (Data, URL) throws -> Void
    @ObservationIgnored private var isDirty = false
    /// 只读降级标记；文件异常时置位以避免覆写磁盘文件。
    @ObservationIgnored private var isReadOnly = false
    @ObservationIgnored private var observerToken: NSObjectProtocol?

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        // JSONL 每行独立，这里不做美化，避免把单条记录撑成多行。
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// - Parameters:
    ///   - directory: 存储目录；`nil` 时使用 `Application Support/NeiroWorkMetadata`。
    ///   - writeOperations: 原子写入注入点，默认 `Data.write(options: .atomic)`。
    ///   - observeClearNotifications: 是否监听全局播放数据清理通知，默认仅 `shared` 开启以保持测试隔离。
    init(directory: URL? = nil,
         writeOperations: ((Data, URL) throws -> Void)? = nil,
         observeClearNotifications: Bool = false) {
        let resolved = directory ?? Self.defaultDirectory()
        self.fileURL = resolved?.appendingPathComponent("work_metadata_v1.jsonl", isDirectory: false)
        self.writeOperations = writeOperations ?? { data, url in
            try data.write(to: url, options: .atomic)
        }
        self.entries = [:]
        if let fileURL {
            // 目录创建失败时读取返回空，写入将在首次落盘时记录诊断。
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            let result = Self.readEntries(at: fileURL, decoder: decoder)
            if let loaded = result.entries {
                entries = loaded
            } else {
                // 读不出来时保持空表 + 只读：界面按"暂无画像"渲染，但磁盘文件原封不动。
                entries = [:]
                isReadOnly = true
            }
            if let failure = result.failure { diagnostic = failure }
        } else {
            diagnostic = "无法解析应用支持目录，作品画像缓存已禁用。"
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

    nonisolated static func defaultDirectory() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("NeiroWorkMetadata", isDirectory: true)
    }

    // MARK: - 读取

    private struct ReadResult: Sendable {
        /// `nil` 表示文件存在但无法安全读取：调用方必须保持只读，**不得**用空表覆盖。
        let entries: [Int: WorkTasteMetadata]?
        let failure: String?
    }

    /// 逐行解析；坏行跳过并累计计数，不阻断其余条目。
    private nonisolated static func readEntries(at url: URL, decoder: JSONDecoder) -> ReadResult {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ReadResult(entries: [:], failure: nil)
        }
        do {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            if let size = attributes?[.size] as? NSNumber,
               size.intValue > maximumFileBytes {
                // 文件超限时返回 nil 进入只读降级，避免覆盖磁盘文件。
                return ReadResult(entries: nil,
                                  failure: "作品画像缓存超过可读取大小（\(size.intValue) 字节）。"
                                    + "已停止读写以保护原有数据，请导出后清理。")
            }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            return ReadResult(entries: decodeLines(data, decoder: decoder), failure: nil)
        } catch {
            return ReadResult(entries: [:],
                              failure: "读取作品画像缓存失败：\(error.localizedDescription)")
        }
    }

    /// 行信封包装类型，包含版本号与负载。
    private struct LineEnvelope: Codable, Sendable {
        let v: Int
        let payload: WorkTasteMetadata
    }

    private nonisolated static func decodeLines(_ data: Data, decoder: JSONDecoder) -> [Int: WorkTasteMetadata] {
        var result: [Int: WorkTasteMetadata] = [:]
        for line in data.split(separator: 0x0A) where !line.isEmpty {
            let record: WorkTasteMetadata?
            if let envelope = try? decoder.decode(LineEnvelope.self, from: Data(line)) {
                // 跳过未知的更高版本行。
                record = envelope.v <= currentLineVersion ? envelope.payload : nil
            } else {
                // 兼容 v0 裸对象。
                record = try? decoder.decode(WorkTasteMetadata.self, from: Data(line))
            }
            guard let record else { continue }
            // 同一 workID 出现多行时保留更新时间较新的一条。
            if let existing = result[record.workID], existing.updatedAt >= record.updatedAt { continue }
            result[record.workID] = record
        }
        return result
    }

    // MARK: - 查询

    static func empty() -> WorkMetadataSnapshotStore { WorkMetadataSnapshotStore(directory: nil) }

    /// 切换账户时重定向癖好雷达画像元数据库目录并重载对应数据，防止跨账号污染。
    func switchDirectory(_ newDirectory: URL?) {
        let resolved = newDirectory ?? Self.defaultDirectory()
        let nextURL = resolved?.appendingPathComponent("work_metadata_v1.jsonl", isDirectory: false)
        if nextURL != fileURL {
            fileURL = nextURL
            entries = [:]
        }
        isDirty = false
        isReadOnly = false
        diagnostic = nil
        guard let fileURL else {
            diagnostic = "无法解析应用支持目录，作品画像缓存已禁用。"
            return
        }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let result = Self.readEntries(at: fileURL, decoder: decoder)
        if let loaded = result.entries {
            entries = loaded
        } else {
            entries = [:]
            isReadOnly = true
        }
        if let failure = result.failure { diagnostic = failure }
    }

    var count: Int { entries.count }

    var allRecords: [WorkTasteMetadata] {
        entries.values.sorted { $0.workID < $1.workID }
    }

    func metadata(forWorkID workID: Int) -> WorkTasteMetadata? { entries[workID] }

    func contains(workID: Int) -> Bool { entries[workID] != nil }

    /// 批量查询，供画像聚合一次性取用，避免逐条字典查找的重复开销。
    func metadata(forWorkIDs workIDs: some Sequence<Int>) -> [WorkTasteMetadata] {
        var found: [WorkTasteMetadata] = []
        for workID in workIDs {
            if let record = entries[workID] { found.append(record) }
        }
        return found
    }

    /// 缺少画像的主站作品 ID（按传入顺序去重后返回），供回填协调器挑选目标。
    func missingWorkIDs(in workIDs: some Sequence<Int>, limit: Int) -> [Int] {
        guard limit > 0 else { return [] }
        var seen = Set<Int>()
        var result: [Int] = []
        for workID in workIDs where workID > 0 {
            guard seen.insert(workID).inserted else { continue }
            guard entries[workID] == nil else { continue }
            result.append(workID)
            if result.count >= limit { break }
        }
        return result
    }

    // MARK: - 写入

    /// 记录主站作品画像元数据；非主站、无有效内容或内容未变更时跳过写入。
    /// - Returns: 实际发生写入返回 `true`。
    @discardableResult
    func record(mainSiteWork work: Work, at date: Date = Date()) -> Bool {
        guard let metadata = WorkTasteMetadata(mainSiteWork: work, at: date),
              metadata.hasTasteContent else { return false }
        if let existing = entries[work.id],
           existing.tags == metadata.tags,
           existing.vas == metadata.vas,
           existing.title == metadata.title,
           existing.circleName == metadata.circleName,
           existing.sourceID == metadata.sourceID {
            return false
        }
        entries[work.id] = metadata
        isDirty = true
        pruneIfNeeded(now: date)
        persist(at: date)
        return true
    }

    /// 直接写入一条已构造好的记录；主要供回填与测试使用。
    @discardableResult
    func upsert(_ metadata: WorkTasteMetadata, persist shouldPersist: Bool = true) -> Bool {
        guard metadata.hasTasteContent else { return false }
        entries[metadata.workID] = metadata
        isDirty = true
        pruneIfNeeded(now: metadata.updatedAt)
        if shouldPersist { persist(at: metadata.updatedAt) }
        return true
    }

    /// 批量合入备份还原的作品画像元数据，仅刷新缺失或更新时间更晚的记录，全部合并后统一落盘一次。
    @discardableResult
    func mergeRestored(_ records: [WorkTasteMetadata], overwriteExisting: Bool = false) -> Int {
        if overwriteExisting {
            entries.removeAll()
            isDirty = true
        }
        var inserted = 0
        for record in records where record.hasTasteContent {
            if let existing = entries[record.workID], existing.updatedAt >= record.updatedAt {
                continue
            }
            entries[record.workID] = record
            inserted += 1
        }
        if overwriteExisting || inserted > 0 {
            let now = records.map(\.updatedAt).max() ?? Date()
            pruneIfNeeded(now: now)
            isDirty = true
            persist(at: now)
        }
        return inserted
    }

    /// 跨作用域无损读写辅助：供全量备份与恢复在不切换全局单例的前提下导出或写入隔离目录的画像文件。
    nonisolated static func readMetadataRecords(inDirectory directory: URL) -> [WorkTasteMetadata] {
        let targetURL = directory.appendingPathComponent("work_metadata_v1.jsonl", isDirectory: false)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let loaded = readEntries(at: targetURL, decoder: decoder).entries else { return [] }
        return loaded.values.sorted { $0.workID < $1.workID }
    }

    nonisolated static func writeMetadataRecords(
        _ records: [WorkTasteMetadata],
        toDirectory directory: URL,
        overwriteExisting: Bool
    ) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let targetURL = directory.appendingPathComponent("work_metadata_v1.jsonl", isDirectory: false)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var merged: [Int: WorkTasteMetadata] = overwriteExisting
            ? [:]
            : (readEntries(at: targetURL, decoder: decoder).entries ?? [:])
        for record in records where record.hasTasteContent {
            if let existing = merged[record.workID], existing.updatedAt >= record.updatedAt {
                continue
            }
            merged[record.workID] = record
        }
        guard !merged.isEmpty || overwriteExisting else { return }
        if merged.isEmpty {
            try? fm.removeItem(at: targetURL)
            return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var payload = Data()
        for record in merged.values.sorted(by: { $0.workID < $1.workID }) {
            guard var line = try? encoder.encode(LineEnvelope(v: Self.currentLineVersion, payload: record)) else { continue }
            line.append(0x0A)
            payload.append(line)
        }
        guard payload.count <= Self.maximumFileBytes else { return }
        try? payload.write(to: targetURL, options: .atomic)
    }

    /// 仅清除诊断提示，保留内存与磁盘画像缓存。
    func clearDiagnostic() { diagnostic = nil }

    // MARK: - 隐私清理

    func remove(workID: Int) {
        guard entries.removeValue(forKey: workID) != nil else { return }
        isDirty = true
        persist(at: Date())
    }

    func clearAll() {
        guard !entries.isEmpty else { return }
        entries.removeAll()
        isDirty = true
        persist(at: Date())
    }

    /// 处理播放数据清理通知：包含 `workID` 时删除指定作品，否则清空全部画像。
    func handlePlaybackDataCleared(userInfo: [AnyHashable: Any]?) {
        if let workID = userInfo?["workID"] as? Int {
            remove(workID: workID)
        } else {
            clearAll()
        }
    }

    private func setupNotificationObserver() {
        observerToken = NotificationCenter.default.addObserver(
            forName: Self.clearedNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.handlePlaybackDataCleared(userInfo: note.userInfo)
            }
        }
    }

    // MARK: - 裁剪与落盘

    /// 超出上限时按最后更新时间升序淘汰最旧条目（含长期未再出现的陈旧条目）。
    private func pruneIfNeeded(now: Date) {
        guard entries.count > Self.maximumEntries else { return }
        let staleCutoff = now.addingTimeInterval(-Double(Self.maximumStaleDays) * 86_400)
        let ordered = entries.values.sorted { lhs, rhs in
            let lhsStale = lhs.updatedAt < staleCutoff
            let rhsStale = rhs.updatedAt < staleCutoff
            if lhsStale != rhsStale { return lhsStale }
            return lhs.updatedAt < rhs.updatedAt
        }
        let overflow = entries.count - Self.maximumEntries
        for record in ordered.prefix(overflow) {
            entries.removeValue(forKey: record.workID)
        }
    }

    private func persist(at date: Date) {
        guard isDirty else { return }
        guard let fileURL else { return }
        // 只读降级：磁盘上的原文件无法安全解析，宁可不写也不要用内存里的空表覆盖它。
        guard !isReadOnly else {
            isDirty = false
            return
        }
        do {
            var payload = Data()
            let sorted = entries.values.sorted { $0.workID < $1.workID }
            payload.reserveCapacity(sorted.count * 256)
            for record in sorted {
                var line = try encoder.encode(LineEnvelope(v: Self.currentLineVersion, payload: record))
                line.append(0x0A)
                payload.append(line)
            }
            guard payload.count <= Self.maximumFileBytes else {
                let message = "作品画像缓存已达大小上限，本次未写入。"
                diagnostic = message
                isDirty = false
                return
            }
            try writeOperations(payload, fileURL)
            isDirty = false
            diagnostic = nil
        } catch {
            // 落盘失败不改内存结果：本次会话内的画像仍然可用。
            diagnostic = "保存作品画像缓存失败：\(error.localizedDescription)"
        }
    }
}
