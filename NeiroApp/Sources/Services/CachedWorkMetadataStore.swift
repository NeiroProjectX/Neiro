import Foundation
import Observation

// MARK: - 模型

/// 主站音轨的离线元数据；`hash` 形如 "workId/fileId"，恰含一段 "/"。
struct CachedTrackMetadata: Codable, Sendable, Equatable {
    let hash: String
    let title: String
    /// 时长，单位秒。
    let duration: Double?
    /// 字节数，来自 `TrackNode.size`。
    let size: Int64?
    /// 未完成音轨的已缓存占比（0…1）；`nil` 表示该轨已完整缓存。
    let progress: Double?

    init(hash: String,
         title: String,
         duration: Double? = nil,
         size: Int64? = nil,
         progress: Double? = nil) {
        self.hash = hash
        self.title = title
        self.duration = duration
        self.size = size
        self.progress = progress
    }

    /// 无进度记录即已完整：老快照的音轨只在完整落库时写入。
    var isComplete: Bool { progress == nil }

    /// 复制条目并改写进度；`nil` 表示该轨已完整缓存。
    func withProgress(_ progress: Double?) -> CachedTrackMetadata {
        CachedTrackMetadata(hash: hash, title: title, duration: duration, size: size, progress: progress)
    }

    // MARK: - 编解码

    private enum CodingKeys: String, CodingKey {
        case hash, title, duration, size, progress
    }

    /// 老快照无 `progress` 字段，缺省解码为 nil（已完整）；越界值夹紧到 0…1。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hash = try container.decode(String.self, forKey: .hash)
        title = try container.decode(String.self, forKey: .title)
        duration = try container.decodeIfPresent(Double.self, forKey: .duration)
        size = try container.decodeIfPresent(Int64.self, forKey: .size)
        let decodedProgress = try container.decodeIfPresent(Double.self, forKey: .progress)
        progress = decodedProgress.map { Swift.min(Swift.max($0, 0), 1) }
    }

    /// 已完整音轨不写 `progress` 键，与既有快照格式逐字段一致。
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(hash, forKey: .hash)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(duration, forKey: .duration)
        try container.encodeIfPresent(size, forKey: .size)
        try container.encodeIfPresent(progress, forKey: .progress)
    }
}

/// 主站作品的离线元数据快照；断网展柜据此渲染标题、封面与音轨表。
struct CachedWorkMetadataSnapshot: Codable, Sendable, Equatable, Identifiable {
    var id: Int { workID }

    /// 主站 `Work.id`，用于拼接 streamURL 与 coverURL。
    let workID: Int
    /// 真实 RJ 番号，来自 `Work.sourceId`。
    let sourceID: String
    let title: String
    /// `Work.circleTitle`。
    let circleName: String
    /// 下载时镜像的完整绝对 URL，离线展示原样复用。
    let coverURLString: String
    /// hash -> 元数据。
    var tracks: [String: CachedTrackMetadata]
    let createdAt: Date
    var updatedAt: Date

    init(workID: Int,
         sourceID: String,
         title: String,
         circleName: String,
         coverURLString: String,
         tracks: [String: CachedTrackMetadata] = [:],
         createdAt: Date,
         updatedAt: Date) {
        self.workID = workID
        self.sourceID = sourceID
        self.title = title
        self.circleName = circleName
        self.coverURLString = coverURLString
        self.tracks = tracks
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

// MARK: - 快照库

/// 主站作品离线元数据快照库，独立 JSON 文件原子持久化，仅供主站（asmr.one）内容使用。
///
/// 不触碰 SwiftData 与播放 schema：文件位于 `Application Support/NeiroCachedWorks/`。
/// 生命周期独立于播放数据：清空音频缓存后由展柜进入时的磁盘对账修剪已完整缓存的残留快照，
/// 未完成音轨连同进度保留，供用户继续缓存。
@Observable
@MainActor
final class CachedWorkMetadataStore {
    static let shared = CachedWorkMetadataStore()

    /// 信封版本。
    static let currentVersion = 1
    /// 落盘文件大小上限（8MB）。
    static let maximumFileBytes = 8 * 1024 * 1024

    private(set) var snapshots: [Int: CachedWorkMetadataSnapshot] = [:]
    private(set) var diagnostic: String?

    @ObservationIgnored private let fileManager: FileManager
    @ObservationIgnored private let rootURL: URL?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let writeOperations: (Data, URL) throws -> Void
    /// 只读降级标记：磁盘文件无法安全读取时置位，避免用内存空表覆写原文件。
    @ObservationIgnored private var isReadOnly = false
    /// 正在预热的封面 URL，避免重复触发同一张封面的下载。
    @ObservationIgnored private var preheatingCoverURLs: Set<String> = []

    private struct Envelope: Codable {
        let version: Int
        let items: [CachedWorkMetadataSnapshot]
    }

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // 封面为绝对 URL，不转义斜杠可缩小落盘体积。
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// - Parameters:
    ///   - fileManager: 文件系统入口，测试可注入临时实现。
    ///   - rootURL: 快照 JSON 文件路径；`nil` 表示禁用持久化（纯内存）。
    ///   - now: 时间源，供测试固定 `updatedAt`。
    ///   - writeOperations: 原子写入注入点，默认 `Data.write(options: .atomic)`。
    init(fileManager: FileManager = .default,
         rootURL: URL? = CachedWorkMetadataStore.defaultFileURL(),
         now: @escaping () -> Date = { Date() },
         writeOperations: ((Data, URL) throws -> Void)? = nil) {
        self.fileManager = fileManager
        self.rootURL = rootURL
        self.now = now
        self.writeOperations = writeOperations ?? { data, url in
            try data.write(to: url, options: .atomic)
        }
        if let rootURL {
            try? fileManager.createDirectory(at: rootURL.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
            let result = Self.readSnapshots(at: rootURL, fileManager: fileManager, decoder: decoder)
            if let loaded = result.snapshots {
                snapshots = loaded
            } else {
                // 读不出来时保持空表 + 只读：展柜按无离线数据渲染，磁盘文件原封不动。
                snapshots = [:]
                isReadOnly = true
            }
            if let failure = result.failure { diagnostic = failure }
        } else {
            diagnostic = "CachedWorkMetadataStore: application support directory unavailable; persistence disabled."
        }
    }

    /// 默认快照文件：`Application Support/NeiroCachedWorks/cached_works_metadata_v1.json`。
    nonisolated static func defaultFileURL() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("NeiroCachedWorks", isDirectory: true)
            .appendingPathComponent("cached_works_metadata_v1.json", isDirectory: false)
    }

    /// 主站音轨 hash 形态校验："workId/fileId"，恰含一段 "/" 且两侧非空。
    nonisolated static func isValidTrackHash(_ hash: String) -> Bool {
        let parts = hash.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        return !parts[0].isEmpty && !parts[1].isEmpty
    }

    // MARK: - 读取

    private struct ReadResult {
        /// `nil` 表示文件存在但无法安全读取：调用方须保持只读，不得用空表覆盖。
        let snapshots: [Int: CachedWorkMetadataSnapshot]?
        let failure: String?
    }

    /// 读取前先做尺寸守卫；超限、版本不符或解码失败一律进入只读降级。
    private static func readSnapshots(at url: URL,
                                      fileManager: FileManager,
                                      decoder: JSONDecoder) -> ReadResult {
        guard fileManager.fileExists(atPath: url.path) else {
            return ReadResult(snapshots: [:], failure: nil)
        }
        let attributes = try? fileManager.attributesOfItem(atPath: url.path)
        if let size = attributes?[.size] as? NSNumber, size.intValue > Self.maximumFileBytes {
            return ReadResult(snapshots: nil,
                              failure: "CachedWorkMetadataStore: file exceeds \(Self.maximumFileBytes) bytes; read/write disabled.")
        }
        do {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let envelope = try decoder.decode(Envelope.self, from: data)
            guard envelope.version == Self.currentVersion else {
                return ReadResult(snapshots: nil,
                                  failure: "CachedWorkMetadataStore: unsupported version \(envelope.version); read/write disabled.")
            }
            return ReadResult(snapshots: index(envelope.items), failure: nil)
        } catch {
            return ReadResult(snapshots: nil,
                              failure: "CachedWorkMetadataStore: decode failed (\(error.localizedDescription)); read/write disabled.")
        }
    }

    /// 按 workID 建索引；同一 workID 保留 `updatedAt` 较新的一条。
    private static func index(_ items: [CachedWorkMetadataSnapshot]) -> [Int: CachedWorkMetadataSnapshot] {
        var result: [Int: CachedWorkMetadataSnapshot] = [:]
        for item in items where item.workID > 0 {
            var sanitized = item
            sanitized.tracks = sanitizedTracks(item.tracks)
            if let existing = result[item.workID], existing.updatedAt >= sanitized.updatedAt { continue }
            result[item.workID] = sanitized
        }
        return result
    }

    /// 丢弃非主站 hash 形态与键值不一致的音轨。
    private static func sanitizedTracks(_ tracks: [String: CachedTrackMetadata]) -> [String: CachedTrackMetadata] {
        tracks.filter { isValidTrackHash($0.key) && $0.value.hash == $0.key }
    }

    // MARK: - 查询

    var count: Int { snapshots.count }

    /// 读取单部作品的快照；纯内存读。
    func snapshot(for workID: Int) -> CachedWorkMetadataSnapshot? { snapshots[workID] }

    /// 全部快照，按 `updatedAt` 降序（同刻按 workID 升序稳定），纯内存读且不做磁盘 I/O。
    func allSnapshots() -> [CachedWorkMetadataSnapshot] {
        snapshots.values.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.workID < rhs.workID
        }
    }

    // MARK: - 写入

    /// 写入单条快照；同 workID 已存在时保留 `createdAt`、合并 tracks（新轨覆盖同名 hash）并刷新 `updatedAt`。
    func upsert(_ snapshot: CachedWorkMetadataSnapshot) {
        guard snapshot.workID > 0 else { return }
        let incoming = Self.sanitizedTracks(snapshot.tracks)
        let timestamp = now()
        let createdAt: Date
        var merged = incoming

        if let existing = snapshots[snapshot.workID] {
            createdAt = existing.createdAt
            for (hash, track) in existing.tracks { merged[hash] = track }
            for (hash, track) in incoming { merged[hash] = track }
        } else {
            createdAt = snapshot.createdAt
        }

        snapshots[snapshot.workID] = CachedWorkMetadataSnapshot(
            workID: snapshot.workID,
            sourceID: snapshot.sourceID,
            title: snapshot.title,
            circleName: snapshot.circleName,
            coverURLString: snapshot.coverURLString,
            tracks: merged,
            createdAt: createdAt,
            updatedAt: timestamp)
        persist()
    }

    /// 预取入口：合并写入标题与封面地址，并触发封面预热。
    ///
    /// 恒取并集：已缓存音轨的字节独立留在磁盘上，覆盖其元数据会让展柜既看不到也无法回收。
    /// 移除音轨只经 `removeTracks`，不通过本入口隐式丢弃。
    /// 同名 hash 的入参条目整体覆盖既有条目（含 `progress`），未参与本次刷新的进度须由调用方保留。
    func recordTracks(workID: Int,
                      sourceID: String,
                      title: String,
                      circleName: String,
                      coverURLString: String,
                      tracks: [CachedTrackMetadata]) {
        guard workID > 0 else { return }

        var incoming: [String: CachedTrackMetadata] = [:]
        for track in tracks where Self.isValidTrackHash(track.hash) {
            incoming[track.hash] = track
        }

        let existing = snapshots[workID]
        var merged = existing?.tracks ?? [:]
        for (hash, track) in incoming { merged[hash] = track }

        // 无音轨也无既有快照时不落库，避免产生无数据的展柜条目。
        guard !merged.isEmpty || existing != nil else { return }

        let timestamp = now()
        snapshots[workID] = CachedWorkMetadataSnapshot(
            workID: workID,
            sourceID: sourceID,
            title: title,
            circleName: circleName,
            coverURLString: coverURLString,
            tracks: merged,
            createdAt: existing?.createdAt ?? timestamp,
            updatedAt: timestamp)
        persist()

        if let url = URL(string: coverURLString), url.scheme != nil {
            preheatCover(urlString: coverURLString, url: url)
        }
    }

    /// 删除指定音轨；音轨清空时一并移除该作品快照，避免留下有卡片无数据的幽灵条目。
    func removeTracks(workID: Int, hashes: [String]) {
        guard !hashes.isEmpty, var snapshot = snapshots[workID] else { return }
        var changed = false
        for hash in hashes {
            if snapshot.tracks.removeValue(forKey: hash) != nil { changed = true }
        }
        guard changed else { return }
        if snapshot.tracks.isEmpty {
            snapshots.removeValue(forKey: workID)
        } else {
            snapshot.updatedAt = now()
            snapshots[workID] = snapshot
        }
        persist()
    }

    /// 删除整部作品的快照。
    func removeWork(workID: Int) {
        guard snapshots.removeValue(forKey: workID) != nil else { return }
        persist()
    }

    /// 清空全部快照。
    func clearAll() {
        guard !snapshots.isEmpty else { return }
        snapshots.removeAll()
        persist()
    }

    /// 只清诊断，不动机密数据；供界面在用户确认后收起提示。
    func clearDiagnostic() { diagnostic = nil }

    // MARK: - 持久化

    /// 全量原子写入；失败或超限时记录诊断并保留内存结果，不抛出也不崩溃。
    private func persist() {
        guard let rootURL else { return }
        // 只读降级：磁盘原文件无法安全解析，宁可不写也不要用内存空表覆盖它。
        guard !isReadOnly else { return }
        do {
            let envelope = Envelope(version: Self.currentVersion, items: allSnapshots())
            let data = try encoder.encode(envelope)
            guard data.count <= Self.maximumFileBytes else {
                diagnostic = "CachedWorkMetadataStore: payload exceeds \(Self.maximumFileBytes) bytes; write skipped."
                return
            }
            try writeOperations(data, rootURL)
            diagnostic = nil
        } catch {
            diagnostic = "CachedWorkMetadataStore: write failed (\(error.localizedDescription))."
        }
    }

    // MARK: - 封面预热

    /// 下载封面并写入 `ImageDiskCache`；并发去重，失败静默。
    ///
    /// 缓存身份为完整 URL 加上下文 `.asmrOne`，磁盘路径由 `ImageDiskCache` 按 SHA256 身份生成。
    /// 该缓存受 256MB LRU 上限约束、条目可能被淘汰，因此离线封面只能尽力而为，
    /// 展柜展示须保留联网回退路径。
    private func preheatCover(urlString: String, url: URL) {
        guard preheatingCoverURLs.insert(urlString).inserted else { return }
        Task { [weak self] in
            // 命中磁盘缓存时 `read` 已刷新 LRU 访问时间，无需再次下载。
            if await ImageDiskCache.shared.read(url, sourceContext: .asmrOne) == nil {
                // 先捕获清理代次，缓存清理期间到达的写入会因代次不符被丢弃。
                let epoch = await ImageDiskCache.shared.currentWriteEpoch()
                let request = ImageLoader.makeImageRequest(url, sourceContext: .asmrOne)
                if let data = try? await ImageLoader.imageData(for: request,
                                                               session: ImageLoader.imageSession) {
                    await ImageDiskCache.shared.write(url, data: data, expectedEpoch: epoch,
                                                      sourceContext: .asmrOne)
                }
            }
            self?.preheatingCoverURLs.remove(urlString)
        }
    }

    // MARK: - 与播放数据清理的关系

    /// 本 store 不订阅 `.playbackDataCleared`。
    ///
    /// 音频缓存是独立于「播放数据」的实体：存储页把清空音频缓存列为独立类别，
    /// 并明确不影响播放记录。若在播放数据清理时丢弃快照而字节仍在磁盘，
    /// 展柜会失去该行、用户再无入口回收；反之清空音频缓存后，
    /// 展柜进入时的磁盘对账会修剪清单已消失的已完整音轨，未完成音轨保留续传入口。
}
