import XCTest
@testable import Neiro

/// 验证音频缓存设置的持久化、遗留值迁移、输入拒绝与回调语义。
/// 覆盖：默认值（2000 MB / 3 天）、新档位持久化往返、旧 256 MiB 步进遗留值迁移到最近新档位
/// （平局取低）并回写稳定、非档非遗留值回退默认并清脏 key、onSettingsChanged 回调、
/// 非法 retention 不消费、相同值不重复触发、NSNumber/Int64 往返。
/// 不依赖真实磁盘缓存；UserDefaults 用独立 suite 隔离，tearDown 清理。
@MainActor
final class AudioCacheSettingsTests: XCTestCase {

    private var suite: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "NeiroAudioCacheSettingsTests-\(UUID().uuidString)"
        suite = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        suite.removePersistentDomain(forName: suiteName)
        suite = nil
        suiteName = nil
        try await super.tearDown()
    }

    // MARK: - 默认值

    func testDefaultsAre2000MBAnd3Days() {
        let s = AudioCacheSettings(defaults: suite)
        XCTAssertEqual(s.capacity.bytes, AudioCacheCapacity.defaultBytes, "默认 2000 MB")
        XCTAssertEqual(s.capacity.bytes, 2_000_000_000)
        XCTAssertEqual(s.retention, .days(3))
    }

    // MARK: - 新档位持久化往返（不触发迁移）

    func testCapacityPersistenceRoundTrip() {
        let s1 = AudioCacheSettings(defaults: suite)
        XCTAssertTrue(s1.setCapacity(AudioCacheCapacity(bytes: 5_000_000_000)!))
        // 新实例同 suite 应读到 5000MB（新档不迁移）。
        let s2 = AudioCacheSettings(defaults: suite)
        XCTAssertEqual(s2.capacity.bytes, 5_000_000_000)
    }

    func testRetentionUnlimitedPersistenceRoundTrip() {
        let s1 = AudioCacheSettings(defaults: suite)
        XCTAssertTrue(s1.setRetention(.unlimited))
        let s2 = AudioCacheSettings(defaults: suite)
        XCTAssertEqual(s2.retention, .unlimited)
    }

    func testRetentionDays90PersistenceRoundTrip() {
        let s1 = AudioCacheSettings(defaults: suite)
        XCTAssertTrue(s1.setRetention(.days(90)))
        let s2 = AudioCacheSettings(defaults: suite)
        XCTAssertEqual(s2.retention, .days(90))
    }

    // MARK: - 旧 256 MiB 步进遗留值迁移到最近新档位（平局取低）并回写

    func testLegacy256MiBMigratedTo300MB() {
        suite.set(268_435_456, forKey: AudioCacheSettings.capacityKey)
        let s = AudioCacheSettings(defaults: suite)
        XCTAssertEqual(s.capacity.bytes, 300_000_000, "256MiB → 最近档 300MB")
        XCTAssertEqual((suite.object(forKey: AudioCacheSettings.capacityKey) as? NSNumber)?.int64Value,
                       300_000_000, "迁移值回写")
    }

    func testLegacy1GiBMigratedTo1000MB() {
        suite.set(1_073_741_824, forKey: AudioCacheSettings.capacityKey)
        let s = AudioCacheSettings(defaults: suite)
        XCTAssertEqual(s.capacity.bytes, 1_000_000_000, "1GiB → 1000MB")
        XCTAssertEqual((suite.object(forKey: AudioCacheSettings.capacityKey) as? NSNumber)?.int64Value,
                       1_000_000_000, "回写")
    }

    func testLegacy2GiBMigratedTo2250MB() {
        suite.set(2_147_483_648, forKey: AudioCacheSettings.capacityKey)
        let s = AudioCacheSettings(defaults: suite)
        XCTAssertEqual(s.capacity.bytes, 2_250_000_000, "2GiB → 2250MB（非 2000MB）")
        XCTAssertEqual((suite.object(forKey: AudioCacheSettings.capacityKey) as? NSNumber)?.int64Value,
                       2_250_000_000, "回写")
    }

    func testLegacy5GiBMigratedTo5000MB() {
        suite.set(5_368_709_120, forKey: AudioCacheSettings.capacityKey)
        let s = AudioCacheSettings(defaults: suite)
        XCTAssertEqual(s.capacity.bytes, 5_000_000_000, "5GiB → 5000MB")
        XCTAssertEqual((suite.object(forKey: AudioCacheSettings.capacityKey) as? NSNumber)?.int64Value,
                       5_000_000_000, "回写")
    }

    /// 迁移回写后再次加载稳定命中新档位，不再进入迁移分支。
    func testMigrationWriteBackStable() {
        suite.set(268_435_456, forKey: AudioCacheSettings.capacityKey)
        let s1 = AudioCacheSettings(defaults: suite)
        XCTAssertEqual(s1.capacity.bytes, 300_000_000, "首次迁移到 300MB")
        let s2 = AudioCacheSettings(defaults: suite)
        XCTAssertEqual(s2.capacity.bytes, 300_000_000, "稳定命中 300MB，不再迁移")
    }

    /// 新档位值不迁移（isLegacyCapacityBytes=false），直接使用，key 不变。
    func testNewOptionNotMigrated() {
        suite.set(2_000_000_000, forKey: AudioCacheSettings.capacityKey)
        let s = AudioCacheSettings(defaults: suite)
        XCTAssertEqual(s.capacity.bytes, 2_000_000_000, "新档直接使用")
        XCTAssertEqual((suite.object(forKey: AudioCacheSettings.capacityKey) as? NSNumber)?.int64Value,
                       2_000_000_000, "key 不变")
    }

    // MARK: - 非档非遗留值回退默认并清脏 key

    func testCorruptedCapacityFallsBackAndCleansDirtyKey() {
        // 写入非档非遗留脏值（100 字节，远低于最小档 100MB）。
        suite.set(100, forKey: AudioCacheSettings.capacityKey)
        let s = AudioCacheSettings(defaults: suite)
        XCTAssertEqual(s.capacity.bytes, AudioCacheCapacity.defaultBytes)
        XCTAssertNil(suite.object(forKey: AudioCacheSettings.capacityKey))
    }

    func testNonOptionNonLegacyCapacityFallsBack() {
        // 250MB 既非 27 档之一，也非 256MiB 步进遗留值 → 回退默认。
        suite.set(250_000_000, forKey: AudioCacheSettings.capacityKey)
        let s = AudioCacheSettings(defaults: suite)
        XCTAssertEqual(s.capacity.bytes, AudioCacheCapacity.defaultBytes)
        XCTAssertNil(suite.object(forKey: AudioCacheSettings.capacityKey), "清脏 key")
    }

    func testCorruptedRetentionFallsBackAndCleansDirtyKey() {
        // 2 天不在白名单。
        suite.set(2, forKey: AudioCacheSettings.retentionKey)
        let s = AudioCacheSettings(defaults: suite)
        XCTAssertEqual(s.retention, .days(3))
        XCTAssertNil(suite.object(forKey: AudioCacheSettings.retentionKey))
    }

    func testZeroRetentionLoadsAsUnlimited() {
        suite.set(0, forKey: AudioCacheSettings.retentionKey)
        let s = AudioCacheSettings(defaults: suite)
        XCTAssertEqual(s.retention, .unlimited)
    }

    func testWrongTypeRetentionFallsBack() {
        suite.set("oops", forKey: AudioCacheSettings.retentionKey)
        let s = AudioCacheSettings(defaults: suite)
        XCTAssertEqual(s.retention, .days(3))
    }

    // MARK: - NSNumber/Int64 读取稳定性

    func testLargeCapacityInt64RoundTrip() {
        // 10GB（最大档）远超 Int32 上限，验证 Int64 bridge 稳定，且新档不迁移。
        let s1 = AudioCacheSettings(defaults: suite)
        XCTAssertTrue(s1.setCapacity(AudioCacheCapacity(bytes: 10_000_000_000)!))
        let s2 = AudioCacheSettings(defaults: suite)
        XCTAssertEqual(s2.capacity.bytes, 10_000_000_000)
    }

    // MARK: - Store 不变量：只持有新档位

    /// setCapacity 拒绝遗留 256MiB 值：返回 false、不持久化、不触发回调、capacity 不变。
    func testSetCapacityRejectsLegacy() {
        let s = AudioCacheSettings(defaults: suite)
        let before = s.capacity
        var calls = 0
        s.onSettingsChanged = { calls += 1 }
        let result = s.setCapacity(AudioCacheCapacity(bytes: 268_435_456)!)
        XCTAssertFalse(result, "遗留值拒绝")
        XCTAssertEqual(s.capacity, before, "capacity 不变")
        XCTAssertEqual(calls, 0, "不触发回调")
        // 未持久化：全新 suite 默认值不写 key，拒绝后 key 仍为 nil。
        XCTAssertNil(suite.object(forKey: AudioCacheSettings.capacityKey))
    }

    func testSetCapacityRejectsLegacy1GiB() {
        let s = AudioCacheSettings(defaults: suite)
        var calls = 0
        s.onSettingsChanged = { calls += 1 }
        XCTAssertFalse(s.setCapacity(AudioCacheCapacity(bytes: 1_073_741_824)!), "遗留 1GiB 拒绝")
        XCTAssertEqual(s.capacity.bytes, AudioCacheCapacity.defaultBytes, "仍默认 2000MB")
        XCTAssertEqual(calls, 0)
    }

    /// Store 不变量：经任意 setCapacity 后 capacity.bytes 始终为 optionsBytes 档位。
    func testStoreCapacityInvariantAlwaysOption() {
        let s = AudioCacheSettings(defaults: suite)
        XCTAssertTrue(AudioCacheCapacity.isOptionBytes(s.capacity.bytes), "默认为档位")
        s.setCapacity(AudioCacheCapacity(bytes: 1_500_000_000)!)
        XCTAssertTrue(AudioCacheCapacity.isOptionBytes(s.capacity.bytes))
        s.setCapacity(AudioCacheCapacity(bytes: 268_435_456)!)
        XCTAssertTrue(AudioCacheCapacity.isOptionBytes(s.capacity.bytes), "拒绝遗留后仍为档位")
        s.setCapacity(AudioCacheCapacity(bytes: 5_000_000_000)!)
        XCTAssertTrue(AudioCacheCapacity.isOptionBytes(s.capacity.bytes))
    }

    // MARK: - 非法 retention 不消费

    func testInvalidRetentionDays2NotConsumed() {
        let s = AudioCacheSettings(defaults: suite)
        let before = s.retention
        var calls = 0
        s.onSettingsChanged = { calls += 1 }
        // 非白名单 .days(2) 必须被拒绝。
        let result = s.setRetention(.days(2))
        XCTAssertFalse(result)
        XCTAssertEqual(s.retention, before)
        XCTAssertEqual(calls, 0)
        XCTAssertNil(suite.object(forKey: AudioCacheSettings.retentionKey))
    }

    // MARK: - 相同值不重复触发 maintenance

    func testSameCapacityNoOpNoCallback() {
        let s = AudioCacheSettings(defaults: suite)
        XCTAssertTrue(s.setCapacity(AudioCacheCapacity(bytes: 1_000_000_000)!))
        var calls = 0
        s.onSettingsChanged = { calls += 1 }
        XCTAssertFalse(s.setCapacity(AudioCacheCapacity(bytes: 1_000_000_000)!))
        XCTAssertEqual(calls, 0)
    }

    func testSameRetentionNoOpNoCallback() {
        let s = AudioCacheSettings(defaults: suite)
        XCTAssertTrue(s.setRetention(.days(7)))
        var calls = 0
        s.onSettingsChanged = { calls += 1 }
        XCTAssertFalse(s.setRetention(.days(7)))
        XCTAssertEqual(calls, 0)
    }

    func testSameUnlimitedNoOpNoCallback() {
        let s = AudioCacheSettings(defaults: suite)
        XCTAssertTrue(s.setRetention(.unlimited))
        var calls = 0
        s.onSettingsChanged = { calls += 1 }
        XCTAssertFalse(s.setRetention(.unlimited))
        XCTAssertEqual(calls, 0)
    }

    // MARK: - onSettingsChanged 回调

    func testOnSettingsChangedFiresOnCapacity() {
        let s = AudioCacheSettings(defaults: suite)
        var calls = 0
        s.onSettingsChanged = { calls += 1 }
        s.setCapacity(AudioCacheCapacity(bytes: 1_000_000_000)!)
        XCTAssertEqual(calls, 1)
    }

    func testOnSettingsChangedFiresOnRetention() {
        let s = AudioCacheSettings(defaults: suite)
        var calls = 0
        s.onSettingsChanged = { calls += 1 }
        s.setRetention(.unlimited)
        XCTAssertEqual(calls, 1)
    }

    func testOnSettingsChangedNilByDefault() {
        let s = AudioCacheSettings(defaults: suite)
        // 未设置回调时设置值不应崩溃。
        s.setCapacity(AudioCacheCapacity(bytes: 1_000_000_000)!)
        s.setRetention(.days(7))
    }
}
