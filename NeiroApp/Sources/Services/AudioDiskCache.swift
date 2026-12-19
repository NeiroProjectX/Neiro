import Foundation
import CryptoKit

// MARK: - 音频磁盘缓存

/// 音频磁盘缓存错误。
enum AudioDiskCacheError: Error, Equatable {
    case rangeDataLengthMismatch
    /// 可用空间低于阈值，拒绝缓存写入。
    case lowDiskDegraded
    /// 无法确认可用空间时拒绝缓存写入，由调用方决定回源策略。
    case availabilityUnknown
    case contentLengthInvalid
    case rangeOutOfBounds
    /// 既有清单的 contentLength 与本次写入不一致，不能合并不同资源长度。
    case contentLengthMismatch
    /// 清空前捕获的写入代次已失效，拒绝迟到写入。
    case staleEpoch
}

/// 清空前估算：未锁定条目按清单字节合计将释放的量，以及锁定条目数。
/// 两者同口径取自一次清单扫描，供「清空音频缓存」确认弹层展示。
struct AudioCacheClearEstimate: Sendable, Equatable {
    let unretainedBytes: Int64
    let retainedCount: Int
}

/// 文件写入边界注入：故障测试仍执行真实的 seek/区间规划和清单事务。
struct AudioCacheWriteOperations: Sendable {
    var write: @Sendable (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }
    var synchronize: @Sendable (FileHandle) throws -> Void = { try $0.synchronize() }
    var commitManifest: @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
}

/// 将音频区间写入数据文件，以清单界定可读范围。
/// 按标识符摘要分片，限制单目录文件数并隔离标识符中的路径分隔符。
final class AudioDiskCache: @unchecked Sendable {

    let rootURL: URL
    let fileManager: FileManager
    let now: @Sendable () -> Date
    let lowDiskThresholdBytes: Int64
    let minTouchRefreshInterval: TimeInterval
    /// 可用磁盘空间查询注入（测试可模拟失败/低盘）；nil 表示走卷查询。
    private let availabilityProvider: (@Sendable () -> Int64?)?
    private let writeOperations: AudioCacheWriteOperations

    // SAFETY: 可变缓存状态与文件事务共用此锁，串行化读写、清空和维护操作。
    private let lock = NSRecursiveLock()

    private var writeEpoch: UInt64 = 0

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    // MARK: - 生命周期

    init(fileManager: FileManager = .default,
         rootURL: URL? = nil,
         now: @escaping @Sendable () -> Date = { Date() },
         lowDiskThresholdBytes: Int64 = AudioCacheCapacity.minBytes,
         minTouchRefreshInterval: TimeInterval = 60,
         availabilityProvider: (@Sendable () -> Int64?)? = nil,
         writeOperations: AudioCacheWriteOperations = AudioCacheWriteOperations()) {
        self.fileManager = fileManager
        self.rootURL = rootURL ?? AudioDiskCache.defaultRootURL(fileManager: fileManager)
        self.now = now
        self.lowDiskThresholdBytes = lowDiskThresholdBytes
        self.minTouchRefreshInterval = minTouchRefreshInterval
        self.availabilityProvider = availabilityProvider
        self.writeOperations = writeOperations
        try? fileManager.createDirectory(at: self.rootURL.appendingPathComponent("shards"),
                                         withIntermediateDirectories: true)
        self.writeEpoch = Self.loadPersistedWriteEpoch(at: self.epochFileURL, fileManager: fileManager)
    }

    private var epochFileURL: URL {
        rootURL.appendingPathComponent(".write_epoch")
    }

    private static func loadPersistedWriteEpoch(at url: URL, fileManager: FileManager) -> UInt64 {
        guard fileManager.fileExists(atPath: url.path),
              let raw = try? String(contentsOf: url, encoding: .utf8),
              let parsed = UInt64(raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return 0
        }
        return parsed
    }

    private func advanceAndPersistWriteEpochLocked() {
        writeEpoch = writeEpoch &+ 1
        if let data = String(writeEpoch).data(using: .utf8) {
            try? data.write(to: epochFileURL, options: .atomic)
        }
    }

    static func makeForTesting(fileManager: FileManager = .default,
                               rootURL: URL,
                               now: @escaping @Sendable () -> Date = { Date() },
                               lowDiskThresholdBytes: Int64 = AudioCacheCapacity.minBytes,
                               minTouchRefreshInterval: TimeInterval = 60,
                               availabilityProvider: (@Sendable () -> Int64?)? = nil) -> AudioDiskCache {
        AudioDiskCache(fileManager: fileManager,
                       rootURL: rootURL,
                       now: now,
                       lowDiskThresholdBytes: lowDiskThresholdBytes,
                       minTouchRefreshInterval: minTouchRefreshInterval,
                       availabilityProvider: availabilityProvider)
    }

    private static func defaultRootURL(fileManager: FileManager) -> URL {
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return caches.appendingPathComponent("neiro", isDirectory: true)
            .appendingPathComponent("audio", isDirectory: true)
    }

    // MARK: - 路径计算

    private func stem(for key: AudioCacheKey) -> String {
        let digest = SHA256.hash(data: Data(key.stableIdentifier.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func shardDirURL(for key: AudioCacheKey) -> URL {
        let s = stem(for: key)
        let prefix = String(s.prefix(2))
        return rootURL.appendingPathComponent("shards").appendingPathComponent(prefix)
    }

    private func dataURL(for key: AudioCacheKey) -> URL {
        shardDirURL(for: key).appendingPathComponent(stem(for: key) + ".audio")
    }

    private func manifestURL(for key: AudioCacheKey) -> URL {
        shardDirURL(for: key).appendingPathComponent(stem(for: key) + ".manifest.json")
    }

    // MARK: - 写入

    /// 写入一个字节区间，不检查清空操作的写入代次。
    /// 可能与缓存清空后的迟到写入竞态；生产调用方应使用带 `expectedEpoch` 的重载。
    func writeRange(key: AudioCacheKey,
                    contentLength: Int64,
                    range: ByteRange,
                    data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        try writeRangeLocked(key: key, contentLength: contentLength,
                             range: range, data: data, expectedEpoch: nil)
    }

    /// 写入音频区间，若缓存已清空则以 staleEpoch 拒绝提交。
    /// - Parameter expectedEpoch: 调用方启动缓存工作前通过 currentWriteEpoch() 捕获的代次。
    func writeRange(key: AudioCacheKey,
                    contentLength: Int64,
                    range: ByteRange,
                    data: Data,
                    expectedEpoch: UInt64) throws {
        lock.lock()
        defer { lock.unlock() }
        try writeRangeLocked(key: key, contentLength: contentLength,
                             range: range, data: data, expectedEpoch: expectedEpoch)
    }

    /// 持锁写入未缓存区间；数据同步后原子提交清单，只有提交的区间才对读取可见。
    private func writeRangeLocked(key: AudioCacheKey,
                                  contentLength: Int64,
                                  range: ByteRange,
                                  data: Data,
                                  expectedEpoch: UInt64?) throws {
        if let expected = expectedEpoch, expected != writeEpoch {
            throw AudioDiskCacheError.staleEpoch
        }
        let avail = availableDiskBytes()
        if avail == nil { throw AudioDiskCacheError.availabilityUnknown }
        if let free = avail, free < lowDiskThresholdBytes {
            throw AudioDiskCacheError.lowDiskDegraded
        }
        guard contentLength > 0 else { throw AudioDiskCacheError.contentLengthInvalid }
        guard range.upper < contentLength else { throw AudioDiskCacheError.rangeOutOfBounds }
        guard Int64(data.count) == range.length else { throw AudioDiskCacheError.rangeDataLengthMismatch }
        // ByteRange 保证偏移非负，可安全转换为 UInt64。

        let mURL = manifestURL(for: key)
        var existing: AudioCacheManifest? = nil
        if fileManager.fileExists(atPath: mURL.path) {
            existing = try decodeManifest(at: mURL)
        }
        if let existing, existing.contentLength != contentLength {
            throw AudioDiskCacheError.contentLengthMismatch
        }

        let shardDir = shardDirURL(for: key)
        try fileManager.createDirectory(at: shardDir, withIntermediateDirectories: true)

        let dURL = dataURL(for: key)
        if let lastRange = existing?.cachedRanges.ranges.last,
           fileSizeOf(dURL) <= lastRange.upper {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: dURL.path])
        }
        if !fileManager.fileExists(atPath: dURL.path) {
            guard fileManager.createFile(atPath: dURL.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: dURL.path])
            }
        }
        let handle = try FileHandle(forWritingTo: dURL)
        defer { try? handle.close() }
        // 已提交的字节不可原地覆盖，否则写入中途失败会破坏旧清单仍声明有效的数据；只补缺口。
        for gap in (existing?.cachedRanges ?? .empty).gaps(within: range) {
            let start = Int(gap.lower - range.lower)
            let end = start + Int(gap.length)
            try handle.seek(toOffset: UInt64(gap.lower))
            try writeOperations.write(handle, data.subdata(in: start..<end))
        }
        try writeOperations.synchronize(handle)

        let mergedRanges = (existing?.cachedRanges ?? RangeSet.empty).inserting(range)
        let createdAt = existing?.createdAt ?? now()
        let newManifest = AudioCacheManifest(
            key: key,
            contentLength: contentLength,
            cachedRanges: mergedRanges,
            createdAt: createdAt,
            lastAccessedAt: now(),
            isUserRetained: existing?.isUserRetained ?? false)

        try encodeManifest(newManifest, to: mURL)
    }

    /// 零拷贝原子提交系统后台下载完成的完整音频文件，不将整文件载入内存。
    func commitDownloadedFile(key: AudioCacheKey,
                              sourceFileURL: URL,
                              contentLength: Int64?,
                              expectedEpoch: UInt64,
                              isUserRetained: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        if expectedEpoch != writeEpoch {
            throw AudioDiskCacheError.staleEpoch
        }
        let avail = availableDiskBytes()
        if avail == nil { throw AudioDiskCacheError.availabilityUnknown }
        if let free = avail, free < lowDiskThresholdBytes {
            throw AudioDiskCacheError.lowDiskDegraded
        }
        guard fileManager.fileExists(atPath: sourceFileURL.path) else {
            throw AudioDiskCacheError.contentLengthInvalid
        }
        let actualSize = fileSizeOf(sourceFileURL)
        guard actualSize > 0 else {
            throw AudioDiskCacheError.contentLengthInvalid
        }
        if let expected = contentLength, expected > 0, actualSize != expected {
            throw AudioDiskCacheError.contentLengthMismatch
        }
        guard let fullRange = ByteRange(lower: 0, upper: actualSize - 1) else {
            throw AudioDiskCacheError.contentLengthInvalid
        }

        let mURL = manifestURL(for: key)
        var existing: AudioCacheManifest? = nil
        if fileManager.fileExists(atPath: mURL.path) {
            existing = try? decodeManifest(at: mURL)
        }

        let shardDir = shardDirURL(for: key)
        try fileManager.createDirectory(at: shardDir, withIntermediateDirectories: true)

        let dURL = dataURL(for: key)
        if fileManager.fileExists(atPath: dURL.path) {
            try fileManager.removeItem(at: dURL)
        }
        try fileManager.moveItem(at: sourceFileURL, to: dURL)

        let manifest = AudioCacheManifest(
            key: key,
            contentLength: actualSize,
            cachedRanges: RangeSet([fullRange]),
            createdAt: existing?.createdAt ?? now(),
            lastAccessedAt: now(),
            isUserRetained: (existing?.isUserRetained ?? false) || isUserRetained)
        try encodeManifest(manifest, to: mURL)
    }

    // MARK: - 读取

    /// 读取完整缓存区间；未覆盖或数据不足时返回 nil，由调用方回源。
    func cachedData(for key: AudioCacheKey, range: ByteRange) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        let mURL = manifestURL(for: key)
        guard fileManager.fileExists(atPath: mURL.path) else { return nil }
        let manifest = try decodeManifest(at: mURL)
        guard manifest.cachedRanges.covers(range) else { return nil }
        let dURL = dataURL(for: key)
        guard fileManager.fileExists(atPath: dURL.path) else { return nil }
        let handle = try FileHandle(forReadingFrom: dURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(range.lower))
        // read 可能返回少于请求字节（EOF）；不足则视为不可服务。
        guard let data = try handle.read(upToCount: Int(range.length)),
              Int64(data.count) == range.length else {
            return nil
        }
        return data
    }

    // MARK: - 清单访问与维护

    /// 读取单条清单（不存在返回 nil）。
    func manifest(for key: AudioCacheKey) throws -> AudioCacheManifest? {
        lock.lock()
        defer { lock.unlock() }
        let mURL = manifestURL(for: key)
        guard fileManager.fileExists(atPath: mURL.path) else { return nil }
        return try decodeManifest(at: mURL)
    }

    /// 持久化用户保留标记；播放中和写入中的临时保护由维护协调器提供。
    func setUserRetained(_ key: AudioCacheKey, retained: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        let mURL = manifestURL(for: key)
        guard fileManager.fileExists(atPath: mURL.path) else { return }
        let m = try decodeManifest(at: mURL)
        let updated = AudioCacheManifest(
            key: m.key, contentLength: m.contentLength, cachedRanges: m.cachedRanges,
            createdAt: m.createdAt, lastAccessedAt: m.lastAccessedAt, isUserRetained: retained)
        try encodeManifest(updated, to: mURL)
    }

    /// 更新 LRU 访问时间；按 minTouchRefreshInterval 节流，避免每次区间命中都重写清单。
    func touchAccess(for key: AudioCacheKey) throws {
        lock.lock()
        defer { lock.unlock() }
        let mURL = manifestURL(for: key)
        guard fileManager.fileExists(atPath: mURL.path) else { return }
        let m = try decodeManifest(at: mURL)
        guard now().timeIntervalSince(m.lastAccessedAt) >= minTouchRefreshInterval else { return }
        let updated = AudioCacheManifest(
            key: m.key, contentLength: m.contentLength, cachedRanges: m.cachedRanges,
            createdAt: m.createdAt, lastAccessedAt: now(), isUserRetained: m.isUserRetained)
        try encodeManifest(updated, to: mURL)
    }

    // MARK: - 清理

    /// 删除条目并返回其清单记录的缓存字节数；删除失败时抛错。
    @discardableResult
    func clearEntry(for key: AudioCacheKey) throws -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return try clearEntryLocked(for: key)
    }

    /// 逐个删除给定缓存身份，返回清单记录的累计释放字节数；累加溢出时饱和到 Int64.max。
    /// 先推进写入代次，使已捕获旧代次的在途写入被拒，避免已删条目被迟到写入复活。
    @discardableResult
    func clearKeys(_ keys: [AudioCacheKey]) throws -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        guard !keys.isEmpty else { return 0 }
        advanceAndPersistWriteEpochLocked()
        return try clearKeysLocked(keys)
    }

    /// 删除指定作品的全部缓存条目，返回清单记录的累计释放字节数。
    /// 先推进写入代次再全盘扫描，使已捕获旧代次的在途预取写入被拒，避免复活已删条目。
    /// 扫描与删除全程持锁，会与播放中的读取和清单写入串行；仅删除少量条目时改用 clearKeys。
    @discardableResult
    func clearWorks(workIds: Set<Int>) throws -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        guard !workIds.isEmpty else { return 0 }
        advanceAndPersistWriteEpochLocked()
        let keys = try listAllManifestsLocked()
            .filter { $0.key.scope == nil && workIds.contains($0.key.workId) }
            .map(\.key)
        return try clearKeysLocked(keys)
    }

    /// 删除单个作品的缓存条目，委托 clearWorks。
    @discardableResult
    func clearWork(workId: Int) throws -> Int64 {
        try clearWorks(workIds: [workId])
    }

    /// 持锁累加删除指定 key；循环内响应任务取消。
    private func clearKeysLocked(_ keys: [AudioCacheKey]) throws -> Int64 {
        var freed: Int64 = 0
        for key in keys {
            if Task.isCancelled { throw CancellationError() }
            let bytes = try clearEntryLocked(for: key)
            let (sum, overflow) = freed.addingReportingOverflow(bytes)
            freed = overflow ? Int64.max : sum
        }
        return freed
    }

    /// 清空音频缓存并返回清理前清单记录的缓存字节数。
    /// 清空会使此前捕获的写入代次失效；目录删除或重建失败时抛错。
    @discardableResult
    func clearAll() throws -> Int64 {
        try clearAllCoordinated()
    }

    /// 推进写入代次后删除并重建缓存目录，使旧写入无法复活已清除的条目。
    @discardableResult
    func clearAllCoordinated() throws -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return try clearAllLocked()
    }

    private func clearAllLocked() throws -> Int64 {
        advanceAndPersistWriteEpochLocked()
        let shardsDir = rootURL.appendingPathComponent("shards")
        // 先统计再删除；统计失败时中止，避免报告虚假的释放量。
        let freed = try currentCachedBytesLocked()
        if fileManager.fileExists(atPath: shardsDir.path) {
            try fileManager.removeItem(at: shardsDir)
        }
        try fileManager.createDirectory(at: shardsDir, withIntermediateDirectories: true)
        return freed
    }

    /// 删除全部未锁定条目并保留 isUserRetained 条目，返回清单记录的累计释放字节数。
    /// 先推进写入代次使已捕获旧代次的在途写入被拒；统计口径与 currentCachedBytes 一致。
    @discardableResult
    func clearAllUnretained() throws -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return try clearAllUnretainedLocked()
    }

    /// 持锁枚举清单后逐个删除未锁定条目；累加释放量由 clearKeysLocked 饱和到 Int64.max。
    private func clearAllUnretainedLocked() throws -> Int64 {
        advanceAndPersistWriteEpochLocked()
        let keys = try listAllManifestsLocked()
            .filter { !$0.isUserRetained }
            .map(\.key)
        return try clearKeysLocked(keys)
    }

    // MARK: - 本地播放副本

    /// 完整缓存命中时把数据文件复制到临时目录并返回可播放 URL；任一环节失败返回 nil。
    /// 临时文件由调用方负责删除；extensionHint 为空时扩展名回落 mp3。
    func localPlaybackCopy(for key: AudioCacheKey,
                           extensionHint: String? = nil) throws -> URL? {
        lock.lock()
        defer { lock.unlock() }
        let mURL = manifestURL(for: key)
        guard fileManager.fileExists(atPath: mURL.path),
              let manifest = try? decodeManifest(at: mURL),
              manifest.isFullyCached else { return nil }
        let source = dataURL(for: key)
        guard fileManager.fileExists(atPath: source.path) else { return nil }
        let ext: String
        if let hint = extensionHint, !hint.isEmpty {
            ext = hint
        } else {
            ext = "mp3"
        }
        let target = fileManager.temporaryDirectory
            .appendingPathComponent("audio-\(stem(for: key))-\(UUID().uuidString).\(ext)")
        do {
            try fileManager.copyItem(at: source, to: target)
        } catch {
            return nil
        }
        // 副本长度必须与清单一致，否则交出的是短文件（AVPlayer 会截断或时长异常）。
        guard fileSizeOf(target) == manifest.contentLength else {
            try? fileManager.removeItem(at: target)
            return nil
        }
        return target
    }

    // MARK: - 统计

    /// 汇总清单记录的缓存字节数，扫描失败时抛错；损坏条目尝试清理后继续扫描。
    func currentCachedBytes() throws -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return try currentCachedBytesLocked()
    }

    /// 返回用于界面展示的缓存总量；扫描失败时返回 0。
    func totalCachedBytes() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return (try? currentCachedBytesLocked()) ?? 0
    }

    private func currentCachedBytesLocked() throws -> Int64 {
        let manifests = try listAllManifestsLocked()
        var total: Int64 = 0
        for m in manifests {
            let (sum, overflow) = total.addingReportingOverflow(m.cachedBytes)
            if overflow { return Int64.max }
            total = sum
        }
        return total
    }

    /// 清空前估算未锁定条目的释放量与锁定条目数；清单扫描失败返回 nil，由调用方回落通用文案。
    func clearEstimate() -> AudioCacheClearEstimate? {
        lock.lock()
        defer { lock.unlock() }
        guard let manifests = try? listAllManifestsLocked() else { return nil }
        var bytes: Int64 = 0
        var retainedCount = 0
        for m in manifests {
            if m.isUserRetained {
                retainedCount += 1
                continue
            }
            let (sum, overflow) = bytes.addingReportingOverflow(m.cachedBytes)
            bytes = overflow ? Int64.max : sum
        }
        return AudioCacheClearEstimate(unretainedBytes: bytes, retainedCount: retainedCount)
    }

    /// 清单中 isUserRetained 条目数；估算不可得时返回 0。
    func retainedEntryCount() -> Int {
        clearEstimate()?.retainedCount ?? 0
    }

    /// 枚举有效清单；损坏条目尝试成对删除，清理失败不阻断后续扫描。
    func listAllManifests() throws -> [AudioCacheManifest] {
        lock.lock()
        defer { lock.unlock() }
        return try listAllManifestsLocked()
    }

    private func listAllManifestsLocked() throws -> [AudioCacheManifest] {
        let shardsDir = rootURL.appendingPathComponent("shards")
        guard fileManager.fileExists(atPath: shardsDir.path) else { return [] }
        var result: [AudioCacheManifest] = []
        let shardDirs = try fileManager.contentsOfDirectory(at: shardsDir,
                                                              includingPropertiesForKeys: nil,
                                                              options: [.skipsHiddenFiles])
        for dir in shardDirs {
            if Task.isCancelled { throw CancellationError() }
            let entries = try fileManager.contentsOfDirectory(at: dir,
                                                               includingPropertiesForKeys: nil,
                                                               options: [.skipsHiddenFiles])
            for entry in entries where entry.pathExtension == "json" {
                if Task.isCancelled { throw CancellationError() }
                do {
                    let m = try decodeManifest(at: entry)
                    result.append(m)
                } catch {
                    removeCorruptPair(at: entry, in: dir)
                }
            }
        }
        return result
    }

    // MARK: - 协调（reconcile + 淘汰）

    /// 按数据文件实际长度修正清单，并清理损坏或孤立的文件。
    /// 孤儿删除和超长数据截断采用尽力处理，清单修复写入失败则抛错。
    func reconcile() throws {
        lock.lock()
        defer { lock.unlock() }
        let shardsDir = rootURL.appendingPathComponent("shards")
        guard fileManager.fileExists(atPath: shardsDir.path) else { return }
        let shardDirs = try fileManager.contentsOfDirectory(at: shardsDir,
                                                              includingPropertiesForKeys: nil,
                                                              options: [.skipsHiddenFiles])
        for dir in shardDirs {
            if Task.isCancelled { throw CancellationError() }
            let entries = try fileManager.contentsOfDirectory(at: dir,
                                                               includingPropertiesForKeys: nil,
                                                               options: [.skipsHiddenFiles])
            var dataFiles: Set<String> = []
            var manifestFiles: [URL] = []
            for entry in entries {
                if entry.pathExtension == "audio" {
                    dataFiles.insert(entry.deletingPathExtension().lastPathComponent)
                } else if entry.pathExtension == "json" {
                    manifestFiles.append(entry)
                }
            }
            for mURL in manifestFiles {
                if Task.isCancelled { throw CancellationError() }
                let m: AudioCacheManifest
                do {
                    m = try decodeManifest(at: mURL)
                } catch {
                    removeCorruptPair(at: mURL, in: dir)
                    dataFiles.remove(stemName(of: mURL))
                    continue
                }
                let dURL = dataURL(for: m.key)
                guard fileManager.fileExists(atPath: dURL.path) else {
                    // 数据文件缺失时必须删除清单；删除失败则中止修复，避免保留无效状态。
                    try fileManager.removeItem(at: mURL)
                    dataFiles.remove(stem(for: m.key))
                    continue
                }
                let fileSize = fileSizeOf(dURL)
                if fileSize > m.contentLength {
                    try? truncateFile(at: dURL, to: m.contentLength)
                }
                let effectiveMax = min(fileSize, m.contentLength)
                if effectiveMax <= 0 {
                    if m.cachedRanges.isEmpty {
                        dataFiles.remove(stem(for: m.key))
                        continue
                    }
                    let blank = AudioCacheManifest(key: m.key, contentLength: m.contentLength,
                                                    cachedRanges: RangeSet.empty,
                                                    createdAt: m.createdAt, lastAccessedAt: m.lastAccessedAt,
                                                    isUserRetained: m.isUserRetained)
                    try encodeManifest(blank, to: mURL)
                } else if let bounds = ByteRange(lower: 0, upper: effectiveMax - 1) {
                    let clamped = m.cachedRanges.clamped(to: bounds)
                    if clamped != m.cachedRanges {
                        let fixed = AudioCacheManifest(key: m.key, contentLength: m.contentLength,
                                                        cachedRanges: clamped,
                                                        createdAt: m.createdAt, lastAccessedAt: m.lastAccessedAt,
                                                        isUserRetained: m.isUserRetained)
                        try encodeManifest(fixed, to: mURL)
                    }
                }
                dataFiles.remove(stem(for: m.key))
            }
            for orphanStem in dataFiles {
                let orphan = dir.appendingPathComponent(orphanStem + ".audio")
                try? fileManager.removeItem(at: orphan)
            }
        }
    }

    /// 先清理过期条目；仍超过容量时，按 LRU 淘汰到 85% 低水位。
    /// 用户保留项和 protectedKeys 中的运行时保护条目不参与淘汰。
    func evictIfNeeded(capacity: AudioCacheCapacity,
                       retention: AudioCacheRetention,
                       protectedKeys: Set<AudioCacheKey>) throws {
        lock.lock()
        defer { lock.unlock() }
        var manifests = try listAllManifestsLocked()
        var total = manifests.reduce(Int64(0)) { acc, m in
            let (s, overflow) = acc.addingReportingOverflow(m.cachedBytes)
            return overflow ? Int64.max : s
        }

        if let days = retention.days {
            let cutoff = TimeInterval(days * 86400)
            let nowDate = now()
            manifests = try manifests.filter { m in
                let expired = nowDate.timeIntervalSince(m.lastAccessedAt) >= cutoff
                let isProtected = m.isUserRetained || protectedKeys.contains(m.key)
                let decision = AudioCacheEvictionDecision(
                    capacityExceeded: false, retentionExpired: expired, isProtected: isProtected)
                if decision.shouldEvict {
                    let freed = try clearEntryLocked(for: m.key)
                    let (s, overflow) = total.subtractingReportingOverflow(freed)
                    total = overflow ? 0 : s
                    return false
                }
                return true
            }
        }

        if total <= capacity.bytes { return }
        let lowWater = capacity.lowWatermarkBytes()

        let candidates = manifests
            .filter { !($0.isUserRetained || protectedKeys.contains($0.key)) }
            .sorted { $0.lastAccessedAt < $1.lastAccessedAt }
        for m in candidates {
            if Task.isCancelled { throw CancellationError() }
            if total <= lowWater { break }
            let isProtected = m.isUserRetained || protectedKeys.contains(m.key)
            let decision = AudioCacheEvictionDecision(
                capacityExceeded: true, retentionExpired: false, isProtected: isProtected)
            guard decision.shouldEvict else { continue }
            let freed = try clearEntryLocked(for: m.key)
            let (s, overflow) = total.subtractingReportingOverflow(freed)
            total = overflow ? 0 : s
        }
    }

    // MARK: - 写入代次

    /// 返回写入代次，应在启动缓存工作前捕获，以便拒绝清空后的迟到提交。
    func currentWriteEpoch() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return writeEpoch
    }

    // MARK: - 磁盘空间

    /// 查询可用磁盘字节数；无法确认时返回 nil。
    func availableDiskBytes() -> Int64? {
        if let provider = availabilityProvider { return provider() }
        do {
            let values = try rootURL.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            if let cap = values.volumeAvailableCapacity {
                return Int64(cap)
            }
        } catch {}
        return nil
    }

    /// 仅表示已知低空间状态；查询失败另由 writeRange 以 availabilityUnknown 拒绝写入。
    var isLowDiskMode: Bool {
        guard let free = availableDiskBytes() else { return false }
        return free < lowDiskThresholdBytes
    }

    // MARK: - 私有 I/O 辅助

    private func clearEntryLocked(for key: AudioCacheKey) throws -> Int64 {
        let mURL = manifestURL(for: key)
        let dURL = dataURL(for: key)
        var freed: Int64 = 0
        let mExists = fileManager.fileExists(atPath: mURL.path)
        // 损坏清单仍删除文件，但不估算无法确认的释放量。
        if mExists, let m = try? decodeManifest(at: mURL) {
            freed = m.cachedBytes
        }
        if fileManager.fileExists(atPath: dURL.path) {
            try fileManager.removeItem(at: dURL)
        }
        if mExists {
            try fileManager.removeItem(at: mURL)
        }
        return freed
    }

    private func stemName(of url: URL) -> String {
        url.deletingPathExtension().deletingPathExtension().lastPathComponent
    }

    private func removeCorruptPair(at mURL: URL, in dir: URL) {
        let stem = stemName(of: mURL)
        try? fileManager.removeItem(at: dir.appendingPathComponent(stem + ".audio"))
        try? fileManager.removeItem(at: mURL)
    }

    private func decodeManifest(at url: URL) throws -> AudioCacheManifest {
        let data = try Data(contentsOf: url)
        return try decoder.decode(AudioCacheManifest.self, from: data)
    }

    private func encodeManifest(_ manifest: AudioCacheManifest, to url: URL) throws {
        let data = try encoder.encode(manifest)
        try writeOperations.commitManifest(data, url)
    }

    /// 读取文件大小；缺失或属性查询失败时返回 0。
    private func fileSizeOf(_ url: URL) -> Int64 {
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else { return 0 }
        return size.int64Value
    }

    private func truncateFile(at url: URL, to length: Int64) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(length))
        try handle.synchronize()
    }

    // MARK: - 测试辅助

    #if DEBUG
    /// 用 1 字节文件和声明全覆盖的清单测试容量边界，避免写入数百 MB 数据。
    /// 仅适用于按清单统计的淘汰测试，不用于验证实际数据可读性。
    func _testWriteSyntheticEntry(key: AudioCacheKey,
                                  contentLength: Int64,
                                  lastAccessedAt: Date) throws {
        lock.lock()
        defer { lock.unlock() }
        guard contentLength > 0 else { throw AudioDiskCacheError.contentLengthInvalid }
        let shardDir = shardDirURL(for: key)
        try fileManager.createDirectory(at: shardDir, withIntermediateDirectories: true)
        let dURL = dataURL(for: key)
        _ = fileManager.createFile(atPath: dURL.path, contents: Data(count: 1))
        let full = ByteRange(lower: 0, upper: contentLength - 1)!
        let m = AudioCacheManifest(key: key, contentLength: contentLength,
                                   cachedRanges: RangeSet([full]),
                                   createdAt: lastAccessedAt, lastAccessedAt: lastAccessedAt,
                                   isUserRetained: false)
        try encodeManifest(m, to: manifestURL(for: key))
    }
    #endif
}

// MARK: - 作品音轨状态对账扩展

extension AudioDiskCache {
    /// 结构化为指定作品音轨对账缓存就绪与加星保留状态，由后台并发调度。
    func reconcileWorkTrackStatus(keys: [AudioCacheKey]) async -> (ready: Set<String>, anyPinned: Bool) {
        guard !keys.isEmpty else { return ([], false) }
        return await Task.detached(priority: .utility) { [weak self] () -> (Set<String>, Bool) in
            guard let self else { return ([], false) }
            var result: Set<String> = []
            var pinned = false
            for key in keys {
                if let manifest = try? self.manifest(for: key) {
                    if manifest.isFullyCached {
                        result.insert(key.stableIdentifier)
                    }
                    if manifest.isUserRetained {
                        pinned = true
                    }
                }
            }
            return (result, pinned)
        }.value
    }

    /// 后台批量更新音轨的用户保留状态。
    func setUserRetained(keys: [AudioCacheKey], retained: Bool) async {
        guard !keys.isEmpty else { return }
        await Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            for key in keys {
                try? self.setUserRetained(key, retained: retained)
            }
        }.value
    }
}
