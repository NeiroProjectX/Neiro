import XCTest
import CryptoKit
@testable import Neiro

/// 验证磁盘缓存的持久化、恢复、淘汰与错误边界。
/// 临时目录隔离数据，可控时钟覆盖保留期，合成清单覆盖容量边界。
final class AudioDiskCacheTests: XCTestCase {

    private var tempRoots: [URL] = []
    private let tempRootsLock = NSLock()

    override func tearDown() {
        let fm = FileManager.default
        tempRootsLock.lock()
        let roots = tempRoots
        tempRoots.removeAll()
        tempRootsLock.unlock()
        for root in roots { try? fm.removeItem(at: root) }
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("NeiroAudioCacheTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempRootsLock.lock()
        tempRoots.append(base)
        tempRootsLock.unlock()
        return base
    }

    /// 可控测试时钟；测试内顺序修改，并发写入期间保持只读。
    private final class TestClock: @unchecked Sendable {
        var date: Date
        init(_ date: Date) { self.date = date }
        func now() -> Date { date }
    }

    private func makeKey(_ id: Int, _ hash: String = "100/200") -> AudioCacheKey {
        AudioCacheKey(workId: id, hash: hash)!
    }

    /// 默认 availability 返回充裕空间，避免临时目录卷查询不确定性。
    private func makeCache(root: URL,
                           clock: TestClock,
                           lowDisk: Int64 = AudioCacheCapacity.minBytes,
                           availability: @escaping @Sendable () -> Int64? = { 1_000_000_000 }) -> AudioDiskCache {
        AudioDiskCache.makeForTesting(rootURL: root,
                                      now: { clock.now() },
                                      lowDiskThresholdBytes: lowDisk,
                                      availabilityProvider: availability)
    }

    // MARK: - 写入/读取往返

    func testWriteAndReadFullRange() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(1)
        let contentLength: Int64 = 100
        let range = ByteRange(lower: 0, upper: 99)!
        let payload = Data((0..<100).map { UInt8($0 % 256) })
        try cache.writeRange(key: key, contentLength: contentLength, range: range, data: payload)
        let read = try cache.cachedData(for: key, range: range)
        XCTAssertEqual(read, payload)
    }

    func testWritePartialThenReadUncoveredReturnsNil() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(2)
        let partial = ByteRange(lower: 0, upper: 49)!
        try cache.writeRange(key: key, contentLength: 100, range: partial,
                             data: Data((0..<50).map { UInt8($0) }))
        let full = ByteRange(lower: 0, upper: 99)!
        XCTAssertNil(try cache.cachedData(for: key, range: full))
        XCTAssertNotNil(try cache.cachedData(for: key, range: partial))
    }

    func testWriteDisjointRangesMergeCoverage() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(3)
        let r1 = ByteRange(lower: 0, upper: 9)!
        let r2 = ByteRange(lower: 20, upper: 29)!
        try cache.writeRange(key: key, contentLength: 100, range: r1, data: Data(count: 10))
        try cache.writeRange(key: key, contentLength: 100, range: r2, data: Data(count: 10))
        let m = try cache.manifest(for: key)!
        XCTAssertFalse(m.cachedRanges.covers(ByteRange(lower: 0, upper: 99)!))
        XCTAssertTrue(m.cachedRanges.covers(r1))
        XCTAssertTrue(m.cachedRanges.covers(r2))
        XCTAssertEqual(m.cachedBytes, 20)
        XCTAssertEqual(m.status, .partial)
    }

    func testWriteAllRangesBecomesComplete() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(4)
        try cache.writeRange(key: key, contentLength: 100,
                             range: ByteRange(lower: 0, upper: 49)!, data: Data(count: 50))
        try cache.writeRange(key: key, contentLength: 100,
                             range: ByteRange(lower: 50, upper: 99)!, data: Data(count: 50))
        let m = try cache.manifest(for: key)!
        XCTAssertEqual(m.status, .complete)
        XCTAssertEqual(m.cachedBytes, 100)
    }

    // MARK: - writeRange 输入边界

    func testFailedOverlappingWritePreservesCommittedBytesAtEveryCommitStage() throws {
        for phase in 0..<3 {
            let root = try makeTempDir()
            let key = makeKey(700 + phase)
            let oldRange = ByteRange(lower: 0, upper: 7)!
            let missingRange = ByteRange(lower: 8, upper: 15)!
            let fullRange = ByteRange(lower: 0, upper: 15)!
            let original = Data(repeating: 0x11, count: 8)
            let initial = makeCache(root: root, clock: TestClock(Date()))
            try initial.writeRange(key: key, contentLength: 16, range: oldRange, data: original)

            var operations = AudioCacheWriteOperations()
            if phase == 0 {
                operations.write = { handle, data in
                    try handle.write(contentsOf: data.prefix(4))
                    throw CocoaError(.fileWriteOutOfSpace)
                }
            } else if phase == 1 {
                operations.synchronize = { _ in throw CocoaError(.fileWriteUnknown) }
            } else {
                operations.commitManifest = { _, _ in throw CocoaError(.fileWriteUnknown) }
            }
            let failing = AudioDiskCache(rootURL: root, availabilityProvider: { 1_000_000_000 }, writeOperations: operations)
            XCTAssertThrowsError(try failing.writeRange(
                key: key, contentLength: 16, range: fullRange, data: Data(repeating: 0x22, count: 16)))

            let reopened = makeCache(root: root, clock: TestClock(Date()))
            XCTAssertEqual(try reopened.cachedData(for: key, range: oldRange), original, "phase \(phase) 损坏了已提交字节")
            XCTAssertNil(try reopened.cachedData(for: key, range: missingRange))
            XCTAssertEqual(try reopened.manifest(for: key)?.cachedRanges, RangeSet([oldRange]))

            try reopened.writeRange(key: key, contentLength: 16, range: fullRange, data: Data(repeating: 0x33, count: 16))
            XCTAssertEqual(try reopened.cachedData(for: key, range: fullRange), original + Data(repeating: 0x33, count: 8))
            XCTAssertEqual(try reopened.manifest(for: key)?.status, .complete)
        }
    }

    func testWriteRejectsManifestWhoseCommittedDataWasTruncated() throws {
        let root = try makeTempDir()
        let key = makeKey(710)
        let cache = makeCache(root: root, clock: TestClock(Date()))
        let first = ByteRange(lower: 0, upper: 7)!
        try cache.writeRange(key: key, contentLength: 16, range: first, data: Data(count: 8))
        let stem = SHA256.hash(data: Data(key.stableIdentifier.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = root.appendingPathComponent("shards/\(stem.prefix(2))/\(stem).audio")
        try Data(count: 1).write(to: file)
        XCTAssertThrowsError(try cache.writeRange(key: key, contentLength: 16,
            range: ByteRange(lower: 8, upper: 15)!, data: Data(count: 8)))
        XCTAssertEqual(try cache.manifest(for: key)?.cachedRanges, RangeSet([first]))
    }

    func testWriteRangeContentLengthInvalidThrows() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(5)
        XCTAssertThrowsError(
            try cache.writeRange(key: key, contentLength: 0,
                                 range: ByteRange(lower: 0, upper: 9)!, data: Data(count: 10))) { err in
            XCTAssertEqual(err as? AudioDiskCacheError, .contentLengthInvalid)
        }
    }

    func testWriteRangeOutOfBoundsThrows() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(6)
        // 越界区间必须拒绝，避免在资源末尾外产生无主数据。
        XCTAssertThrowsError(
            try cache.writeRange(key: key, contentLength: 50,
                                 range: ByteRange(lower: 0, upper: 99)!, data: Data(count: 100))) { err in
            XCTAssertEqual(err as? AudioDiskCacheError, .rangeOutOfBounds)
        }
    }

    func testWriteRangeContentLengthMismatchThrows() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(7)
        try cache.writeRange(key: key, contentLength: 100,
                             range: ByteRange(lower: 0, upper: 9)!, data: Data(count: 10))
        // 同 key 不同 contentLength 视为不同资源，不合并。
        XCTAssertThrowsError(
            try cache.writeRange(key: key, contentLength: 200,
                                 range: ByteRange(lower: 0, upper: 9)!, data: Data(count: 10))) { err in
            XCTAssertEqual(err as? AudioDiskCacheError, .contentLengthMismatch)
        }
    }

    func testWriteRangeLengthMismatchThrows() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(8)
        XCTAssertThrowsError(
            try cache.writeRange(key: key, contentLength: 100,
                                 range: ByteRange(lower: 0, upper: 9)!, data: Data(count: 5))) { err in
            XCTAssertEqual(err as? AudioDiskCacheError, .rangeDataLengthMismatch)
        }
    }

    // MARK: - 分片路径安全

    func testShardedLayoutUsesSHA256Stem() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(9, "1614939/1895968")
        try cache.writeRange(key: key, contentLength: 10,
                             range: ByteRange(lower: 0, upper: 9)!, data: Data(count: 10))
        let shardsDir = root.appendingPathComponent("shards")
        let subDirs = try FileManager.default.contentsOfDirectory(at: shardsDir, includingPropertiesForKeys: nil)
        XCTAssertEqual(subDirs.count, 1)
        let entries = try FileManager.default.contentsOfDirectory(at: subDirs[0], includingPropertiesForKeys: nil)
        XCTAssertTrue(entries.contains { $0.pathExtension == "audio" })
        XCTAssertTrue(entries.contains { $0.pathExtension == "json" })
        let audioName = entries.first { $0.pathExtension == "audio" }!.deletingPathExtension().lastPathComponent
        XCTAssertEqual(audioName.count, 64)
        XCTAssertTrue(audioName.allSatisfy { $0.isHexDigit })
    }

    // MARK: - reconcile 一致性检查

    func testReconcileDeletesManifestWhenDataMissing() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(10)
        try cache.writeRange(key: key, contentLength: 100,
                             range: ByteRange(lower: 0, upper: 9)!, data: Data(count: 10))
        try FileManager.default.removeItem(at: dataPath(root: root, key: key))
        try cache.reconcile()
        XCTAssertNil(try cache.manifest(for: key))
    }

    func testReconcileClampsRangesWhenDataTruncated() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(11)
        try cache.writeRange(key: key, contentLength: 100,
                             range: ByteRange(lower: 0, upper: 99)!, data: Data(count: 100))
        let dURL = dataPath(root: root, key: key)
        let handle = try FileHandle(forWritingTo: dURL)
        try handle.truncate(atOffset: 30)
        try handle.close()
        try cache.reconcile()
        let m = try cache.manifest(for: key)!
        XCTAssertEqual(m.cachedBytes, 30)
        XCTAssertEqual(m.status, .partial)
    }

    func testReconcileDeletesOrphanAudioFile() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(12)
        let stem = SHA256Stem(key)
        let dir = root.appendingPathComponent("shards").appendingPathComponent(String(stem.prefix(2)))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(count: 50).write(to: dir.appendingPathComponent(stem + ".audio"))
        try cache.reconcile()
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(stem + ".audio").path))
    }

    func testReconcileDeletesCorruptManifestAndDataPair() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(13)
        try cache.writeRange(key: key, contentLength: 100,
                             range: ByteRange(lower: 0, upper: 9)!, data: Data(count: 10))
        // 用非法 JSON 模拟损坏清单。
        let mURL = manifestPath(root: root, key: key)
        try Data("{not valid json".utf8).write(to: mURL)
        try cache.reconcile()
        // 损坏清单应与对应数据文件一并删除。
        XCTAssertNil(try cache.manifest(for: key))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dataPath(root: root, key: key).path))
    }

    // MARK: - 淘汰：保留期

    func testRetentionEvictionExpiredEntryRemoved() throws {
        let root = try makeTempDir()
        let baseDate = Date()
        let clock = TestClock(baseDate)
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(20)
        try cache.writeRange(key: key, contentLength: 100,
                             range: ByteRange(lower: 0, upper: 99)!, data: Data(count: 100))
        clock.date = baseDate.addingTimeInterval(10 * 86400)
        try cache.evictIfNeeded(capacity: AudioCacheCapacity.defaultCapacity,
                                retention: .days(3),
                                protectedKeys: [])
        XCTAssertNil(try cache.manifest(for: key))
    }

    func testRetentionUnlimitedNotEvictedByRetention() throws {
        let root = try makeTempDir()
        let baseDate = Date()
        let clock = TestClock(baseDate)
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(21)
        try cache.writeRange(key: key, contentLength: 100,
                             range: ByteRange(lower: 0, upper: 99)!, data: Data(count: 100))
        clock.date = baseDate.addingTimeInterval(100 * 86400)
        try cache.evictIfNeeded(capacity: AudioCacheCapacity.defaultCapacity,
                                retention: .unlimited,
                                protectedKeys: [])
        XCTAssertNotNil(try cache.manifest(for: key))
    }

    // MARK: - 容量淘汰顺序

    func testCapacityEvictionLRUOrder() throws {
        let root = try makeTempDir()
        let baseDate = Date()
        let clock = TestClock(baseDate)
        let cache = makeCache(root: root, clock: clock)
        let cap = AudioCacheCapacity(bytes: 268_435_456)!  // 256MB
        // 两条各 150 MB 的记录超过容量上限，淘汰旧记录后应降至低水位以下。
        let oldKey = makeKey(30)
        let newKey = makeKey(31)
        try cache._testWriteSyntheticEntry(key: oldKey, contentLength: 150_000_000, lastAccessedAt: baseDate)
        clock.date = baseDate.addingTimeInterval(60)
        try cache._testWriteSyntheticEntry(key: newKey, contentLength: 150_000_000, lastAccessedAt: clock.now())
        try cache.evictIfNeeded(capacity: cap, retention: .unlimited, protectedKeys: [])
        XCTAssertNil(try cache.manifest(for: oldKey))
        XCTAssertNotNil(try cache.manifest(for: newKey))
    }

    // MARK: - 容量阈值边界

    func testCapacity84PercentNoEviction() throws {
        let root = try makeTempDir()
        let baseDate = Date()
        let clock = TestClock(baseDate)
        let cache = makeCache(root: root, clock: clock)
        let cap = AudioCacheCapacity(bytes: 268_435_456)!
        let bytes = Int64(268_435_456 * 84 / 100)  // 84% ≈ 225MB
        try cache._testWriteSyntheticEntry(key: makeKey(50), contentLength: bytes, lastAccessedAt: baseDate)
        try cache.evictIfNeeded(capacity: cap, retention: .unlimited, protectedKeys: [])
        XCTAssertEqual(cache.totalCachedBytes(), bytes)  // 低于低水位，无淘汰
    }

    func testCapacity90PercentNoEviction() throws {
        let root = try makeTempDir()
        let baseDate = Date()
        let clock = TestClock(baseDate)
        let cache = makeCache(root: root, clock: clock)
        let cap = AudioCacheCapacity(bytes: 268_435_456)!
        let bytes = Int64(268_435_456 * 90 / 100)  // 90% ≈ 241MB，介于低水位与上限之间
        let key = makeKey(51)
        try cache._testWriteSyntheticEntry(key: key, contentLength: bytes, lastAccessedAt: baseDate)
        try cache.evictIfNeeded(capacity: cap, retention: .unlimited, protectedKeys: [])
        // 未超过容量上限时不应触发淘汰。
        XCTAssertEqual(cache.totalCachedBytes(), bytes)
        XCTAssertNotNil(try cache.manifest(for: key))
    }

    func testCapacity100PercentNoEviction() throws {
        let root = try makeTempDir()
        let baseDate = Date()
        let clock = TestClock(baseDate)
        let cache = makeCache(root: root, clock: clock)
        let cap = AudioCacheCapacity(bytes: 268_435_456)!
        let bytes: Int64 = 268_435_456  // == 上限（边界）
        let key = makeKey(52)
        try cache._testWriteSyntheticEntry(key: key, contentLength: bytes, lastAccessedAt: baseDate)
        try cache.evictIfNeeded(capacity: cap, retention: .unlimited, protectedKeys: [])
        // total <= capacity.bytes（==）→ 不淘汰。
        XCTAssertEqual(cache.totalCachedBytes(), bytes)
    }

    func testCapacityCapPlusOneEvictsToLowWater() throws {
        let root = try makeTempDir()
        let baseDate = Date()
        let clock = TestClock(baseDate)
        let cache = makeCache(root: root, clock: clock)
        let cap = AudioCacheCapacity(bytes: 268_435_456)!
        let capPlusOne: Int64 = 268_435_457
        // 两条记录合计恰好超过容量 1 字节，验证淘汰触发边界。
        let oldKey = makeKey(53)
        let newKey = makeKey(54)
        try cache._testWriteSyntheticEntry(key: oldKey, contentLength: 150_000_000, lastAccessedAt: baseDate)
        clock.date = baseDate.addingTimeInterval(60)
        try cache._testWriteSyntheticEntry(key: newKey, contentLength: capPlusOne - 150_000_000, lastAccessedAt: clock.now())
        try cache.evictIfNeeded(capacity: cap, retention: .unlimited, protectedKeys: [])
        XCTAssertNil(try cache.manifest(for: oldKey))  // LRU 最旧被淘汰
        XCTAssertNotNil(try cache.manifest(for: newKey))
        XCTAssertLessThanOrEqual(cache.totalCachedBytes(), cap.lowWatermarkBytes())
    }

    // MARK: - 保护合成

    func testProtectedKeyNotEvicted() throws {
        let root = try makeTempDir()
        let baseDate = Date()
        let clock = TestClock(baseDate)
        let cache = makeCache(root: root, clock: clock)
        let cap = AudioCacheCapacity(bytes: 268_435_456)!
        let oldKey = makeKey(60)
        let newKey = makeKey(61)
        try cache._testWriteSyntheticEntry(key: oldKey, contentLength: 150_000_000, lastAccessedAt: baseDate)
        clock.date = baseDate.addingTimeInterval(60)
        try cache._testWriteSyntheticEntry(key: newKey, contentLength: 150_000_000, lastAccessedAt: clock.now())
        // oldKey 受运行时保护 → 跳过；未保护的 newKey 被 LRU 淘汰。
        try cache.evictIfNeeded(capacity: cap, retention: .unlimited, protectedKeys: [oldKey])
        XCTAssertNotNil(try cache.manifest(for: oldKey))
        XCTAssertNil(try cache.manifest(for: newKey))
    }

    func testUserRetainedNotEvicted() throws {
        let root = try makeTempDir()
        let baseDate = Date()
        let clock = TestClock(baseDate)
        let cache = makeCache(root: root, clock: clock)
        let cap = AudioCacheCapacity(bytes: 268_435_456)!
        let oldKey = makeKey(62)
        let newKey = makeKey(63)
        try cache._testWriteSyntheticEntry(key: oldKey, contentLength: 150_000_000, lastAccessedAt: baseDate)
        try cache.setUserRetained(oldKey, retained: true)
        clock.date = baseDate.addingTimeInterval(60)
        try cache._testWriteSyntheticEntry(key: newKey, contentLength: 150_000_000, lastAccessedAt: clock.now())
        try cache.evictIfNeeded(capacity: cap, retention: .unlimited, protectedKeys: [])
        XCTAssertNotNil(try cache.manifest(for: oldKey))  // isUserRetained 保留
    }

    // MARK: - 低盘与未知可用空间

    func testLowDiskThrowsDegraded() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock, availability: { 100 })  // 100 < 256MB 阈值
        let key = makeKey(70)
        XCTAssertThrowsError(
            try cache.writeRange(key: key, contentLength: 100,
                                 range: ByteRange(lower: 0, upper: 9)!, data: Data(count: 10))) { err in
            XCTAssertEqual(err as? AudioDiskCacheError, .lowDiskDegraded)
        }
    }

    func testAvailabilityUnknownThrows() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock, availability: { nil })  // 查询失败
        let key = makeKey(71)
        XCTAssertThrowsError(
            try cache.writeRange(key: key, contentLength: 100,
                                 range: ByteRange(lower: 0, upper: 9)!, data: Data(count: 10))) { err in
            XCTAssertEqual(err as? AudioDiskCacheError, .availabilityUnknown)
        }
    }

    // MARK: - 清空后拒绝旧 epoch 写入

    func testClearAllIncrementsEpoch() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        XCTAssertEqual(cache.currentWriteEpoch(), 0)
        _ = try cache.clearAllCoordinated()
        XCTAssertEqual(cache.currentWriteEpoch(), 1)
    }

    func testStaleEpochWriteRejected() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(80)
        try cache.writeRange(key: key, contentLength: 100,
                             range: ByteRange(lower: 0, upper: 9)!, data: Data(count: 10))
        let epoch0 = cache.currentWriteEpoch()
        _ = try cache.clearAllCoordinated()
        XCTAssertNil(try cache.manifest(for: key))
        // 用旧 epoch 写应被拒绝（防迟到写复活）。
        XCTAssertThrowsError(
            try cache.writeRange(key: key, contentLength: 100,
                                 range: ByteRange(lower: 0, upper: 9)!, data: Data(count: 10),
                                 expectedEpoch: epoch0)) { err in
            XCTAssertEqual(err as? AudioDiskCacheError, .staleEpoch)
        }
        XCTAssertNil(try cache.manifest(for: key))
    }

    func testNewEpochWriteSucceeds() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(81)
        _ = try cache.clearAllCoordinated()
        let epoch1 = cache.currentWriteEpoch()
        try cache.writeRange(key: key, contentLength: 100,
                             range: ByteRange(lower: 0, upper: 9)!, data: Data(count: 10),
                             expectedEpoch: epoch1)
        XCTAssertNotNil(try cache.manifest(for: key))
    }

    // MARK: - 清理错误处理

    /// removeItem 抛错的 FileManager 子类，验证 clearEntry/clearAll 不吞错、不伪造释放。
    private final class ThrowingRemoveFileManager: FileManager {
        var throwOnRemove = false
        override func removeItem(at url: URL) throws {
            if throwOnRemove { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path]) }
            try super.removeItem(at: url)
        }
    }

    func testClearEntryThrowsOnRemoveFailure() throws {
        let fm = ThrowingRemoveFileManager()
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = AudioDiskCache.makeForTesting(fileManager: fm, rootURL: root,
                                                  now: { clock.now() },
                                                  availabilityProvider: { 1_000_000_000 })
        let key = makeKey(90)
        try cache.writeRange(key: key, contentLength: 100,
                             range: ByteRange(lower: 0, upper: 99)!, data: Data(count: 100))
        fm.throwOnRemove = true
        XCTAssertThrowsError(try cache.clearEntry(for: key)) { err in
            XCTAssertNotNil(err as? CocoaError)
        }
        fm.throwOnRemove = false
    }

    func testClearAllCoordinatedThrowsOnRemoveFailure() throws {
        let fm = ThrowingRemoveFileManager()
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = AudioDiskCache.makeForTesting(fileManager: fm, rootURL: root,
                                                  now: { clock.now() },
                                                  availabilityProvider: { 1_000_000_000 })
        try cache.writeRange(key: makeKey(91), contentLength: 100,
                             range: ByteRange(lower: 0, upper: 99)!, data: Data(count: 100))
        fm.throwOnRemove = true
        XCTAssertThrowsError(try cache.clearAllCoordinated()) { err in
            XCTAssertNotNil(err as? CocoaError)
        }
    }

    func testClearEntryNonExistentReturnsZeroNoThrow() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        let freed = try cache.clearEntry(for: makeKey(95))
        XCTAssertEqual(freed, 0)
    }

    // MARK: - 清理

    func testClearEntryRemovesDataAndManifest() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(100)
        try cache.writeRange(key: key, contentLength: 100,
                             range: ByteRange(lower: 0, upper: 99)!, data: Data(count: 100))
        let freed = try cache.clearEntry(for: key)
        XCTAssertEqual(freed, 100)
        XCTAssertNil(try cache.manifest(for: key))
    }

    func testClearAllRemovesEverything() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        for i in 110...112 {
            let k = makeKey(i)
            try cache.writeRange(key: k, contentLength: 50,
                                 range: ByteRange(lower: 0, upper: 49)!, data: Data(count: 50))
        }
        let freed = try cache.clearAll()
        XCTAssertEqual(freed, 150)
        XCTAssertEqual(try cache.listAllManifests().count, 0)
    }

    func testTotalCachedBytesSumsManifests() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        try cache.writeRange(key: makeKey(120), contentLength: 100,
                             range: ByteRange(lower: 0, upper: 49)!, data: Data(count: 50))
        try cache.writeRange(key: makeKey(121), contentLength: 100,
                             range: ByteRange(lower: 0, upper: 29)!, data: Data(count: 30))
        XCTAssertEqual(cache.totalCachedBytes(), 80)
    }

    // MARK: - currentCachedBytes 精确计量

    /// 权威计量正常累加（与 totalCachedBytes 一致，但可抛）。
    func testCurrentCachedBytesSumsManifests() throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        try cache.writeRange(key: makeKey(140), contentLength: 100,
                             range: ByteRange(lower: 0, upper: 49)!, data: Data(count: 50))
        try cache.writeRange(key: makeKey(141), contentLength: 100,
                             range: ByteRange(lower: 0, upper: 29)!, data: Data(count: 30))
        XCTAssertEqual(try cache.currentCachedBytes(), 80)
    }

    /// 扫描错误向上抛（不吞错为 0）：shards 路径为文件而非目录时 contentsOfDirectory 抛。
    func testCurrentCachedBytesThrowsOnScanError() throws {
        let root = try makeTempDir()
        let cache = makeCache(root: root, clock: TestClock(Date()))
        // 初始化已创建 shards 目录，先移除才能用普通文件构造扫描错误。
        let shardsPath = root.appendingPathComponent("shards")
        try FileManager.default.removeItem(at: shardsPath)
        XCTAssertTrue(FileManager.default.createFile(atPath: shardsPath.path, contents: Data()))
        XCTAssertThrowsError(try cache.currentCachedBytes())
        // 非权威版本不应抛（扫描错误当 0）。
        XCTAssertEqual(cache.totalCachedBytes(), 0)
    }

    // MARK: - touchAccess

    func testTouchAccessUpdatesLastAccessedAt() throws {
        let root = try makeTempDir()
        let baseDate = Date()
        let clock = TestClock(baseDate)
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(130)
        try cache.writeRange(key: key, contentLength: 100,
                             range: ByteRange(lower: 0, upper: 9)!, data: Data(count: 10))
        let before = try cache.manifest(for: key)!.lastAccessedAt
        clock.date = baseDate.addingTimeInterval(3600)
        try cache.touchAccess(for: key)
        let after = try cache.manifest(for: key)!.lastAccessedAt
        XCTAssertGreaterThan(after, before)
    }

    // MARK: - 并发写入保留所有更新

    func testConcurrentWritesSameKeyNoLostUpdate() async throws {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = makeCache(root: root, clock: clock)
        let key = makeKey(140)
        let contentLength: Int64 = 1000
        // 并发写不相交区间，最终两个区间都应存在于清单（锁串行化防丢失更新）。
        async let w1: Void = writeChunk(cache, key: key, contentLength: contentLength,
                                         range: ByteRange(lower: 0, upper: 499)!)
        async let w2: Void = writeChunk(cache, key: key, contentLength: contentLength,
                                         range: ByteRange(lower: 500, upper: 999)!)
        _ = try await w1
        _ = try await w2
        let m = try cache.manifest(for: key)!
        XCTAssertEqual(m.cachedBytes, 1000)
        XCTAssertEqual(m.status, .complete)
    }

    private func writeChunk(_ cache: AudioDiskCache, key: AudioCacheKey,
                            contentLength: Int64, range: ByteRange) throws {
        try cache.writeRange(key: key, contentLength: contentLength, range: range, data: Data(count: Int(range.length)))
    }

    // MARK: - 辅助：路径与 SHA256 茎

    private func SHA256Stem(_ key: AudioCacheKey) -> String {
        let digest = SHA256.hash(data: Data(key.stableIdentifier.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func dataPath(root: URL, key: AudioCacheKey) -> URL {
        let stem = SHA256Stem(key)
        return root.appendingPathComponent("shards")
            .appendingPathComponent(String(stem.prefix(2)))
            .appendingPathComponent(stem + ".audio")
    }

    private func manifestPath(root: URL, key: AudioCacheKey) -> URL {
        let stem = SHA256Stem(key)
        return root.appendingPathComponent("shards")
            .appendingPathComponent(String(stem.prefix(2)))
            .appendingPathComponent(stem + ".manifest.json")
    }
}

private extension Character {
    var isHexDigit: Bool { ("0"..."9").contains(self) || ("a"..."f").contains(self) }
}
