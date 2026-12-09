import XCTest
@testable import Neiro

/// 音频缓存维护测试：保护集、去抖、单飞与补跑、取消、设置触发及失败唤醒。
/// 通过临时目录和独立设置隔离状态；短去抖间隔加速测试，门闩等待运行完成。
@MainActor
final class AudioCacheMaintenanceTests: XCTestCase {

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
            .appendingPathComponent("NeiroAudioMaintenanceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempRootsLock.lock()
        tempRoots.append(base)
        tempRootsLock.unlock()
        return base
    }

    private final class TestClock: @unchecked Sendable {
        var date: Date
        init(_ date: Date) { self.date = date }
        func now() -> Date { date }
    }

    private func makeKey(_ id: Int) -> AudioCacheKey {
        AudioCacheKey(workId: id, hash: "100/200")!
    }

    /// 使用独立 UserDefaults 与充裕的可用空间，隔离设置并排除磁盘压力影响。
    private func makeCoordinator(debounce: TimeInterval = 0.05)
        throws -> (AudioCacheMaintenance, AudioDiskCache, AudioCacheSettings, TestClock, UserDefaults) {
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = AudioDiskCache.makeForTesting(rootURL: root,
                                                  now: { clock.now() },
                                                  availabilityProvider: { 1_000_000_000 })
        let suite = UserDefaults(suiteName: "NeiroAudioMaintenance-\(UUID().uuidString)")!
        let settings = AudioCacheSettings(defaults: suite)
        let coord = AudioCacheMaintenance(cache: cache, settings: settings, debounceInterval: debounce)
        return (coord, cache, settings, clock, suite)
    }

    // MARK: - 运行时保护集

    func testMarkAndUnmarkProtected() throws {
        let (coord, _, _, _, _) = try makeCoordinator()
        let k = makeKey(1)
        coord.markProtected(k)
        XCTAssertTrue(coord.protectedKeys.contains(k))
        coord.unmarkProtected(k)
        XCTAssertFalse(coord.protectedKeys.contains(k))
    }

    // MARK: - runOnceNow

    func testRunOnceNowExecutesAndUpdatesLastRunAt() async throws {
        let (coord, _, _, _, _) = try makeCoordinator()
        XCTAssertNil(coord.lastRunAt)
        await coord.runOnceNow()
        XCTAssertNotNil(coord.lastRunAt)
        XCTAssertTrue(coord.lastRunSucceeded ?? false)
        XCTAssertEqual(coord.runCount, 1)
    }

    func testRunOnceNowEvictsExpired() async throws {
        let (coord, cache, _, clock, _) = try makeCoordinator()
        let key = makeKey(10)
        try cache.writeRange(key: key, contentLength: 100,
                             range: ByteRange(lower: 0, upper: 99)!, data: Data(count: 100))
        clock.date = Date().addingTimeInterval(10 * 86400)  // 10 天后过期（默认 3 天）
        await coord.runOnceNow()
        XCTAssertNil(try cache.manifest(for: key))
    }

    func testRunOnceNowAwaitsExistingInflightNoDoubleRun() async throws {
        let (coord, _, _, _, _) = try makeCoordinator()
        // 两个 runOnceNow 并发：第二个应等待已有 inflight，不重复运行（single-flight）。
        async let a: Void = coord.runOnceNow()
        async let b: Void = coord.runOnceNow()
        await a
        await b
        XCTAssertEqual(coord.runCount, 1)
    }

    // MARK: - trigger debounce（门闩等待）

    func testTriggerSchedulesDebouncedRun() async throws {
        let (coord, _, _, _, _) = try makeCoordinator(debounce: 0.05)
        coord.trigger(.cacheWrite)
        let n = await coord.waitForNextRun()
        XCTAssertEqual(n.runCount, 1)
        XCTAssertTrue(n.succeeded)
        XCTAssertNotNil(coord.lastRunAt)
    }

    func testMultipleTriggersCoalesceToOneRun() async throws {
        let (coord, _, _, _, _) = try makeCoordinator(debounce: 0.05)
        coord.trigger(.cacheWrite)
        coord.trigger(.cacheWrite)
        coord.trigger(.playbackEnd)
        let n = await coord.waitForNextRun()
        XCTAssertEqual(n.runCount, 1)
        XCTAssertTrue(n.succeeded)
    }

    // MARK: - cancel

    func testCancelStopsScheduledRun() async throws {
        let (coord, _, _, _, _) = try makeCoordinator(debounce: 0.2)
        coord.trigger(.appLaunch)
        coord.cancel()
        // 等待超过去抖窗口，再断言取消后没有运行。
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(coord.runCount, 0)
        XCTAssertNil(coord.lastRunAt)
    }

    func testCancelThenTriggerRunsFresh() async throws {
        let (coord, _, _, _, _) = try makeCoordinator(debounce: 0.05)
        coord.trigger(.appLaunch)
        coord.cancel()
        coord.trigger(.cacheWrite)
        let n = await coord.waitForNextRun()
        XCTAssertEqual(n.runCount, 1)  // generation 清理后新 trigger 正常运行
        XCTAssertTrue(n.succeeded)
    }

    // MARK: - settings_change 自动触发

    func testSettingsChangeTriggersMaintenance() async throws {
        let (coord, _, settings, _, _) = try makeCoordinator(debounce: 0.05)
        XCTAssertNil(coord.lastRunAt)
        settings.setRetention(.unlimited)
        let n = await coord.waitForNextRun()
        XCTAssertGreaterThanOrEqual(n.runCount, 1)
        XCTAssertTrue(n.succeeded)
    }

    func testSameSettingsNoOpDoesNotTrigger() async throws {
        let (coord, _, settings, _, _) = try makeCoordinator(debounce: 0.05)
        settings.setRetention(.days(7))
        let n = await coord.waitForNextRun()
        XCTAssertGreaterThanOrEqual(n.runCount, 1)
        // 再次设置相同值 → no-op，不触发新运行。
        settings.setRetention(.days(7))
        // 负向断言：短等待后 runCount 不再增长（bounded wait）。
        let before = coord.runCount
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(coord.runCount, before)
    }

    // MARK: - trailing-run

    func testTriggerDuringInflightSchedulesTrailingRun() async throws {
        let (coord, _, _, _, _) = try makeCoordinator(debounce: 0.05)
        let gate = Gate()
        coord._testInflightGate = { await gate.wait() }
        // 门闩保持首个维护任务在飞，以验证期间触发的补跑。
        async let firstRun: Void = coord.runOnceNow()
        // 确定性等到首个任务已经进入门闩（inflight 已设置且挂起）。
        await gate.waitUntilEntered()
        // inflight 进行中：触发应置 pendingAfterInflight（trailing-run 标记），不调度 debounce。
        coord.trigger(.cacheWrite)
        // 移除测试钩子，避免补跑再次挂起。
        coord._testInflightGate = nil
        await gate.release()
        _ = await firstRun
        // 首次 + trailing-run 补跑 → runCount >= 2。
        XCTAssertGreaterThanOrEqual(coord.runCount, 2)
    }

    // MARK: - clearAll 可抛

    func testClearAllViaCoordinator() async throws {
        let (coord, cache, _, _, _) = try makeCoordinator()
        for i in 30...32 {
            try cache.writeRange(key: makeKey(i), contentLength: 50,
                                 range: ByteRange(lower: 0, upper: 49)!, data: Data(count: 50))
        }
        let freed = try await coord.clearAll()
        XCTAssertEqual(freed, 150)
        XCTAssertEqual(try cache.listAllManifests().count, 0)
    }

    // MARK: - 维护失败不更新 lastRunAt

    /// 注入删除错误，覆盖淘汰失败路径。
    private final class ThrowingRemoveFileManager: FileManager {
        var throwOnRemove = false
        override func removeItem(at url: URL) throws {
            if throwOnRemove { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path]) }
            try super.removeItem(at: url)
        }
    }

    func testMaintenanceFailureDoesNotUpdateLastRunAt() async throws {
        let fm = ThrowingRemoveFileManager()
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = AudioDiskCache.makeForTesting(fileManager: fm, rootURL: root,
                                                  now: { clock.now() },
                                                  availabilityProvider: { 1_000_000_000 })
        let suite = UserDefaults(suiteName: "NeiroMaintenanceFail-\(UUID().uuidString)")!
        let settings = AudioCacheSettings(defaults: suite)
        let coord = AudioCacheMaintenance(cache: cache, settings: settings, debounceInterval: 0.05)

        // 写一条过期条目（默认 3 天保留期），使 evictIfNeeded 尝试删除。
        let key = makeKey(50)
        try cache.writeRange(key: key, contentLength: 100,
                             range: ByteRange(lower: 0, upper: 99)!, data: Data(count: 100))
        clock.date = Date().addingTimeInterval(10 * 86400)
        fm.throwOnRemove = true

        await coord.runOnceNow()
        // 失败：不更新 lastRunAt，lastRunSucceeded=false，runCount 不增。
        XCTAssertNil(coord.lastRunAt)
        XCTAssertEqual(coord.lastRunSucceeded, false)
        XCTAssertEqual(coord.runCount, 0)
    }

    // MARK: - waitForNextRun 终态唤醒

    /// 失败也唤醒 waiter（不永久挂起），返回 succeeded=false。
    func testWaitForNextRunResumesOnFailure() async throws {
        let fm = ThrowingRemoveFileManager()
        let root = try makeTempDir()
        let clock = TestClock(Date())
        let cache = AudioDiskCache.makeForTesting(fileManager: fm, rootURL: root,
                                                  now: { clock.now() },
                                                  availabilityProvider: { 1_000_000_000 })
        let suite = UserDefaults(suiteName: "NeiroMaintenanceFailWait-\(UUID().uuidString)")!
        let settings = AudioCacheSettings(defaults: suite)
        let coord = AudioCacheMaintenance(cache: cache, settings: settings, debounceInterval: 0.05)

        let key = makeKey(60)
        try cache.writeRange(key: key, contentLength: 100,
                             range: ByteRange(lower: 0, upper: 99)!, data: Data(count: 100))
        clock.date = Date().addingTimeInterval(10 * 86400)
        fm.throwOnRemove = true  // evict 删除抛错 → 维护失败

        // trigger 触发 debounced 失败运行；waitForNextRun 注册后由失败路径唤醒。
        coord.trigger(.cacheWrite)
        let r = await coord.waitForNextRun()
        XCTAssertEqual(r.succeeded, false)
        XCTAssertEqual(r.runCount, 0)
        XCTAssertNil(coord.lastRunAt)
    }

    /// cancel 受控唤醒已注册的 waiter（不永久挂起），返回 succeeded=false。
    func testCancelWakesWaiter() async throws {
        let (coord, _, _, _, _) = try makeCoordinator(debounce: 0.05)
        let gate = Gate()
        coord._testInflightGate = { await gate.wait() }
        // 启动 runOnceNow，performRun 设置 inflight 后卡在 gate。
        async let firstRun: Void = coord.runOnceNow()
        await gate.waitUntilEntered()
        // inflight 期间注册 waitForNextRun（inflight 未结束，不会被运行唤醒）。
        async let waitResult: AudioCacheMaintenanceRunResult = coord.waitForNextRun()
        // 确定性等待 waiter 注册（不猜时序）。
        while coord._testRunWaiterCount == 0 { await Task.yield() }
        // cancel 唤醒所有 waiter。
        coord.cancel()
        let r = await waitResult
        XCTAssertEqual(r.succeeded, false)
        XCTAssertEqual(coord.runCount, 0)
        // 释放在飞任务，确保取消后的测试能完整退出。
        coord._testInflightGate = nil
        await gate.release()
        _ = await firstRun
    }
}

/// 测试门闩 actor：控制 performRun inflight 延长以确定性测试 trailing-run 与取消。
private actor Gate {
    private var entered = false
    private var released = false
    private var enterWaiter: CheckedContinuation<Void, Never>?
    private var continuation: CheckedContinuation<Void, Never>?

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { c in enterWaiter = c }
    }

    func wait() async {
        entered = true
        enterWaiter?.resume()
        enterWaiter = nil
        if released { return }
        await withCheckedContinuation { c in continuation = c }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
