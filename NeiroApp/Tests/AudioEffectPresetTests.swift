import XCTest
@testable import Neiro

/// 预设系统：出厂预设、用户自定义快照、持久化与名称校验。
/// 这些是纯数据层断言，不需要真机。
@MainActor
final class AudioEffectPresetTests: XCTestCase {
    // MARK: - 快照语义

    /// 预设必须是"整份设置的快照"，应用后上面的每项都要落到设置里。
    func testApplyingPresetReplacesEveryEffectSetting() {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        graph.setBalance(-0.4)
        graph.setChannelMode(.mono)
        graph.setGainDB(-3)
        graph.setStereoWidth(1.6)
        graph.setSceneMode(.bathroom)
        graph.setOrbitEnabled(true)

        graph.applyFactoryPreset(.clearVoice)

        XCTAssertEqual(graph.settings.eqEnabled, true)
        XCTAssertEqual(graph.settings.eqGains, AudioEffectFactoryPreset.clearVoice.snapshot().eqGains)
        // 预设是整份替换：声道、场景等不在预设里的项也要回到该预设的值。
        XCTAssertEqual(graph.settings.channelMode, .normal)
        XCTAssertEqual(graph.settings.sceneMode, .off)
        XCTAssertFalse(graph.settings.orbitEnabled)
        XCTAssertEqual(graph.settings.balance, 0)
        XCTAssertEqual(graph.settings.stereoWidth, 1)
        XCTAssertTrue(graph.settings.isEnabled, "应用预设必须让用户看到效果")
    }

    /// 快照不得嵌套预设列表：否则一个预设会递归内嵌整棵预设树。
    func testPresetSnapshotNeverCarriesThePresetList() {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "甲"))
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "乙"))
        XCTAssertEqual(graph.settings.userPresets.count, 2)
        for preset in graph.settings.userPresets {
            XCTAssertTrue(preset.snapshot.userPresets.isEmpty,
                          "预设快照里不得再带预设列表")
        }
    }

    /// 应用预设不能吃掉用户其它的自定义预设。
    func testApplyingPresetKeepsOtherUserPresets() throws {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "甲"))
        graph.setStereoWidth(1.4)
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "乙"))

        graph.applyFactoryPreset(.sleepDeep)
        XCTAssertEqual(graph.userPresets.map(\.name), ["乙", "甲"], "出厂预设不得清空用户预设")
        XCTAssertEqual(graph.settings.userPresets.count, 2)

        let first = try XCTUnwrap(graph.userPresets.first { $0.name == "甲" })
        graph.applyPreset(first)
        XCTAssertEqual(graph.settings.userPresets.count, 2, "应用用户预设同样保留列表")
        XCTAssertEqual(graph.userPresets.map(\.name), ["乙", "甲"])
    }

    // MARK: - 选中状态

    /// 点一个出厂预设后，界面要能立刻看出"就是它被选中"：
    /// 设置必须真的变了，且选中态查询必须命中同一个预设。
    /// 这条断言守的是"点选没有反馈"那类问题——如果 apply 没有改动设置，
    /// 或者选中态比较漏掉了新增字段，这里会失败。
    func testTappingAFactoryPresetUpdatesSettingsAndSelectionImmediately() {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        XCTAssertNil(graph.selectedFactoryPreset, "默认状态不该命中任何出厂预设")

        for preset in AudioEffectFactoryPreset.allCases {
            let before = graph.settings
            graph.applyFactoryPreset(preset)
            XCTAssertNotEqual(graph.settings, before,
                              "\(preset.nameKey)：点选后设置必须有变化，否则界面不会有反馈")
            XCTAssertEqual(graph.selectedFactoryPreset, preset,
                           "\(preset.nameKey)：点选后必须命中它自己，网格才知道画选中态")
            XCTAssertTrue(graph.settings.isEnabled, "\(preset.nameKey)：预设必须开启音效")
        }
    }

    /// 改一个频段就要掉出选中态——网格必须能表达"已改动"。
    func testEditingAfterAPresetClearsTheSelection() {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.applyFactoryPreset(.clearVoice)
        XCTAssertEqual(graph.selectedFactoryPreset, .clearVoice)
        graph.setEQBand(index: 0, gainDB: graph.settings.eqGains[0] + 1)
        XCTAssertNil(graph.selectedFactoryPreset, "改过参数后不该再显示某个预设被选中")
    }

    /// "重置"必须回到默认参数，但**不能删掉用户自建的预设**。
    ///
    /// 之前 `resetEffects()` 直接 `AudioEffectSettings()` 整份替换，连 `userPresets`
    /// 一起归零——用户点一次重置，自己攒的预设就没了。
    func testResetEffectsKeepsUserPresetsAndRestoresDefaults() {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        graph.setEQBand(index: 5, gainDB: 5)
        graph.setLowCutEnabled(true)
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "我的深夜设置"))
        XCTAssertEqual(graph.userPresets.map(\.name), ["我的深夜设置"])

        graph.resetEffects()

        XCTAssertEqual(graph.userPresets.map(\.name), ["我的深夜设置"],
                       "重置不得删除用户预设")
        XCTAssertEqual(graph.settings.eqGains, AudioEffectSettings().eqGains,
                       "重置必须把 EQ 还原到默认值")
        XCTAssertFalse(graph.settings.lowCutEnabled, "重置必须关闭低切")
        XCTAssertTrue(graph.settings.isEnabled, "重置保留音效总开关")
    }

    /// 用户预设的选中态必须能命中。
    ///
    /// `AudioEffectPreset.snapshot` 捕获时把 `userPresets` 清空（防递归），而
    /// `settings.userPresets` 里存着这条预设本身；视图若直接比
    /// `preset.snapshot == settings` 就永远不相等，选中样式从不出现。
    /// 这条断言就是钉住那个 bug。
    func testSelectedUserPresetMatchesTheAppliedPreset() throws {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        graph.setEQBand(index: 3, gainDB: 4)
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "我的设置"))
        let saved = try XCTUnwrap(graph.userPresets.first)

        graph.resetEffects()
        XCTAssertNil(graph.selectedUserPreset, "重置后不该还命中某个用户预设")

        graph.applyPreset(saved)
        XCTAssertEqual(graph.selectedUserPreset?.name, "我的设置",
                       "应用用户预设后必须能命中它自己（否则界面不会有选中反馈）")
    }

    /// 改动任意一项参数后，用户预设的选中态必须消失。
    func testEditingAfterApplyingAUserPresetClearsItsSelection() throws {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        graph.setEQBand(index: 3, gainDB: 4)
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "我的设置"))
        let saved = try XCTUnwrap(graph.userPresets.first)
        graph.applyPreset(saved)
        XCTAssertEqual(graph.selectedUserPreset?.name, "我的设置")

        graph.setEQBand(index: 3, gainDB: 7)
        XCTAssertNil(graph.selectedUserPreset, "改过参数后不该再显示某个自定义预设被选中")
    }

    /// 用户报告："点自己创建的那条依旧不能应用"。
    /// 这里完全按用户的操作顺序走一遍：建预设 → 改点别的 → 点回自建预设，
    /// 断言设置确实回到那条预设的样子（而不是"点了没反应"）。
    func testApplyingAUserPresetRestoresItsSettings() throws {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        graph.setEQBand(index: 3, gainDB: 6)
        graph.setLowCutEnabled(true)
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "我的深夜设置"))
        let saved = try XCTUnwrap(graph.userPresets.first)
        let savedGains = graph.settings.eqGains

        // 用户随后去点出厂预设，参数被改掉。
        graph.applyFactoryPreset(.sleepDeep)
        XCTAssertNotEqual(graph.settings.eqGains, savedGains, "前提：出厂预设确实改动了参数")

        // 再点回自己创建的那条 —— 必须真的应用。
        graph.applyPreset(saved)
        XCTAssertEqual(graph.settings.eqGains, savedGains, "应用自建预设后 EQ 必须回到保存时的样子")
        XCTAssertTrue(graph.settings.lowCutEnabled, "低切也必须回到保存时的样子")
        XCTAssertEqual(graph.selectedUserPreset?.name, "我的深夜设置")
        XCTAssertEqual(graph.userPresets.map(\.name), ["我的深夜设置"], "预设列表不应被改动")
    }

    /// 自建预设必须能在"应用 → 再点一次"之间保持可选中（列表里始终能找到它）。
    func testApplyingAUserPresetTwiceIsStable() throws {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        graph.setEQBand(index: 5, gainDB: -4)
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "A"))
        let a = try XCTUnwrap(graph.userPresets.first)

        graph.applyPreset(a)
        XCTAssertEqual(graph.selectedUserPreset?.name, "A")
        graph.applyPreset(a)
        XCTAssertEqual(graph.selectedUserPreset?.name, "A", "重复应用同一条预设必须稳定")
        XCTAssertEqual(graph.userPresets.count, 1)
    }

    func testSelectedFactoryPresetTracksExactMatchesOnly() {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.applyFactoryPreset(.intimate)
        XCTAssertEqual(graph.selectedFactoryPreset, .intimate)

        // 改动任意一项就不再命中该预设。
        graph.setStereoWidth(1.9)
        XCTAssertNil(graph.selectedFactoryPreset)

        // 改回完全一致又要重新命中。
        graph.applyFactoryPreset(.intimate)
        XCTAssertEqual(graph.selectedFactoryPreset, .intimate)
    }

    /// 预设列表本身不属于音效配置：只有预设列表不同时仍应命中同一出厂预设。
    func testSelectedFactoryPresetIgnoresThePresetList() {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.applyFactoryPreset(.bypass)
        XCTAssertEqual(graph.selectedFactoryPreset, .bypass)
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "我的直通"))
        XCTAssertEqual(graph.selectedFactoryPreset, .bypass,
                       "保存预设不该让当前设置变成自定义")
    }

    // MARK: - 保存 / 覆盖 / 删除

    func testSavedPresetCapturesCurrentSettingsAndCanBeReapplied() throws {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        graph.setBalance(0.5)
        graph.setGainDB(-6)
        graph.setSceneMode(.telephone)
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "  耳语  "))

        let saved = try XCTUnwrap(graph.userPresets.first)
        XCTAssertEqual(saved.name, "耳语", "名称要按空白裁剪后保存")

        // 改到完全不同的配置，再应用预设应该回到保存时的状态。
        graph.setBalance(-0.5)
        graph.setSceneMode(.off)
        graph.applyPreset(saved)
        XCTAssertEqual(graph.settings.balance, 0.5)
        XCTAssertEqual(graph.settings.sceneMode, .telephone)
    }

    func testDuplicatePresetNameIsRejected() {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "同名"))
        let before = graph.settings
        XCTAssertFalse(graph.saveCurrentAsPreset(named: "同名"))
        XCTAssertFalse(graph.saveCurrentAsPreset(named: " 同名 "))
        XCTAssertEqual(graph.settings, before, "被拒绝的保存不得改动设置")
        XCTAssertEqual(graph.userPresets.count, 1)
    }

    func testInvalidPresetNamesAreRejected() {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        XCTAssertFalse(graph.saveCurrentAsPreset(named: ""))
        XCTAssertFalse(graph.saveCurrentAsPreset(named: "   "))
        XCTAssertFalse(graph.saveCurrentAsPreset(named: String(repeating: "声", count: 25)))
        XCTAssertFalse(graph.saveCurrentAsPreset(named: "\n\t "))
        XCTAssertTrue(graph.userPresets.isEmpty)
    }

    func testOverwriteReplacesExistingPresetInPlace() {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        graph.setBalance(0.5)
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "现场"))
        graph.setBalance(-0.5)
        XCTAssertTrue(graph.overwritePreset(named: "现场"))
        XCTAssertEqual(graph.userPresets.count, 1, "覆盖不得新增一条")
        XCTAssertEqual(graph.userPresets.first?.snapshot.balance, -0.5)
    }

    func testOverwriteUnknownNameBehavesLikeSave() {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        XCTAssertTrue(graph.overwritePreset(named: "新预设"))
        XCTAssertEqual(graph.userPresets.map(\.name), ["新预设"])
    }

    /// 删除正在使用的预设只清列表，不改当前音效参数——用户听到的声音不该突然变化。
    func testDeletingPresetLeavesCurrentAudioSettingsUntouched() throws {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        graph.setBalance(0.4)
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "待删"))
        graph.setBalance(-0.2)
        graph.applyPreset(try XCTUnwrap(graph.userPresets.first))
        let applied = graph.settings

        graph.deletePreset(named: "待删")
        XCTAssertTrue(graph.userPresets.isEmpty)
        // 只比音效参数：`AudioEffectSettings` 的相等性包含 userPresets，
        // 而删除预设本来就是要改那个列表——拿整份设置比较必然不等，断言就失去意义。
        XCTAssertEqual(graph.settings.balance, applied.balance, "删除预设不得改动音效参数")
        XCTAssertEqual(audioParameters(of: graph.settings), audioParameters(of: applied))
    }

    /// 取"音效参数"部分（剔除预设列表），用于不受列表变化干扰的比较。
    private func audioParameters(of settings: AudioEffectSettings) -> AudioEffectSettings {
        var copy = settings
        copy.userPresets = []
        return copy
    }

    func testDeletingUnknownPresetIsANoOp() {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        let before = graph.settings
        graph.deletePreset(named: "不存在")
        XCTAssertEqual(graph.settings, before)
    }

    func testUserPresetsAreListedInStableNameOrder() {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "丙"))
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "甲"))
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "乙"))
        XCTAssertEqual(graph.userPresets.map(\.name), ["丙", "乙", "甲"])
    }

    // MARK: - 持久化

    func testUserPresetsRoundTripThroughTheSameSettingsStore() throws {
        let store = AudioEffectsSettingsStore()
        let graph = AudioEffectGraph(settingsStore: store)
        graph.setEnabled(true)
        graph.setStereoWidth(1.3)
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "通勤"))

        // 同一份设置与预设一起落盘：不新建第二个真源。
        var expected = graph.settings
        XCTAssertEqual(try store.load(), expected)
        let reloaded = AudioEffectGraph(settingsStore: store)
        XCTAssertEqual(reloaded.userPresets.map(\.name), ["通勤"])
        XCTAssertEqual(reloaded.settings, expected)
        // 快照内容也要完整还原，否则重新应用预设会得到不同听感。
        XCTAssertEqual(reloaded.userPresets.first?.snapshot.stereoWidth, 1.3)
    }

    /// 超出上限、重名与空名称必须在校验层被挡住，不能进入存储。
    func testSettingsValidationRejectsBadPresetLists() {
        var settings = AudioEffectSettings()
        settings.userPresets = [AudioEffectPreset(name: "", snapshot: settings)]
        XCTAssertThrowsError(try settings.validate())

        settings = AudioEffectSettings()
        settings.userPresets = [AudioEffectPreset(name: "甲", snapshot: settings),
                                AudioEffectPreset(name: "甲", snapshot: settings)]
        XCTAssertThrowsError(try settings.validate())

        settings = AudioEffectSettings()
        settings.userPresets = (0...AudioEffectPreset.maximumUserPresets).map {
            AudioEffectPreset(name: "预设\($0)", snapshot: settings)
        }
        XCTAssertThrowsError(try settings.validate())

        settings = AudioEffectSettings()
        settings.userPresets = [AudioEffectPreset(name: String(repeating: "声", count: 25), snapshot: settings)]
        XCTAssertThrowsError(try settings.validate())
    }

    /// 出厂预设本身必须是合法设置，否则 applyFactoryPreset 会被 validate 静默拒绝。
    func testEveryFactoryPresetSatisfiesSettingsValidation() throws {
        for preset in AudioEffectFactoryPreset.allCases {
            let snapshot = preset.snapshot()
            XCTAssertNoThrow(try snapshot.validate(), "出厂预设 \(preset) 不是合法设置")
            XCTAssertTrue(snapshot.isEnabled)
            XCTAssertEqual(snapshot.eqGains.count, AudioEQBand.frequencies.count)
            XCTAssertTrue(snapshot.userPresets.isEmpty)
        }
    }

    /// 出厂预设必须两两不同，否则菜单里会出现两个看起来一样的选项。
    func testFactoryPresetsAreDistinct() {
        let snapshots = AudioEffectFactoryPreset.allCases.map { $0.snapshot() }
        for (index, snapshot) in snapshots.enumerated() {
            for other in snapshots[(index + 1)...] {
                XCTAssertNotEqual(snapshot, other)
            }
        }
        XCTAssertEqual(Set(AudioEffectFactoryPreset.allCases.map(\.nameKey)).count,
                       AudioEffectFactoryPreset.allCases.count)
    }

    // MARK: - 低切

    func testLowCutIsIndependentOfTheEqualizerSwitch() {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        graph.setEQEnabled(false)
        graph.setLowCutEnabled(true)
        XCTAssertTrue(graph.makeParameters().lowCutEnabled,
                      "低切是独立开关，关掉均衡器不得让它失效")
        graph.setLowCutEnabled(false)
        XCTAssertFalse(graph.makeParameters().lowCutEnabled)
    }

    func testLowCutRoundTripsThroughTheSettingsStore() throws {
        let store = AudioEffectsSettingsStore()
        let graph = AudioEffectGraph(settingsStore: store)
        graph.setEnabled(true)
        graph.setLowCutEnabled(true)
        XCTAssertEqual(try store.load()?.lowCutEnabled, true)
        XCTAssertTrue(AudioEffectGraph(settingsStore: store).settings.lowCutEnabled)
    }

    /// 低切开关必须写进原生快照，否则 C 侧永远看不到（静默无效）。
    func testLowCutReachesTheNativeSettingsStruct() {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        graph.setLowCutEnabled(true)
        var native = graph.makeParameters()
        XCTAssertTrue(native.lowCutEnabled)
        // 通过生产的 C 边界校验：非法值会让创建失败。
        let context = NeiroDSPCreate(&native, 0)
        XCTAssertNotNil(context)
        if let context { NeiroDSPDestroy(context) }
    }
}
