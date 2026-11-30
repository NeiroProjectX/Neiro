import AVFoundation
import XCTest
@testable import Neiro

@MainActor
final class AudioEffectGraphTests: XCTestCase {
    func testDefaultsKeepOriginalAudioAndFlatEQ() {
        let graph = AudioEffectGraph()
        XCTAssertEqual(graph.settings, AudioEffectSettings())
        XCTAssertFalse(graph.settings.isEnabled)
        XCTAssertEqual(graph.availability, .idle)
        XCTAssertEqual(graph.effectiveGainDB, 0)
        XCTAssertNil(graph.pendingGainDB)
        XCTAssertEqual(graph.selectedEQPreset, .flat)
    }

    func testChannelModesHaveStableSerializedValues() {
        XCTAssertEqual(ChannelMode.allCases.map(\.rawValue), [0, 1, 2, 3, 4])
        XCTAssertEqual(VolumeThresholdMode.allCases.map(\.rawValue), [0, 1])
        XCTAssertEqual(AudioSceneMode.allCases.map(\.rawValue), [0, 1, 2, 3])
    }

    /// 页面身份保持 ASCII，显示文案独立；接入其它语言时只改 displayName。
    func testAudioEffectsPagesHaveStableIdentitiesAndSeparateLabels() {
        XCTAssertEqual(AudioEffectsPage.allCases.map(\.rawValue),
                       ["basic", "dynamics", "scene", "equalizer"])
        XCTAssertEqual(AudioEffectsPage.allCases.map(\.displayName),
                       ["基础调节", "音量阈值", "场景效果", "均衡调节"])
        XCTAssertFalse(AudioEffectsPage.allCases.map(\.rawValue).contains { rawValue in
            rawValue.unicodeScalars.contains { $0.value > 0x7F }
        }, "页面身份不得包含非 ASCII 字符")
    }

    func testExtendedSettingsPublishIntoNativeSnapshotAndPersistAsOneConfiguration() throws {
        let store = AudioEffectsSettingsStore()
        let graph = AudioEffectGraph(settingsStore: store)
        graph.setEnabled(true)
        graph.setChannelMode(.mono)
        graph.setVolumeThresholdEnabled(true)
        graph.setVolumeThresholdMode(.normalize)
        graph.setVolumeThresholdLowerDB(-40)
        graph.setVolumeThresholdUpperDB(-12)
        graph.setVolumeThresholdTargetDB(-24)
        graph.setVolumeThresholdMaxBoostDB(3)
        graph.setSceneMode(.telephone)
        graph.setSceneMix(0.75)
        graph.setStereoWidth(1.5)
        graph.setOrbitEnabled(true)
        graph.setOrbitSpeed(45)
        graph.setOrbitDepth(0.8)
        graph.setGainDB(6)

        var native = graph.makeParameters()
        XCTAssertTrue(native.enabled)
        XCTAssertEqual(native.channelMode, 4)
        XCTAssertTrue(native.volumeThresholdEnabled)
        XCTAssertEqual(native.volumeThresholdMode, 1)
        XCTAssertEqual(native.volumeLowerDB, -40)
        XCTAssertEqual(native.volumeUpperDB, -12)
        XCTAssertEqual(native.volumeTargetDB, -24)
        XCTAssertEqual(native.volumeMaxBoostDB, 3)
        XCTAssertEqual(native.sceneMode, 3)
        XCTAssertEqual(native.sceneMix, 0.75)
        XCTAssertEqual(native.stereoWidth, 1.5)
        XCTAssertTrue(native.orbitEnabled)
        XCTAssertEqual(native.orbitSpeed, 45)
        XCTAssertEqual(native.orbitDepth, 0.8)
        XCTAssertEqual(native.gainDB, 0, "未确认的手动增益不能进入实时参数")
        let context = try XCTUnwrap(NeiroDSPCreate(&native, 0), "Swift 参数必须通过生产 C 边界校验")
        NeiroDSPDestroy(context)
        XCTAssertEqual(try store.load(), graph.settings)

        graph.resetEffects()
        var defaults = AudioEffectSettings()
        defaults.isEnabled = true
        XCTAssertEqual(graph.settings, defaults)
        XCTAssertEqual(try store.load(), defaults)
        native = graph.makeParameters()
        XCTAssertTrue(native.enabled)
        XCTAssertFalse(native.volumeThresholdEnabled)
        XCTAssertEqual(native.sceneMode, 0)
        XCTAssertEqual(native.stereoWidth, 1)
        XCTAssertFalse(native.orbitEnabled)
        XCTAssertNil(graph.pendingGainDB)
    }

    func testInvalidExtendedControlsDoNotReplaceSettingsOrPublishRevision() throws {
        let store = AudioEffectsSettingsStore()
        let graph = AudioEffectGraph(settingsStore: store)
        graph.setVolumeThresholdEnabled(true)
        let original = graph.settings
        let revision = graph.makeParameters().revision
        let changes: [() -> Void] = [
            { graph.setVolumeThresholdLowerDB(-61) },
            { graph.setVolumeThresholdUpperDB(-25) },
            { graph.setVolumeThresholdTargetDB(.nan) },
            { graph.setVolumeThresholdMaxBoostDB(13) },
            { graph.setSceneMix(1.1) }, { graph.setStereoWidth(.infinity) },
            { graph.setOrbitSpeed(91) }, { graph.setOrbitDepth(-0.1) }
        ]
        for change in changes {
            change()
            XCTAssertEqual(graph.settings, original)
            XCTAssertEqual(graph.makeParameters().revision, revision)
            XCTAssertEqual(try store.load(), original)
            XCTAssertNotNil(graph.lastError)
        }
        graph.setVolumeThresholdLowerDB(-6)
        XCTAssertNil(graph.lastError)
        graph.setVolumeThresholdUpperDB(-24)
        XCTAssertEqual(graph.settings.volumeLowerDB, -6)
        XCTAssertEqual(graph.settings.volumeUpperDB, -6)
        XCTAssertNotNil(graph.lastError, "上下限各自合法但顺序错误仍须拒绝")
    }

    func testInvalidParametersAreRejectedAndReported() {
        let graph = AudioEffectGraph()
        graph.setBalance(.nan)
        XCTAssertEqual(graph.settings.balance, 0)
        XCTAssertNotNil(graph.lastError)
        XCTAssertEqual(graph.setGainDB(.infinity), .rejected)
        XCTAssertEqual(graph.setGainDB(13), .rejected)
        XCTAssertEqual(graph.effectiveGainDB, 0)
        // 十段布局下下标 10 已越界；越界索引必须被拒绝且不改动任何频段。
        graph.setEQBand(index: AudioEQBand.frequencies.count, gainDB: 0)
        graph.setEQBand(index: 0, gainDB: .nan)
        XCTAssertEqual(graph.settings.eqGains, Array(repeating: 0, count: AudioEQBand.frequencies.count))
        XCTAssertNotNil(graph.lastError)
        graph.setBalance(0.25)
        XCTAssertNil(graph.lastError)
    }

    func testPositiveGainKeepsEffectiveValueUntilConfirmation() {
        let graph = AudioEffectGraph()
        XCTAssertEqual(graph.setGainDB(-6), .applied)
        XCTAssertEqual(graph.setGainDB(6), .requiresConfirmation)
        XCTAssertEqual(graph.settings.gainDB, 6)
        XCTAssertEqual(graph.effectiveGainDB, -6)
        XCTAssertEqual(graph.pendingGainDB, 6)
        XCTAssertTrue(graph.pendingPositiveGainConfirmation)
        XCTAssertEqual(graph.setGainDB(9), .requiresConfirmation)
        graph.confirmPendingGain()
        XCTAssertEqual(graph.effectiveGainDB, 9)
        XCTAssertNil(graph.pendingGainDB)
        XCTAssertEqual(graph.setGainDB(12), .applied)
    }

    func testContinuousAdjustmentCanCommitOnlyOnRelease() throws {
        let store = AudioEffectsSettingsStore()
        let graph = AudioEffectGraph(settingsStore: store)

        graph.setBalance(0.5, persist: false)
        XCTAssertEqual(graph.settings.balance, 0.5)
        XCTAssertEqual(try store.load()?.balance ?? 0, 0)

        graph.setBalance(0.5)
        XCTAssertEqual(try store.load()?.balance, 0.5)
    }

    func testPresetsCannotBypassPositiveGainConfirmation() {
        let graph = AudioEffectGraph()
        XCTAssertEqual(graph.setGainDB(6), .requiresConfirmation)
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "未确认增益"))
        XCTAssertEqual(graph.userPresets.first?.snapshot.gainDB, 0)

        var unsafe = AudioEffectSettings()
        unsafe.gainDB = 6
        let preset = AudioEffectPreset(name: "外部预设", snapshot: unsafe)
        graph.applyPreset(preset)
        XCTAssertEqual(graph.settings.gainDB, 6)
        XCTAssertEqual(graph.effectiveGainDB, 0)
        XCTAssertEqual(graph.pendingGainDB, 6)
    }

    func testCancelAndNonpositiveUpdateClearPendingTarget() {
        let graph = AudioEffectGraph()
        graph.setGainDB(-3)
        graph.setGainDB(6)
        graph.cancelPendingGain()
        XCTAssertEqual(graph.settings.gainDB, -3)
        XCTAssertEqual(graph.effectiveGainDB, -3)
        graph.setGainDB(12)
        XCTAssertEqual(graph.setGainDB(0), .applied)
        XCTAssertNil(graph.pendingGainDB)
        graph.confirmPendingGain()
        XCTAssertEqual(graph.effectiveGainDB, 0)
        XCTAssertEqual(graph.setGainDB(3), .requiresConfirmation)
    }

    func testEveryLaunchReconfirmsSavedPositiveGainEvenWhenDisabled() throws {
        let store = AudioEffectsSettingsStore()
        let first = AudioEffectGraph(settingsStore: store)
        first.setGainDB(6)
        first.confirmPendingGain()
        first.setEnabled(false)
        let second = AudioEffectGraph(settingsStore: store)
        XCTAssertEqual(second.settings.gainDB, 6)
        XCTAssertEqual(second.effectiveGainDB, 0)
        XCTAssertEqual(second.pendingGainDB, 6)
        second.setEnabled(true)
        XCTAssertEqual(second.effectiveGainDB, 0)
        second.cancelPendingGain()
        XCTAssertEqual(try store.load()?.gainDB, 0)
    }

    func testEQPresetsAndResetKeepSwitchIntent() throws {
        let graph = AudioEffectGraph()
        graph.setEnabled(true)
        graph.setEQPreset(.vocalEnhance)
        XCTAssertEqual(graph.settings.eqGains, try XCTUnwrap(AudioEQPreset.vocalEnhance.gains))
        XCTAssertTrue(graph.settings.eqEnabled)
        XCTAssertEqual(graph.selectedEQPreset, .vocalEnhance)
        graph.setEQBand(index: 0, gainDB: 1.5)
        XCTAssertEqual(graph.selectedEQPreset, .custom)
        graph.setChannelMode(.swap)
        graph.setBalance(-1)
        graph.setGainDB(12)
        graph.resetEffects()
        var expected = AudioEffectSettings()
        expected.isEnabled = true
        XCTAssertEqual(graph.settings, expected)
        XCTAssertEqual(graph.effectiveGainDB, 0)
        XCTAssertNil(graph.pendingGainDB)
    }

    private func loadStereoTrack() async throws -> (AVPlayerItem, AVAssetTrack) {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "test_stereo", withExtension: "wav"))
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        return (AVPlayerItem(asset: asset), track)
    }

    func testAttachmentRejectsForeignTrackAndExistingMix() async throws {
        let (item, track) = try await loadStereoTrack()
        let (otherItem, _) = try await loadStereoTrack()
        let graph = AudioEffectGraph()
        XCTAssertThrowsError(try graph.attach(to: otherItem, track: track)) {
            XCTAssertEqual($0 as? AudioEffectGraphError, .trackMismatch)
        }
        let foreignMix = AVMutableAudioMix()
        item.audioMix = foreignMix
        XCTAssertThrowsError(try graph.attach(to: item, track: track)) {
            XCTAssertEqual($0 as? AudioEffectGraphError, .existingAudioMix)
        }
        XCTAssertNotNil(item.audioMix)
    }

    func testDynamicUpdatesDoNotReplaceTapOrItemMix() async throws {
        let (item, track) = try await loadStereoTrack()
        let graph = AudioEffectGraph()
        try graph.attach(to: item, track: track)
        defer { graph.retireAllAttachments() }
        let tap = try XCTUnwrap(item.audioMix?.inputParameters.first?.audioTapProcessor)
        graph.setEnabled(true)
        graph.setBalance(1)
        graph.setChannelMode(.leftOnly)
        graph.setGainDB(-6)
        graph.setEQPreset(.bassBoost)
        XCTAssertTrue(item.audioMix?.inputParameters.first?.audioTapProcessor === tap)
        XCTAssertEqual(graph.availability, .attached)
        XCTAssertThrowsError(try graph.attach(to: item, track: track)) {
            XCTAssertEqual($0 as? AudioEffectGraphError, .alreadyAttached)
        }
    }

    func testRetiringOldItemDoesNotResetNewItemOrSettings() async throws {
        let (oldItem, oldTrack) = try await loadStereoTrack()
        let (newItem, newTrack) = try await loadStereoTrack()
        let graph = AudioEffectGraph()
        graph.setChannelMode(.swap)
        graph.setGainDB(-3)
        try graph.attach(to: oldItem, track: oldTrack)
        try graph.attach(to: newItem, track: newTrack)
        graph.retireAttachment(for: oldItem)
        XCTAssertNil(oldItem.audioMix)
        XCTAssertNotNil(newItem.audioMix)
        XCTAssertEqual(graph.availability, .attached)
        graph.markFailed("test failure")
        graph.refreshDiagnostics(for: oldItem)
        XCTAssertEqual(graph.availability, .failed("test failure"))
        XCTAssertEqual(graph.settings.channelMode, .swap)
        XCTAssertEqual(graph.effectiveGainDB, -3)
        graph.retireAllAttachments()
        XCTAssertNil(newItem.audioMix)
    }

    func testRetirementLeavesForeignReplacementMixAlone() async throws {
        let (item, track) = try await loadStereoTrack()
        let graph = AudioEffectGraph()
        try graph.attach(to: item, track: track)
        let foreign = AVMutableAudioMix()
        item.audioMix = foreign
        graph.retireAttachment(for: item)
        XCTAssertNotNil(item.audioMix)
        XCTAssertTrue(item.audioMix?.inputParameters.isEmpty == true)
    }

    // MARK: - 声像摇杆 (F08) 单元测试

    func testSetSoundstageClampsCoordinatesWithinValidBounds() {
        let graph = AudioEffectGraph()
        graph.setSoundstage(balance: -0.5, stereoWidth: 1.5)
        XCTAssertEqual(graph.settings.balance, -0.5)
        XCTAssertEqual(graph.settings.stereoWidth, 1.5)
        XCTAssertNil(graph.lastError)

        // 平衡越界钳位在 -1…1
        graph.setSoundstage(balance: -2.5, stereoWidth: 1.0)
        XCTAssertEqual(graph.settings.balance, -1.0)
        graph.setSoundstage(balance: 3.0, stereoWidth: 1.0)
        XCTAssertEqual(graph.settings.balance, 1.0)

        // 声场宽度越界钳位在 0…2
        graph.setSoundstage(balance: 0.0, stereoWidth: -1.0)
        XCTAssertEqual(graph.settings.stereoWidth, 0.0)
        graph.setSoundstage(balance: 0.0, stereoWidth: 4.5)
        XCTAssertEqual(graph.settings.stereoWidth, 2.0)

        // 非有限数值直接拒绝，保持原值并报错
        let current = graph.settings
        graph.setSoundstage(balance: .nan, stereoWidth: 1.0)
        XCTAssertEqual(graph.settings, current)
        XCTAssertNotNil(graph.lastError)

        graph.setSoundstage(balance: 0.0, stereoWidth: .infinity)
        XCTAssertEqual(graph.settings, current)
        XCTAssertNotNil(graph.lastError)

        // 严禁触碰增益参数
        graph.setGainDB(-6)
        graph.setSoundstage(balance: 0.2, stereoWidth: 1.8)
        XCTAssertEqual(graph.settings.gainDB, -6)
        XCTAssertEqual(graph.effectiveGainDB, -6)
        XCTAssertFalse(graph.pendingPositiveGainConfirmation)
    }

    func testSetSoundstagePersistFalseDoesNotWriteToSettingsStore() throws {
        let store = AudioEffectsSettingsStore()
        let graph = AudioEffectGraph(settingsStore: store)
        let initialStoreData = try store.load()

        // 模拟 30Hz 拖动中：persist == false，内存与实时生效，但不写磁盘
        graph.setSoundstage(balance: -0.7, stereoWidth: 0.5, persist: false)
        XCTAssertEqual(graph.settings.balance, -0.7)
        XCTAssertEqual(graph.settings.stereoWidth, 0.5)
        XCTAssertEqual(try store.load(), initialStoreData, "persist == false 必须跳过 settingsStore.save")

        // 模拟松手：persist == true，落盘一次
        graph.setSoundstage(balance: -0.7, stereoWidth: 0.5, persist: true)
        XCTAssertEqual(try store.load()?.balance, -0.7, "persist == true 必须落盘")
        XCTAssertEqual(try store.load()?.stereoWidth, 0.5, "persist == true 必须落盘")
    }

    func testSetSoundstageAutomaticallyDisablesOrbit() {
        let graph = AudioEffectGraph()
        graph.setOrbitEnabled(true)
        XCTAssertTrue(graph.settings.orbitEnabled)
        XCTAssertTrue(graph.makeParameters().orbitEnabled)

        // 调整声像位置自动关闭环绕
        graph.setSoundstage(balance: 0.3, stereoWidth: 1.2, persist: false)
        XCTAssertFalse(graph.settings.orbitEnabled, "调节声像摇杆必须自动关闭环绕")
        XCTAssertFalse(graph.makeParameters().orbitEnabled, "DSP 实时参数中的环绕必须同步关闭")

        // 再次开启后复位测试
        graph.setOrbitEnabled(true)
        graph.setSoundstage(balance: 0.0, stereoWidth: 1.0, persist: true)
        XCTAssertFalse(graph.settings.orbitEnabled, "复位声像时环绕也必须自动关闭")
        XCTAssertFalse(graph.makeParameters().orbitEnabled)
    }
}
