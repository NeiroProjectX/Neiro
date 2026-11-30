import XCTest
@testable import Neiro

@MainActor
final class AudioEffectsSettingsStoreTests: XCTestCase {
    func testMemoryStoresAreIndependentAndRoundTripAllFields() throws {
        let store = AudioEffectsSettingsStore()
        var settings = AudioEffectSettings()
        settings.isEnabled = true
        settings.balance = -0.5
        settings.channelMode = .rightOnly
        settings.gainDB = 6
        settings.eqEnabled = true
        settings.eqGains = [0, 4, 0, 2, 0, 0, 0, 0, 0, 0]
        settings.volumeThresholdEnabled = true
        settings.volumeThresholdMode = .normalize
        settings.volumeLowerDB = -40
        settings.volumeUpperDB = -12
        settings.volumeTargetDB = -24
        settings.volumeMaxBoostDB = 3
        settings.sceneMode = .underBlanket
        settings.sceneMix = 0.75
        settings.stereoWidth = 1.5
        settings.orbitEnabled = true
        settings.orbitSpeed = 45
        settings.orbitDepth = 0.8
        try store.save(settings)
        XCTAssertEqual(try store.load(), settings)
        XCTAssertNil(try AudioEffectsSettingsStore().load())
    }

    func testLegacyV1PreservesExistingSettingsAndDefaultsOnlyNewFields() throws {
        let suite = "AudioEffectsSettingsStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = Data(#"{"version":1,"settings":{"isEnabled":true,"balance":-0.5,"channelMode":3,"gainDB":-6,"eqEnabled":true,"eqGains":[4,2,0,0,0,0]}}"#.utf8)
        defaults.set(legacy, forKey: AudioEffectsSettingsStore.defaultKey)
        let store = AudioEffectsSettingsStore(userDefaults: defaults)
        var expected = AudioEffectSettings()
        expected.isEnabled = true
        expected.balance = -0.5
        expected.channelMode = .rightOnly
        expected.gainDB = -6
        expected.eqEnabled = true
        // 六段曲线按频点搬到十段：旧 [60,250,1k,4k,8k,16k] = 新下标 1,3,5,7,8,9。
        // 形状与音色不变，新增的 31/125/500/2k 补零。
        expected.eqGains = [0, 4, 0, 2, 0, 0, 0, 0, 0, 0]
        XCTAssertEqual(try store.load(), expected)
        // 迁移必须写回规范化形式，否则每次启动都要再迁一次。
        let migratedData = try XCTUnwrap(defaults.data(forKey: AudioEffectsSettingsStore.defaultKey))
        let migratedSettings = try XCTUnwrap(
            (try JSONSerialization.jsonObject(with: migratedData) as? [String: Any])?["settings"] as? [String: Any])
        XCTAssertEqual((migratedSettings["eqGains"] as? [Double])?.count, AudioEQBand.frequencies.count)
        try store.save(expected)
        XCTAssertEqual(try store.load(), expected)
        let migrated = try XCTUnwrap(defaults.data(forKey: AudioEffectsSettingsStore.defaultKey))
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: migrated) as? [String: Any])
        let settings = try XCTUnwrap(envelope["settings"] as? [String: Any])
        XCTAssertEqual(settings["volumeThresholdMode"] as? Int, 0)
        XCTAssertEqual(settings["sceneMode"] as? Int, 0)
        XCTAssertEqual(settings["stereoWidth"] as? Double, 1)
    }

    /// 六段增益的搬运必须与 DSP 的十段频点表同源（映射在 C 侧的
    /// `NeiroDSPMigrateEQGains`），这里断言逐项落位。
    func testLegacySixBandGainsLandOnTheMatchingTenBandFrequencies() {
        let migrated = AudioEffectSettings.migrateLegacyEQGains([1, 2, 3, 4, 5, 6])
        XCTAssertEqual(migrated, [0, 1, 0, 2, 0, 3, 0, 4, 5, 6])
        XCTAssertEqual(migrated.count, AudioEQBand.frequencies.count)
        // 老频点必须逐个对上：60→60、250→250、1k→1k、4k→4k、8k→8k、16k→16k。
        for (index, legacyFrequency) in AudioEQBand.legacyFrequencies.enumerated() {
            guard let target = AudioEQBand.frequencies.firstIndex(of: legacyFrequency) else {
                return XCTFail("十段表里找不到老频点 \(legacyFrequency)")
            }
            XCTAssertEqual(migrated[target], Float(index + 1),
                           "\(legacyFrequency) Hz 的旧值没有落在同名新频点上")
        }
    }

    /// 段数既不是 6 也不是 10 的存储必须报错，不能被静默截断或补零。
    func testStoredEQGainsOfAnUnknownLengthAreRejected() throws {
        let suite = "AudioEffectsSettingsStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let broken = Data(#"{"version":1,"settings":{"isEnabled":true,"balance":0,"channelMode":0,"gainDB":0,"eqEnabled":true,"eqGains":[1,2,3]}}"#.utf8)
        defaults.set(broken, forKey: AudioEffectsSettingsStore.defaultKey)
        let store = AudioEffectsSettingsStore(userDefaults: defaults)
        XCTAssertThrowsError(try store.load())
    }

    func testNewFieldsRejectNullWrongTypesUnknownModesAndInvalidRanges() throws {
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(AudioEffectSettings())) as? [String: Any])
        let invalid: [(String, Any)] = [
            ("volumeThresholdEnabled", NSNull()), ("volumeThresholdEnabled", "true"),
            ("volumeThresholdMode", 2), ("sceneMode", 4), ("channelMode", 5),
            ("volumeLowerDB", -61), ("volumeUpperDB", 1), ("volumeLowerDB", -5),
            ("volumeUpperDB", -25), ("volumeTargetDB", -37), ("volumeTargetDB", -5),
            ("volumeMaxBoostDB", -1), ("volumeMaxBoostDB", 13),
            ("sceneMix", -0.1), ("sceneMix", 1.1), ("stereoWidth", -0.1), ("stereoWidth", 2.1),
            ("orbitEnabled", "false"), ("orbitSpeed", -1), ("orbitSpeed", 91),
            ("orbitDepth", NSNull()), ("orbitDepth", 1.1)
        ]
        for (key, value) in invalid {
            var changed = original
            changed[key] = value
            let data = try JSONSerialization.data(withJSONObject: changed)
            XCTAssertThrowsError(try JSONDecoder().decode(AudioEffectSettings.self, from: data), key)
        }
        var reversedBounds = original
        reversedBounds["volumeLowerDB"] = -6
        reversedBounds["volumeUpperDB"] = -24
        let reversed = try JSONSerialization.data(withJSONObject: reversedBounds)
        XCTAssertThrowsError(try JSONDecoder().decode(AudioEffectSettings.self, from: reversed))

        for key in ["isEnabled", "balance", "channelMode", "gainDB", "eqEnabled", "eqGains"] {
            var missingOriginalField = original
            missingOriginalField.removeValue(forKey: key)
            let data = try JSONSerialization.data(withJSONObject: missingOriginalField)
            XCTAssertThrowsError(try JSONDecoder().decode(AudioEffectSettings.self, from: data), key)
        }
    }

    func testEveryNewNumericFieldRejectsNonfiniteValuesBeforePersisting() throws {
        let store = AudioEffectsSettingsStore()
        let original = AudioEffectSettings()
        try store.save(original)
        let fields: [WritableKeyPath<AudioEffectSettings, Float>] = [
            \.volumeLowerDB, \.volumeUpperDB, \.volumeTargetDB, \.volumeMaxBoostDB,
            \.sceneMix, \.stereoWidth, \.orbitSpeed, \.orbitDepth
        ]
        for field in fields {
            for value in [Float.nan, .infinity, -.infinity] {
                var changed = original
                changed[keyPath: field] = value
                XCTAssertThrowsError(try store.save(changed))
                XCTAssertEqual(try store.load(), original)
            }
        }
    }

    func testInvalidSaveDoesNotReplaceStoredSettings() throws {
        let store = AudioEffectsSettingsStore()
        let original = AudioEffectSettings()
        try store.save(original)
        var invalid = original
        invalid.eqGains = [1, 2]
        XCTAssertThrowsError(try store.save(invalid))
        invalid = original
        invalid.balance = .nan
        XCTAssertThrowsError(try store.save(invalid))
        XCTAssertEqual(try store.load(), original)
    }

    func testCorruptionUsesExplicitDefaultsAndRetainsDiagnosticDuringPreparation() throws {
        let suite = "AudioEffectsSettingsStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("broken-json".utf8), forKey: AudioEffectsSettingsStore.defaultKey)
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore(userDefaults: defaults))
        XCTAssertEqual(graph.settings, AudioEffectSettings())
        XCTAssertNotNil(graph.lastError)
        graph.markPreparing()
        XCTAssertNotNil(graph.lastError)
    }

    func testUnsupportedVersionAndInvalidValuesAreNotSilentlyAccepted() throws {
        let suite = "AudioEffectsSettingsStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AudioEffectsSettingsStore(userDefaults: defaults)
        try store.save(AudioEffectSettings())
        let data = try XCTUnwrap(defaults.data(forKey: AudioEffectsSettingsStore.defaultKey))
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        envelope["version"] = 99
        defaults.set(try JSONSerialization.data(withJSONObject: envelope), forKey: AudioEffectsSettingsStore.defaultKey)
        XCTAssertThrowsError(try store.load()) {
            XCTAssertEqual($0 as? AudioEffectsSettingsError, .unsupportedVersion(99))
        }
        envelope["version"] = 1
        var settings = try XCTUnwrap(envelope["settings"] as? [String: Any])
        settings["gainDB"] = 100
        envelope["settings"] = settings
        defaults.set(try JSONSerialization.data(withJSONObject: envelope), forKey: AudioEffectsSettingsStore.defaultKey)
        XCTAssertThrowsError(try store.load())
        defaults.set("unexpected-type", forKey: AudioEffectsSettingsStore.defaultKey)
        XCTAssertThrowsError(try store.load())
    }
}
