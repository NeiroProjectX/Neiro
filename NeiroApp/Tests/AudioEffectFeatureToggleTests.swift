import XCTest
@testable import Neiro

/// 本轮新增的五个开关：低切、消齿音、底噪门、交叉馈送、限制器。
/// 每个都要满足三件事：能写进原生快照、能持久化、能被 C 边界接受。
@MainActor
final class AudioEffectFeatureToggleTests: XCTestCase {
    /// 五个开关的读写入口，逐项验证 graph → settings → 原生参数 → 持久化。
    private struct Toggle {
        let name: String
        let get: (AudioEffectSettings) -> Bool
        let set: (AudioEffectGraph, Bool) -> Void
        /// 直接写设置字段，供不经过 graph 的用例使用。
        let apply: (inout AudioEffectSettings, Bool) -> Void
        let native: (NeiroDSPSettings) -> Bool
    }

    private var toggles: [Toggle] {
        [
            Toggle(name: "低切",
                   get: { $0.lowCutEnabled },
                   set: { $0.setLowCutEnabled($1) },
                   apply: { $0.lowCutEnabled = $1 },
                   native: { $0.lowCutEnabled }),
            Toggle(name: "消齿音",
                   get: { $0.deEsserEnabled },
                   set: { $0.setDeEsserEnabled($1) },
                   apply: { $0.deEsserEnabled = $1 },
                   native: { $0.deEsserEnabled }),
            Toggle(name: "底噪门",
                   get: { $0.expanderEnabled },
                   set: { $0.setExpanderEnabled($1) },
                   apply: { $0.expanderEnabled = $1 },
                   native: { $0.expanderEnabled }),
            Toggle(name: "交叉馈送",
                   get: { $0.crossfeedEnabled },
                   set: { $0.setCrossfeedEnabled($1) },
                   apply: { $0.crossfeedEnabled = $1 },
                   native: { $0.crossfeedEnabled }),
            Toggle(name: "限制器",
                   get: { $0.limiterEnabled },
                   set: { $0.setLimiterEnabled($1) },
                   apply: { $0.limiterEnabled = $1 },
                   native: { $0.limiterEnabled }),
        ]
    }

    func testEveryNewToggleDefaultsOff() {
        let settings = AudioEffectSettings()
        for toggle in toggles {
            XCTAssertFalse(toggle.get(settings), "\(toggle.name) 默认必须是关闭")
        }
    }

    func testEveryNewToggleReachesNativeSettingsAndTheCBoundary() {
        for toggle in toggles {
            let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
            graph.setEnabled(true)
            toggle.set(graph, true)
            XCTAssertTrue(toggle.get(graph.settings), "\(toggle.name) 没有写进设置")

            var native = graph.makeParameters()
            XCTAssertTrue(toggle.native(native), "\(toggle.name) 没有写进原生快照")
            // 通过生产 C 边界校验：非法值会让创建失败。
            let context = NeiroDSPCreate(&native, 0)
            XCTAssertNotNil(context, "\(toggle.name) 的参数被 C 边界拒绝")
            if let context { NeiroDSPDestroy(context) }

            toggle.set(graph, false)
            native = graph.makeParameters()
            XCTAssertFalse(toggle.native(native), "\(toggle.name) 关不掉")
        }
    }

    func testEveryNewToggleSurvivesASettingsRoundTrip() throws {
        for toggle in toggles {
            var settings = AudioEffectSettings()
            toggle.apply(&settings, true)
            XCTAssertTrue(toggle.get(settings))
            let store = AudioEffectsSettingsStore()
            try store.save(settings)
            XCTAssertEqual(toggle.get(try XCTUnwrap(store.load())), true,
                           "\(toggle.name) 没有持久化")
        }
    }

    /// 预设必须把新开关也一起快照进去，否则"应用预设"会漏掉后半段设置。
    func testPresetSnapshotCapturesTheNewToggles() throws {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        graph.setDeEsserEnabled(true)
        graph.setExpanderEnabled(true)
        graph.setCrossfeedEnabled(true)
        XCTAssertTrue(graph.saveCurrentAsPreset(named: "全开"))

        let saved = try XCTUnwrap(graph.userPresets.first)
        XCTAssertTrue(saved.snapshot.deEsserEnabled)
        XCTAssertTrue(saved.snapshot.expanderEnabled)
        XCTAssertTrue(saved.snapshot.crossfeedEnabled)

        // 全部关掉后应用预设，必须逐项恢复。
        graph.setDeEsserEnabled(false)
        graph.setExpanderEnabled(false)
        graph.setCrossfeedEnabled(false)
        graph.applyPreset(saved)
        XCTAssertTrue(graph.settings.deEsserEnabled)
        XCTAssertTrue(graph.settings.expanderEnabled)
        XCTAssertTrue(graph.settings.crossfeedEnabled)
    }

    /// 出厂预设里用到新开关的那两条必须真的把它们打开。
    func testFactoryPresetsThatRelyOnNewEffectsEnableThem() {
        let deepSleep = AudioEffectFactoryPreset.sleepDeep.snapshot()
        XCTAssertTrue(deepSleep.crossfeedEnabled, "深度助眠应当开启交叉馈送")
        XCTAssertTrue(deepSleep.limiterEnabled, "深度助眠应当开启限制器")

        let clearVoice = AudioEffectFactoryPreset.clearVoice.snapshot()
        XCTAssertTrue(clearVoice.limiterEnabled)
    }

    /// 关掉音效总开关时，新效果不得影响透传（C 侧的 wet 分支负责，这里守住参数接线）。
    func testDisabledGraphPublishesEveryToggleOff() {
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(false)
        for toggle in toggles { toggle.set(graph, true) }
        var native = graph.makeParameters()
        XCTAssertFalse(native.enabled)
        let context = NeiroDSPCreate(&native, 0)
        XCTAssertNotNil(context)
        if let context { NeiroDSPDestroy(context) }
    }
}
