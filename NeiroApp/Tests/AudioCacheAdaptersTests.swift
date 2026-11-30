import Foundation
import XCTest
@testable import Neiro

/// 缓存适配器的 epoch、读写回调与清理边界测试。
/// 使用临时目录并注入充裕空间，使写入结果不依赖真实 CDN 或磁盘余量。

final class AudioCacheAdaptersTests: XCTestCase {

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
            .appendingPathComponent("NeiroAudioCacheAdaptersTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempRootsLock.lock()
        tempRoots.append(base)
        tempRootsLock.unlock()
        return base
    }

    private func makeKey(_ id: Int) -> AudioCacheKey {
        AudioCacheKey(workId: id, hash: "100/200")!
    }

    /// 可控测试时钟（@unchecked Sendable，仅主线程改 date）。
    private final class TestClock: @unchecked Sendable {
        var date: Date
        init(_ date: Date) { self.date = date }
        func now() -> Date { date }
    }

    /// 构造真实 AudioDiskCache（临时目录 + 充裕磁盘空间保证写成功）。
    private func makeCache() throws -> (AudioDiskCache, URL) {
        let root = try makeTempDir()
        let cache = AudioDiskCache.makeForTesting(
            rootURL: root,
            now: { Date() },
            availabilityProvider: { 1_000_000_000 })
        return (cache, root)
    }

    /// 构造带可控时钟与 touch 节流间隔的缓存（测试）。
    private func makeCacheWithClock(clock: TestClock, minTouchInterval: TimeInterval) throws -> (AudioDiskCache, URL) {
        let root = try makeTempDir()
        let cache = AudioDiskCache.makeForTesting(
            rootURL: root,
            now: { clock.now() },
            minTouchRefreshInterval: minTouchInterval,
            availabilityProvider: { 1_000_000_000 })
        return (cache, root)
    }

    // MARK: - Store 适配器

    func testStoreAdapterCurrentWriteEpochPassthrough() async throws {
        let (cache, _) = try makeCache()
        let adapter = AudioDiskCacheStoreAdapter(cache: cache)
        let epoch0 = await adapter.currentWriteEpoch()
        XCTAssertEqual(epoch0, 0)
        _ = try await Task.detached(priority: .utility) { try cache.clearAllCoordinated() }.value
        let epoch1 = await adapter.currentWriteEpoch()
        XCTAssertEqual(epoch1, 1)
    }

    func testStoreAdapterManifestNilForUnknownKey() async throws {
        let (cache, _) = try makeCache()
        let adapter = AudioDiskCacheStoreAdapter(cache: cache)
        let manifest = try await adapter.manifest(for: makeKey(1))
        XCTAssertNil(manifest)
    }

    func testStoreAdapterWriteSuccessReturnsTrueAndFiresCallback() async throws {
        let (cache, _) = try makeCache()
        let recorder = WriteCallbackRecorder()
        let adapter = AudioDiskCacheStoreAdapter(cache: cache, onCacheWrite: { recorder.record($0) })
        let key = makeKey(1)
        let range = try XCTUnwrap(ByteRange(lower: 0, upper: 1023))
        let data = Data(count: 1024)
        let ok = try await adapter.write(
            key: key, range: range, data: data, contentLength: 1024, expectedEpoch: 0)
        XCTAssertTrue(ok)
        XCTAssertEqual(recorder.callCount, 1)
        XCTAssertEqual(recorder.keys.first, key)
        let manifest = try await adapter.manifest(for: key)
        XCTAssertNotNil(manifest)
        XCTAssertEqual(manifest?.cachedBytes, 1024)
    }

    func testStoreAdapterWriteStaleEpochReturnsFalseAndNoCallback() async throws {
        let (cache, _) = try makeCache()
        let recorder = WriteCallbackRecorder()
        let adapter = AudioDiskCacheStoreAdapter(cache: cache, onCacheWrite: { recorder.record($0) })
        // 捕获旧 epoch（0），clear 后 epoch 递增到 1，旧 epoch 写被 store 拒绝（staleEpoch）。
        let staleEpoch = await adapter.currentWriteEpoch()
        _ = try await Task.detached(priority: .utility) { try cache.clearAllCoordinated() }.value
        let key = makeKey(1)
        let range = try XCTUnwrap(ByteRange(lower: 0, upper: 1023))
        let data = Data(count: 1024)
        let ok = try await adapter.write(
            key: key, range: range, data: data, contentLength: 1024, expectedEpoch: staleEpoch)
        // 软错误返回 false，不抛、不中断。
        XCTAssertFalse(ok)
        // 失败写不触发 onCacheWrite（无新数据落盘，无需调度维护）。
        XCTAssertEqual(recorder.callCount, 0)
        let manifest = try await adapter.manifest(for: key)
        XCTAssertNil(manifest)
    }

    func testStoreAdapterReadMissReturnsNil() async throws {
        let (cache, _) = try makeCache()
        let adapter = AudioDiskCacheStoreAdapter(cache: cache)
        let range = try XCTUnwrap(ByteRange(lower: 0, upper: 1023))
        let data = try await adapter.read(key: makeKey(1), range: range)
        XCTAssertNil(data)
    }

    func testStoreAdapterReadReturnsDataAfterWrite() async throws {
        let (cache, _) = try makeCache()
        let adapter = AudioDiskCacheStoreAdapter(cache: cache)
        let key = makeKey(1)
        let range = try XCTUnwrap(ByteRange(lower: 0, upper: 1023))
        let payload = Data((0..<1024).map { UInt8($0 & 0xFF) })
        let ok = try await adapter.write(
            key: key, range: range, data: payload, contentLength: 1024, expectedEpoch: 0)
        XCTAssertTrue(ok)
        let read = try await adapter.read(key: key, range: range)
        XCTAssertNotNil(read)
        XCTAssertEqual(read, payload)
    }

    // MARK: - read 命中后 touchAccess 节流更新 LRU

    /// read 命中后超过节流间隔才更新 lastAccessedAt（节流间隔 0 表示每次都更新）。
    func testStoreAdapterReadHitTouchesAccessAfterInterval() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let (cache, _) = try makeCacheWithClock(clock: clock, minTouchInterval: 0)
        let adapter = AudioDiskCacheStoreAdapter(cache: cache)
        let key = makeKey(1)
        let range = try XCTUnwrap(ByteRange(lower: 0, upper: 1023))
        let data = Data(count: 1024)
        let writeOk = try await adapter.write(key: key, range: range, data: data, contentLength: 1024, expectedEpoch: 0)
        XCTAssertTrue(writeOk)
        let accessAtWrite = try cache.manifest(for: key)!.lastAccessedAt
        clock.date = accessAtWrite.addingTimeInterval(120)
        _ = try await adapter.read(key: key, range: range)
        let after = try cache.manifest(for: key)!.lastAccessedAt
        XCTAssertGreaterThan(after, accessAtWrite, "超过节流间隔的命中读应更新 lastAccessedAt")
    }

    /// read 命中但在节流间隔内不重写清单（避免每 1MiB chunk 一次 I/O）。
    func testStoreAdapterReadHitThrottledWithinInterval() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        // 节流间隔 60s：写后 30s 命中读不应更新 lastAccessedAt。
        let (cache, _) = try makeCacheWithClock(clock: clock, minTouchInterval: 60)
        let adapter = AudioDiskCacheStoreAdapter(cache: cache)
        let key = makeKey(1)
        let range = try XCTUnwrap(ByteRange(lower: 0, upper: 1023))
        let data = Data(count: 1024)
        let writeOk = try await adapter.write(key: key, range: range, data: data, contentLength: 1024, expectedEpoch: 0)
        XCTAssertTrue(writeOk)
        let accessAtWrite = try cache.manifest(for: key)!.lastAccessedAt
        clock.date = accessAtWrite.addingTimeInterval(30)
        _ = try await adapter.read(key: key, range: range)
        let after = try cache.manifest(for: key)!.lastAccessedAt
        XCTAssertEqual(after, accessAtWrite, "节流间隔内命中读不应更新 lastAccessedAt")
        // 超过 60s 后再读 → 更新。
        clock.date = accessAtWrite.addingTimeInterval(61)
        _ = try await adapter.read(key: key, range: range)
        let after2 = try cache.manifest(for: key)!.lastAccessedAt
        XCTAssertGreaterThan(after2, accessAtWrite, "超过节流间隔后命中读应更新 lastAccessedAt")
    }

    /// read miss 不触发 touchAccess（无清单可更新）。
    func testStoreAdapterReadMissDoesNotTouchAccess() async throws {
        let (cache, _) = try makeCache()
        let adapter = AudioDiskCacheStoreAdapter(cache: cache)
        let data = try await adapter.read(key: makeKey(999), range: ByteRange(lower: 0, upper: 0)!)
        XCTAssertNil(data)
    }

    // MARK: - Clearing 适配器

    func testClearingAdapterRootURLMatchesCache() throws {
        let (cache, _) = try makeCache()
        let adapter = AudioDiskCacheClearingAdapter(cache: cache)
        XCTAssertEqual(adapter.rootURL, cache.rootURL)
    }

    func testClearingAdapterCurrentCachedBytesEmptyIsZero() async throws {
        let (cache, _) = try makeCache()
        let adapter = AudioDiskCacheClearingAdapter(cache: cache)
        let bytes = try await adapter.currentCachedBytes()
        XCTAssertEqual(bytes, 0)
    }

    func testClearingAdapterCurrentCachedBytesSumsManifests() async throws {
        let (cache, _) = try makeCache()
        let store = AudioDiskCacheStoreAdapter(cache: cache)
        let clearing = AudioDiskCacheClearingAdapter(cache: cache)
        // 写两条独立 key（各 1024 字节全覆盖清单），权威计量应饱和求和为 2048。
        let k1 = makeKey(1)
        let k2 = makeKey(2)
        let range = try XCTUnwrap(ByteRange(lower: 0, upper: 1023))
        let data = Data(count: 1024)
        let ok1 = try await store.write(key: k1, range: range, data: data, contentLength: 1024, expectedEpoch: 0)
        XCTAssertTrue(ok1)
        let ok2 = try await store.write(key: k2, range: range, data: data, contentLength: 1024, expectedEpoch: 0)
        XCTAssertTrue(ok2)
        let bytes = try await clearing.currentCachedBytes()
        XCTAssertEqual(bytes, 2048)
    }

    func testClearingAdapterClearAllClearsAndReturnsAndAdvancesEpoch() async throws {
        let (cache, _) = try makeCache()
        let store = AudioDiskCacheStoreAdapter(cache: cache)
        let clearing = AudioDiskCacheClearingAdapter(cache: cache)
        let key = makeKey(1)
        let range = try XCTUnwrap(ByteRange(lower: 0, upper: 1023))
        let data = Data(count: 1024)
        let writeOk = try await store.write(key: key, range: range, data: data, contentLength: 1024, expectedEpoch: 0)
        XCTAssertTrue(writeOk)
        // clear 前权威计量 1024；clear 返回释放字节（清理前清单累计）。
        let beforeClear = try await clearing.currentCachedBytes()
        XCTAssertEqual(beforeClear, 1024)
        let freed = try await clearing.clearAllCoordinated()
        XCTAssertEqual(freed, 1024)
        let afterClear = try await clearing.currentCachedBytes()
        XCTAssertEqual(afterClear, 0)
        // clear 递增 epoch：旧 epoch（0）写现在被 store 拒绝，adapter 返回 false。
        let ok = try await store.write(key: key, range: range, data: data, contentLength: 1024, expectedEpoch: 0)
        XCTAssertFalse(ok)
        let newEpoch = await store.currentWriteEpoch()
        let newWriteOk = try await store.write(key: key, range: range, data: data, contentLength: 1024, expectedEpoch: newEpoch)
        XCTAssertTrue(newWriteOk)
    }

    // MARK: - 生产缓存栈工厂 wiring

    /// 工厂创建的 store 与 clearing 适配器共享同一 AudioDiskCache 实例；store 为真实 adapter（非 Noop）；
    /// resolver 使用注入的 candidateProvider。验证生产接线不会出现两个独立缓存或 Noop store。
    @MainActor
    func testAudioCacheStackSharesDiskCacheAndIsNotNoop() async throws {
        let root = try makeTempDir()
        let cache = AudioDiskCache.makeForTesting(
            rootURL: root, now: { Date() }, availabilityProvider: { 1_000_000_000 })
        let suite = UserDefaults(suiteName: "NeiroAudioCacheStackWiring-\(UUID().uuidString)")!
        let settings = AudioCacheSettings(defaults: suite)
        let stack = AudioCacheStack(
            candidateProvider: { [EndpointID.mirror200.endpoint, EndpointID.official.endpoint] },
            diskCache: cache,
            settings: settings)
        XCTAssertTrue(stack.storeAdapter.cache === stack.diskCache, "store adapter 须共享 diskCache")
        XCTAssertTrue(stack.clearingAdapter.cache === stack.diskCache, "clearing adapter 须共享 diskCache")
        XCTAssertTrue(stack.diskCache === cache, "工厂须复用注入的 diskCache")
        XCTAssertNotNil(stack.maintenance)
        // resolver 使用注入 candidateProvider：源在 official 时，候选顺序为 provider 顺序 [mirror200, official]。
        let sourceURL = URL(string: "https://api.asmr.one/api/media/stream/1/2")!
        let candidates = stack.resolver.candidates(for: sourceURL)
        XCTAssertEqual(candidates.map(\.host), ["api.asmr-200.com", "api.asmr.one"],
                       "resolver 须以 candidateProvider 顺序为权威")
        // store 非 Noop：经真实 AudioDiskCache 写入成功（Noop 会返回 false）。
        let key = makeKey(1)
        let range = try XCTUnwrap(ByteRange(lower: 0, upper: 1023))
        let ok = try await stack.storeAdapter.write(
            key: key, range: range, data: Data(count: 1024), contentLength: 1024, expectedEpoch: 0)
        XCTAssertTrue(ok, "store 须为真实 adapter，写入成功（非 Noop）")
        // 显式触发维护并等待完成，验证维护器可运行。
        stack.maintenance.trigger(.cacheWrite)
        await stack.maintenance.runOnceNow()
        XCTAssertNotNil(stack.maintenance.lastRunAt, "cacheWrite 触发后维护应运行")
    }

    // MARK: - Store 适配器 write 错误分类

    /// `AudioDiskCacheError` 预期软错误（availabilityUnknown）返回 false，不中断播放。
    func testStoreAdapterWriteSoftErrorAvailabilityUnknownReturnsFalse() async throws {
        let root = try makeTempDir()
        let cache = AudioDiskCache.makeForTesting(
            rootURL: root, now: { Date() }, availabilityProvider: { nil })
        let adapter = AudioDiskCacheStoreAdapter(cache: cache)
        let key = makeKey(1)
        let range = try XCTUnwrap(ByteRange(lower: 0, upper: 1023))
        let ok = try await adapter.write(
            key: key, range: range, data: Data(count: 1024), contentLength: 1024, expectedEpoch: 0)
        XCTAssertFalse(ok, "availabilityUnknown 软错误须返回 false，不抛")
    }

    /// 未知 Cocoa I/O 错误（非 AudioDiskCacheError）向上抛，不被吞为 false。
    /// rootURL 指向一个已有文件：writeRange 的 createDirectory(shardDir) 因父路径是文件抛 NSError。
    func testStoreAdapterWriteUnknownIOErrorThrows() async throws {
        let dir = try makeTempDir()
        let blocker = dir.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        let cache = AudioDiskCache.makeForTesting(
            rootURL: blocker, now: { Date() }, availabilityProvider: { 1_000_000_000 })
        let adapter = AudioDiskCacheStoreAdapter(cache: cache)
        let key = makeKey(1)
        let range = try XCTUnwrap(ByteRange(lower: 0, upper: 1023))
        var thrown: Error?
        do {
            _ = try await adapter.write(
                key: key, range: range, data: Data(count: 1024), contentLength: 1024, expectedEpoch: 0)
        } catch {
            thrown = error
        }
        XCTAssertNotNil(thrown, "未知 Cocoa I/O 错误须向上抛，不被吞为 false")
        XCTAssertFalse(thrown is AudioDiskCacheError, "抛出的须是非 AudioDiskCacheError 的未知 I/O 错误")
    }
}

// MARK: - 测试辅助

/// 线程安全的 onCacheWrite 回调记录器（@Sendable 闭包可安全调用）。
final class WriteCallbackRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _keys: [AudioCacheKey] = []
    var keys: [AudioCacheKey] {
        lock.lock()
        defer { lock.unlock() }
        return _keys
    }
    var callCount: Int { keys.count }
    func record(_ key: AudioCacheKey) {
        lock.lock()
        _keys.append(key)
        lock.unlock()
    }
}
