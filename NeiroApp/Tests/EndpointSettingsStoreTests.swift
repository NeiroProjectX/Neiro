import XCTest
import SwiftUI
@testable import Neiro

// MARK: - 端点设置与测速行为

/// 验证测速恢复、取消隔离、缓存与选择持久化，并覆盖状态文案和无障碍呈现。

@MainActor
final class EndpointSettingsStoreTests: XCTestCase {

    private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
    /// 跟踪创建的 UserDefaults suite，tearDown 清理（不污染 .standard）。
    private var createdSuites: [String] = []
    private var previousLanguageValue: Any?

    override func setUp() async throws {
        try await super.setUp()
        previousLanguageValue = UserDefaults.standard.object(forKey: LanguagePreference.storageKey)
        UserDefaults.standard.set("zh-Hans", forKey: LanguagePreference.storageKey)
    }

    override func tearDown() async throws {
        for suite in createdSuites {
            UserDefaults().removePersistentDomain(forName: suite)
        }
        createdSuites.removeAll()
        if let previousLanguageValue {
            UserDefaults.standard.set(previousLanguageValue, forKey: LanguagePreference.storageKey)
        } else {
            UserDefaults.standard.removeObject(forKey: LanguagePreference.storageKey)
        }
        previousLanguageValue = nil
        try await super.tearDown()
    }

    // MARK: - 初始状态

    func testInitialStateIsIdleAndSelectedNilEvenForManual() throws {
        let defaults = try makeDefaults()
        let store1 = EndpointSettingsStore(router: try makeRouter(controller: UnifiedProbeController()), defaults: defaults, clock: makeClock())
        store1.setManual(.mirror200)
        let store2 = EndpointSettingsStore(router: try makeRouter(controller: UnifiedProbeController()), defaults: defaults, clock: makeClock())
        XCTAssertEqual(store2.state, .idle)
        XCTAssertNil(store2.selectedEndpointID, "selectedEndpointID init 始终 nil（手动生效只通过 pinned）")
        XCTAssertEqual(store2.effectiveEndpointID, .mirror200, "手动模式 effective 用 pinned")
        XCTAssertNil(store2.measureError)
        XCTAssertTrue(store2.snapshots.isEmpty)
        XCTAssertFalse(store2.hasInFlightMeasurement, "init 无在途任务")
    }

    // MARK: - 测速成功

    func testMeasureSuccessSelectsOfficialAndClearsError() async throws {
        let controller = UnifiedProbeController()
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        await store.measure()
        XCTAssertEqual(store.state, .loaded)
        XCTAssertEqual(store.effectiveEndpointID, .official)
        XCTAssertNil(store.measureError)
        XCTAssertNotNil(store.lastSuccessAt)
        XCTAssertEqual(store.snapshots.count, 4)
        for id in EndpointID.allCases {
            XCTAssertNotNil(store.lastSuccessAt(for: id), "\(id) 应有最近成功时间")
        }
    }

    // MARK: - 全失败（快照分支）：measureError + auto nil + 不覆盖成功时间

    func testMeasureAllFailSetsMeasureErrorAutoNilAndKeepsLastSuccess() async throws {
        let controller = UnifiedProbeController()
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        await store.measure()
        XCTAssertNotNil(store.lastSuccessAt)
        let globalSuccess = store.lastSuccessAt
        let perEndpointSuccess = store.lastSuccessAtByEndpoint

        controller.setMode(.allFail)
        await store.measure()
        XCTAssertEqual(store.state, .loaded, "全失败有失败快照展示，loaded")
        XCTAssertNil(store.selectedEndpointID, "auto 全失败 selected=nil 不伪造主站")
        XCTAssertNotNil(store.measureError, "全失败应设 measureError")
        XCTAssertEqual(store.snapshots.count, 4, "失败快照仍展示")
        XCTAssertEqual(store.lastSuccessAt, globalSuccess, "全失败不覆盖全局成功时间")
        XCTAssertEqual(store.lastSuccessAtByEndpoint, perEndpointSuccess, "全失败不覆盖每端点成功时间")
    }

    // MARK: - 全失败时清除自动选择

    func testMeasureAllFailManualKeepsPinnedButShowsError() async throws {
        let controller = UnifiedProbeController()
        controller.setMode(.allFail)
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        store.setManual(.mirror300)
        await store.measure()
        XCTAssertEqual(store.state, .loaded)
        XCTAssertEqual(store.effectiveEndpointID, .mirror300, "手动全失败仍固定 pinned")
        XCTAssertNotNil(store.measureError, "手动全失败也提示不可用")
        XCTAssertNil(store.selectedEndpointID, "全失败无论模式都清自动结果")
    }

    func testAutoSuccessManualAllFailAutoEffectiveNil() async throws {
        // 全部端点失败后切回自动模式，不应暴露过期的自动选择。
        let controller = UnifiedProbeController()
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        await store.measure()
        XCTAssertEqual(store.effectiveEndpointID, .official, "auto 成功选 official")
        store.setManual(.mirror300)
        XCTAssertEqual(store.effectiveEndpointID, .mirror300, "manual pinned 生效")
        controller.setMode(.allFail)
        await store.measure()
        XCTAssertEqual(store.effectiveEndpointID, .mirror300, "全失败后 manual pinned 仍不变")
        XCTAssertNil(store.selectedEndpointID, "全失败清自动结果")
        store.setAuto()
        XCTAssertNil(store.effectiveEndpointID, "切回 auto 后 effective=nil，不暴露陈旧自动端点")
        XCTAssertNil(store.selectedEndpointID, "selectedEndpointID 仍 nil")
    }

    // MARK: - 取消后恢复稳定状态

    func testMeasureCancellationRetainsCacheAndRestoresLoaded() async throws {
        // 先成功（缓存+选择），再取消（CancellationError）：恢复 loaded，保留缓存，不设 measureError。
        let controller = UnifiedProbeController()
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        await store.measure()
        let cachedSnapshots = store.snapshots
        let cachedSelection = store.selectedEndpointID
        XCTAssertEqual(store.state, .loaded)

        controller.setMode(.cancel)
        await store.measure()
        XCTAssertEqual(store.snapshots, cachedSnapshots, "取消应保留旧缓存")
        XCTAssertEqual(store.selectedEndpointID, cachedSelection, "取消不应改动选择")
        XCTAssertEqual(store.state, .loaded, "有缓存时取消恢复 loaded")
        XCTAssertNil(store.measureError, "取消是用户行为，不应设 measureError")
    }

    func testStableStateNeverMeasuringAfterCancelChainNoCache() async throws {
        // 取消新一轮测速后恢复空缓存对应的 idle 状态。
        let controller = UnifiedProbeController()
        controller.setMode(.hang)
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        store.startMeasurement()
        try await controller.waitForPending(atLeast: 1)
        store.startMeasurement()
        try await controller.waitForPending(atLeast: 1)
        store.cancelMeasurement()
        try await waitForState(store, .idle)
        XCTAssertNotEqual(store.state, .measuring, "取消后绝不 measuring")
        XCTAssertEqual(store.state, .idle, "无缓存恢复 idle")
        XCTAssertTrue(store.snapshots.isEmpty)
        XCTAssertFalse(store.hasInFlightMeasurement, "取消后无在途任务")
        controller.reset()
    }

    func testStableStateWithCacheRestoresLoadedAfterCancelChain() async throws {
        // 已有缓存时取消测速应恢复 loaded 状态并保留快照。
        let controller = UnifiedProbeController()
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        await store.measure()
        XCTAssertEqual(store.state, .loaded)
        let cached = store.snapshots

        controller.setMode(.hang)
        store.startMeasurement()
        try await controller.waitForPending(atLeast: 1)
        store.cancelMeasurement()
        try await waitForState(store, .loaded)
        XCTAssertNotEqual(store.state, .measuring, "有缓存取消绝不 measuring")
        XCTAssertEqual(store.state, .loaded, "有缓存恢复 loaded")
        XCTAssertEqual(store.snapshots, cached, "取消保留旧缓存")
        XCTAssertFalse(store.hasInFlightMeasurement)
        controller.reset()
    }

    func testNonCooperativeStaleCompletionDoesNotWriteBack() async throws {
        // 取消后释放不响应取消的旧请求，结果不得覆盖当前状态。
        let controller = UnifiedProbeController()
        controller.setMode(.hangStale)  // 不响应 Task.cancel（onCancel no-op）
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        store.startMeasurement()
        try await controller.waitForPending(atLeast: 1)
        store.cancelMeasurement()
        XCTAssertEqual(store.state, .idle, "cancel 同步恢复 idle")
        // 强制释放不响应取消的旧 continuation（返回健康结果）。
        controller.releaseAll(with: ConnectivityProbeOutcome(latency: 0.1, httpStatus: 200))
        try await waitForState(store, .idle)
        XCTAssertEqual(store.state, .idle, "旧结果不得写回")
        XCTAssertTrue(store.snapshots.isEmpty, "旧结果不得覆盖空缓存")
        XCTAssertEqual(controller.reset(), 0, "reset 前应无挂起")
    }

    func testTaskClearedAfterCompletionAndRepeatStartNoStaleIdentity() async throws {
        // 完成后清除任务引用，重复启动可创建新的测速任务。
        let controller = UnifiedProbeController()
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        store.startMeasurement()
        try await waitForState(store, .loaded)
        XCTAssertFalse(store.hasInFlightMeasurement, "完成后应无在途任务")
        store.startMeasurement()
        try await waitForState(store, .loaded)
        XCTAssertFalse(store.hasInFlightMeasurement, "重复 start 完成后仍无在途任务")
        XCTAssertEqual(store.state, .loaded)
    }

    // MARK: - 新测速取消旧任务并隔离旧结果

    func testStartMeasurementCancelsOldTaskOldResultDoesNotPollute() async throws {
        let controller = UnifiedProbeController()
        controller.setMode(.hang)
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        store.startMeasurement()
        try await controller.waitForPending(atLeast: 1)
        controller.setMode(.healthy)
        store.startMeasurement()
        try await waitForState(store, .loaded)
        XCTAssertEqual(store.snapshots[.official]?.latency ?? 0, 0.15, accuracy: 0.001, "第二轮结果应用（0.1+0.05），旧轮不污染")
        XCTAssertNil(store.measureError)
        controller.reset()
    }

    // MARK: - 空响应与缓存保留

    func testEmptyResponseNoCacheSetsError() async throws {
        // 全部 unauthorized → probeAll 空 → 无缓存 error，保持空，selected auto=nil。
        let controller = UnifiedProbeController()
        controller.setMode(.unauthorized)
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        await store.measure()
        XCTAssertEqual(store.state, .error, "无缓存空响应 error")
        XCTAssertTrue(store.snapshots.isEmpty, "无缓存保持空")
        XCTAssertNil(store.selectedEndpointID, "selected auto=nil")
        XCTAssertNotNil(store.measureError, "应设错误提示")
    }

    func testEmptyResponseWithCacheRetainsSnapshotsSelection() async throws {
        // 先成功建缓存，再空响应：保留 snapshots/selection/last-success，loaded + 非阻断错误。
        let controller = UnifiedProbeController()
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        await store.measure()
        let cachedSnapshots = store.snapshots
        let cachedSelection = store.selectedEndpointID
        let cachedPerEndpoint = store.lastSuccessAtByEndpoint
        XCTAssertEqual(store.state, .loaded)

        controller.setMode(.unauthorized)
        await store.measure()
        XCTAssertEqual(store.state, .loaded, "有缓存空响应 loaded")
        XCTAssertEqual(store.snapshots, cachedSnapshots, "保留旧缓存（不覆盖为空）")
        XCTAssertEqual(store.selectedEndpointID, cachedSelection, "保留自动选择")
        XCTAssertEqual(store.lastSuccessAtByEndpoint, cachedPerEndpoint, "保留每端点成功时间")
        XCTAssertNotNil(store.measureError, "非阻断错误提示")
    }

    // MARK: - 非取消异常处理

    func testTransportExceptionFirstSetsErrorNoCache() async throws {
        // 首次非取消异常 → state error、无缓存、错误提示。
        let router = FakeRouter(.throwing)
        let store = EndpointSettingsStore(router: router, defaults: try makeDefaults(), clock: makeClock())
        await store.measure()
        XCTAssertEqual(store.state, .error, "无缓存非取消异常 error")
        XCTAssertTrue(store.snapshots.isEmpty)
        XCTAssertNil(store.selectedEndpointID)
        XCTAssertNotNil(store.measureError, "应设错误提示")
    }

    func testTransportExceptionWithCacheRetainsAndShowsError() async throws {
        // 刷新异常时保留缓存、自动选择和最近成功时间，同时显示错误。
        let router = FakeRouter(.snapshots(healthySnapshots()))
        let store = EndpointSettingsStore(router: router, defaults: try makeDefaults(), clock: makeClock())
        await store.measure()
        XCTAssertEqual(store.state, .loaded)
        let cached = store.snapshots
        let cachedSelection = store.selectedEndpointID
        let cachedGlobal = store.lastSuccessAt
        let cachedPer = store.lastSuccessAtByEndpoint

        router.setBehavior(.throwing)
        await store.measure()
        XCTAssertEqual(store.state, .loaded, "有缓存异常 loaded")
        XCTAssertEqual(store.snapshots, cached, "保留缓存")
        XCTAssertEqual(store.selectedEndpointID, cachedSelection, "保留自动选择")
        XCTAssertEqual(store.lastSuccessAt, cachedGlobal, "保留全局成功时间")
        XCTAssertEqual(store.lastSuccessAtByEndpoint, cachedPer, "保留每端点成功时间")
        XCTAssertNotNil(store.measureError, "非阻断错误提示")
    }

    func testSubsequentSuccessClearsTransportExceptionError() async throws {
        // 随后成功 → 清错误。
        let router = FakeRouter(.throwing)
        let store = EndpointSettingsStore(router: router, defaults: try makeDefaults(), clock: makeClock())
        await store.measure()
        XCTAssertNotNil(store.measureError, "首次异常设错")
        router.setBehavior(.snapshots(healthySnapshots()))
        await store.measure()
        XCTAssertNil(store.measureError, "成功后清错")
        XCTAssertEqual(store.state, .loaded)
    }

    func testManualModeSuccessClearsTransportExceptionError() async throws {
        // manual 模式同样清错。
        let router = FakeRouter(.throwing)
        let store = EndpointSettingsStore(router: router, defaults: try makeDefaults(), clock: makeClock())
        store.setManual(.mirror100)
        await store.measure()
        XCTAssertNotNil(store.measureError, "manual 首次异常设错")
        router.setBehavior(.snapshots(healthySnapshots()))
        await store.measure()
        XCTAssertNil(store.measureError, "manual 成功也清错")
        XCTAssertEqual(store.effectiveEndpointID, .mirror100, "manual pinned 生效")
    }

    // MARK: - 传输错误产生失败快照

    func testTransportErrorProducesAllFailSnapshotsNotException() async throws {
        // 网络传输错误转为失败快照，与路由器直接抛出异常的处理路径区分。
        let controller = UnifiedProbeController()
        controller.setMode(.transportError)
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        await store.measure()
        XCTAssertEqual(store.state, .loaded, "全失败快照展示 loaded（非异常 error）")
        XCTAssertEqual(store.snapshots.count, 4, "传输错误生成失败快照，非空")
        XCTAssertNotNil(store.measureError, "全失败提示")
        XCTAssertNil(store.selectedEndpointID, "全失败清自动结果")
        for id in EndpointID.allCases {
            XCTAssertFalse(store.snapshots[id]?.connectivityOK ?? true, "\(id) 应连通失败")
        }
    }

    // MARK: - 手动不被自动测速覆盖 / 切换

    func testManualModeNotOverriddenByAutoMeasure() async throws {
        let controller = UnifiedProbeController()
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        store.setManual(.mirror200)
        await store.measure()
        XCTAssertEqual(store.selectionMode, .manual(.mirror200))
        XCTAssertEqual(store.effectiveEndpointID, .mirror200)
        XCTAssertNil(store.selectedEndpointID, "手动模式 measure 不改 selectedEndpointID")
        XCTAssertEqual(store.snapshots.count, 4)
    }

    func testManualToAutoOnSameInstanceEffectiveNilBeforeMeasure() async throws {
        let controller = UnifiedProbeController()
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        store.setManual(.mirror300)
        XCTAssertEqual(store.effectiveEndpointID, .mirror300)
        store.setAuto()
        XCTAssertNil(store.effectiveEndpointID, "切回 auto 尚无自动结果时 effective=nil")
        XCTAssertNil(store.selectedEndpointID)
    }

    func testAutoToManualToAutoRestoresAutoSelection() async throws {
        let controller = UnifiedProbeController()
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        await store.measure()
        XCTAssertEqual(store.effectiveEndpointID, .official)
        store.setManual(.mirror300)
        XCTAssertEqual(store.effectiveEndpointID, .mirror300)
        store.setAuto()
        XCTAssertEqual(store.effectiveEndpointID, .official, "切回 auto 恢复最近自动结果")
    }

    // MARK: - UserDefaults 稳定 Codable

    func testSetManualPersistsAcrossStoreInstances() throws {
        let defaults = try makeDefaults()
        let store1 = EndpointSettingsStore(router: try makeRouter(controller: UnifiedProbeController()), defaults: defaults, clock: makeClock())
        store1.setManual(.mirror100)
        let store2 = EndpointSettingsStore(router: try makeRouter(controller: UnifiedProbeController()), defaults: defaults, clock: makeClock())
        XCTAssertEqual(store2.selectionMode, .manual(.mirror100))
        XCTAssertEqual(store2.effectiveEndpointID, .mirror100)
    }

    func testSetAutoPersistsAcrossStoreInstances() throws {
        let defaults = try makeDefaults()
        let store1 = EndpointSettingsStore(router: try makeRouter(controller: UnifiedProbeController()), defaults: defaults, clock: makeClock())
        store1.setManual(.mirror300)
        store1.setAuto()
        let store2 = EndpointSettingsStore(router: try makeRouter(controller: UnifiedProbeController()), defaults: defaults, clock: makeClock())
        XCTAssertEqual(store2.selectionMode, .auto)
        XCTAssertNil(store2.effectiveEndpointID, "auto 模式未测速前 effective 为 nil")
    }

    func testCorruptedDefaultsFallsBackToAutoAndCleansKey() throws {
        let defaults = try makeDefaults()
        let badJSON = #"{"mode":"unknown-mode","endpointID":"mirror-100"}"#
        defaults.set(Data(badJSON.utf8), forKey: EndpointSettingsStore.persistentModeKey)
        XCTAssertNotNil(defaults.data(forKey: EndpointSettingsStore.persistentModeKey))
        let store = EndpointSettingsStore(router: try makeRouter(controller: UnifiedProbeController()), defaults: defaults, clock: makeClock())
        XCTAssertEqual(store.selectionMode, .auto, "损坏/未知值应回退 auto")
        XCTAssertNil(defaults.data(forKey: EndpointSettingsStore.persistentModeKey), "回退后应删除脏 key")
    }

    func testCorruptedUnknownEndpointIDFallsBackToAutoAndCleansKey() throws {
        let defaults = try makeDefaults()
        let badJSON = #"{"mode":"manual","endpointID":"mirror-999"}"#
        defaults.set(Data(badJSON.utf8), forKey: EndpointSettingsStore.persistentModeKey)
        let store = EndpointSettingsStore(router: try makeRouter(controller: UnifiedProbeController()), defaults: defaults, clock: makeClock())
        XCTAssertEqual(store.selectionMode, .auto)
        XCTAssertNil(defaults.data(forKey: EndpointSettingsStore.persistentModeKey))
    }

    func testEffectiveEndpointIDAutoUsesSelectionManualUsesPinned() async throws {
        let controller = UnifiedProbeController()
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        await store.measure()
        XCTAssertEqual(store.effectiveEndpointID, .official)
        store.setManual(.mirror300)
        XCTAssertEqual(store.effectiveEndpointID, .mirror300)
        store.setAuto()
        XCTAssertEqual(store.effectiveEndpointID, .official)
    }

    // MARK: - 按 generation 丢弃旧测速结果

    func testGenerationDedupNewerResultAppliedOlderDiscarded() async throws {
        let controller = UnifiedProbeController()
        controller.setMode(.hang)
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())

        // 第一轮 hang（token 0）。
        async let first = store.measure()
        try await controller.waitForPending(atLeast: 1)
        // 第二轮 hang（token 1）；requestGeneration 递增。
        async let second = store.measure()
        try await controller.waitForPending(atLeast: 2)

        // 按 token 注册顺序释放：第一轮 latency 0.9，第二轮 0.2（可区分）。
        controller.releaseSequentially([
            ConnectivityProbeOutcome(latency: 0.9, httpStatus: 200),
            ConnectivityProbeOutcome(latency: 0.2, httpStatus: 200)
        ])
        _ = await (first, second)

        // 第二轮应用（gen 2 当前）：official latency = 0.2+0.05=0.25，非第一轮 0.95。
        let officialLatency = store.snapshots[.official]?.latency
        XCTAssertNotNil(officialLatency)
        XCTAssertEqual(officialLatency ?? 0, 0.25, accuracy: 0.001, "应严格等于新轮结果，旧轮被丢弃")
        XCTAssertEqual(store.state, .loaded)
        XCTAssertNotNil(store.selectedEndpointID)
        XCTAssertNil(store.measureError)
        XCTAssertEqual(store.snapshots.count, 4)
        XCTAssertEqual(controller.reset(), 0, "无挂起泄漏")
    }

    // MARK: - per-endpoint 最近成功时间保留

    func testPerEndpointLastSuccessUpdatedAndRetainedOnFailure() async throws {
        let controller = UnifiedProbeController()
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        await store.measure()
        for id in EndpointID.allCases {
            XCTAssertNotNil(store.lastSuccessAt(for: id))
        }
        let officialSuccess = store.lastSuccessAt(for: .official)
        controller.setMode(.allFail)
        await store.measure()
        XCTAssertEqual(store.lastSuccessAt(for: .official), officialSuccess, "全失败不覆盖 official 成功时间")
    }

    func testSubsequentSuccessClearsMeasureError() async throws {
        let controller = UnifiedProbeController()
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        controller.setMode(.allFail)
        await store.measure()
        XCTAssertNotNil(store.measureError)
        controller.setMode(.healthy)
        await store.measure()
        XCTAssertNil(store.measureError, "成功后清除 measureError")
        XCTAssertEqual(store.state, .loaded)
    }

    func testManualModeSuccessClearsMeasureError() async throws {
        let controller = UnifiedProbeController()
        let store = EndpointSettingsStore(router: try makeRouter(controller: controller), defaults: try makeDefaults(), clock: makeClock())
        store.setManual(.mirror100)
        controller.setMode(.allFail)
        await store.measure()
        XCTAssertNotNil(store.measureError)
        controller.setMode(.healthy)
        await store.measure()
        XCTAssertNil(store.measureError, "手动模式成功也清错")
    }

    // MARK: - 重复快照的确定性去重

    func testDedupSnapshotsKeepsLowerLatency() throws {
        let now = fixedDate
        let endpoint = EndpointID.official.endpoint
        guard let snap1 = EndpointHealthSnapshot.healthy(
            endpoint: endpoint, latency: 0.3, measuredAt: now, validUntil: now.addingTimeInterval(600)
        ), let snap2 = EndpointHealthSnapshot.healthy(
            endpoint: endpoint, latency: 0.1, measuredAt: now, validUntil: now.addingTimeInterval(600)
        ) else {
            XCTFail("工厂应返回非 nil 快照")
            return
        }
        XCTAssertEqual(EndpointSettingsStore.dedupSnapshots([snap1, snap2], at: now)[.official]?.latency ?? 0, 0.1, accuracy: 0.001, "取低 latency")
        XCTAssertEqual(EndpointSettingsStore.dedupSnapshots([snap2, snap1], at: now)[.official]?.latency ?? 0, 0.1, accuracy: 0.001, "乱序确定结果")
    }

    func testDedupSnapshotsEqualLatencyPrefersNewerMeasuredAt() throws {
        let now = fixedDate
        let endpoint = EndpointID.mirror100.endpoint
        guard let older = EndpointHealthSnapshot.healthy(
            endpoint: endpoint, latency: 0.2, measuredAt: now, validUntil: now.addingTimeInterval(600)
        ), let newer = EndpointHealthSnapshot.healthy(
            endpoint: endpoint, latency: 0.2, measuredAt: now.addingTimeInterval(60), validUntil: now.addingTimeInterval(660)
        ) else {
            XCTFail("工厂应返回非 nil 快照")
            return
        }
        let referenceDate = now.addingTimeInterval(120)
        XCTAssertEqual(EndpointSettingsStore.dedupSnapshots([newer, older], at: referenceDate)[.mirror100]?.measuredAt, now.addingTimeInterval(60), "相同 latency 取更新 measuredAt")
        XCTAssertEqual(EndpointSettingsStore.dedupSnapshots([older, newer], at: referenceDate)[.mirror100]?.measuredAt, now.addingTimeInterval(60), "乱序确定结果")
    }

    func testDedupPrefersUsableOverFailureRegardlessOfLatency() throws {
        // 即使失败快照的 latency 更低，也应优先保留可用快照。
        let now = fixedDate
        let endpoint = EndpointID.official.endpoint
        guard let healthy = EndpointHealthSnapshot.healthy(
            endpoint: endpoint, latency: 0.3, measuredAt: now, validUntil: now.addingTimeInterval(600)
        ), let failed = EndpointHealthSnapshot.connectionProbeFailure(
            endpoint: endpoint, failure: .connectivity, measuredAt: now, validUntil: now.addingTimeInterval(600), latency: 0
        ) else {
            XCTFail("工厂应返回非 nil 快照")
            return
        }
        let a = EndpointSettingsStore.dedupSnapshots([failed, healthy], at: now)[.official]
        let b = EndpointSettingsStore.dedupSnapshots([healthy, failed], at: now)[.official]
        XCTAssertEqual(a?.failure, EndpointFailureCategory.none, "乱序1：保留健康")
        XCTAssertEqual(b?.failure, EndpointFailureCategory.none, "乱序2：保留健康（结果不依赖输入顺序）")
        XCTAssertEqual(a?.latency ?? 0, 0.3, accuracy: 0.001)
    }

    func testDedupTwoFailuresPrefersNewerMeasuredAt() throws {
        // 两个失败快照取测量时间较新的项，且结果不依赖输入顺序。
        let now = fixedDate
        let endpoint = EndpointID.mirror200.endpoint
        guard let older = EndpointHealthSnapshot.connectionProbeFailure(
            endpoint: endpoint, failure: .serverError, measuredAt: now, validUntil: now.addingTimeInterval(600), latency: 0
        ), let newer = EndpointHealthSnapshot.connectionProbeFailure(
            endpoint: endpoint, failure: .serverError, measuredAt: now.addingTimeInterval(30), validUntil: now.addingTimeInterval(630), latency: 0
        ) else {
            XCTFail("工厂应返回非 nil 快照")
            return
        }
        XCTAssertEqual(EndpointSettingsStore.dedupSnapshots([older, newer], at: now)[.mirror200]?.measuredAt, now.addingTimeInterval(30), "取更新 measuredAt")
        XCTAssertEqual(EndpointSettingsStore.dedupSnapshots([newer, older], at: now)[.mirror200]?.measuredAt, now.addingTimeInterval(30), "乱序确定结果")
    }

    // MARK: - UserDefaults suite tearDown 清理

    func testUserDefaultsSuiteIsTrackedAndCleanedInTearDown() throws {
        let defaults = try makeDefaults()
        XCTAssertNotNil(createdSuites.last, "makeDefaults 应跟踪 suite")
        defaults.set(Data("test".utf8), forKey: "neiro.tests.marker")
        XCTAssertNotNil(defaults.data(forKey: "neiro.tests.marker"))
    }

    // MARK: - UI 纯函数测试（EndpointSettingsPresentation）

    func testLatencyTextFormatting() {
        XCTAssertEqual(EndpointSettingsPresentation.latencyText(0), "—")
        XCTAssertEqual(EndpointSettingsPresentation.latencyText(-1), "—")
        XCTAssertEqual(EndpointSettingsPresentation.latencyText(Double.infinity), "—")
        XCTAssertEqual(EndpointSettingsPresentation.latencyText(0.123), "123 ms")
        XCTAssertEqual(EndpointSettingsPresentation.latencyText(1.5), "1500 ms")
    }

    func testFailureTextAllCategories() {
        XCTAssertEqual(EndpointSettingsPresentation.failureText(.none), "可用")
        XCTAssertEqual(EndpointSettingsPresentation.failureText(.connectivity), "网络不可达")
        XCTAssertEqual(EndpointSettingsPresentation.failureText(.timeout), "超时")
        XCTAssertEqual(EndpointSettingsPresentation.failureText(.business), "业务不可用")
        XCTAssertEqual(EndpointSettingsPresentation.failureText(.serverError), "服务端错误")
    }

    func testStatusSubtextForNilSnapshot() {
        XCTAssertEqual(EndpointSettingsPresentation.statusSubtext(for: nil), "未测速")
    }

    func testStatusSubtextForHealthySnapshot() throws {
        let endpoint = EndpointID.official.endpoint
        guard let snap = EndpointHealthSnapshot.healthy(
            endpoint: endpoint, latency: 0.05, measuredAt: fixedDate, validUntil: fixedDate.addingTimeInterval(600)
        ) else { XCTFail("工厂应返回非 nil 快照"); return }
        let text = EndpointSettingsPresentation.statusSubtext(for: snap)
        XCTAssertTrue(text.contains("连通"))
        XCTAssertTrue(text.contains("业务正常"))
        XCTAssertTrue(text.contains("ms"))
    }

    func testStatusSubtextForFailedSnapshot() throws {
        let endpoint = EndpointID.mirror100.endpoint
        guard let snap = EndpointHealthSnapshot.businessProbeFailure(
            endpoint: endpoint, failure: .serverError, measuredAt: fixedDate,
            validUntil: fixedDate.addingTimeInterval(600), latency: 0.2
        ) else { XCTFail("工厂应返回非 nil 快照"); return }
        let text = EndpointSettingsPresentation.statusSubtext(for: snap)
        // 第二层失败应展示具体服务端错误，而不是笼统的业务不可用。
        XCTAssertTrue(text.contains("连通"))
        XCTAssertTrue(text.contains("服务端错误"), "第二层 serverError 应显具体 failure 文案")
        XCTAssertFalse(text.contains("业务不可用"), "serverError 不应笼统显业务不可用")
    }

    func testEndpointAccessibilityLabelIncludesAllInfo() throws {
        let endpoint = EndpointID.official.endpoint
        guard let snap = EndpointHealthSnapshot.healthy(
            endpoint: endpoint, latency: 0.05, measuredAt: fixedDate, validUntil: fixedDate.addingTimeInterval(600)
        ) else { XCTFail("工厂应返回非 nil 快照"); return }
        let label = EndpointSettingsPresentation.endpointAccessibilityLabel(
            name: "主站", isEffective: true, snapshot: snap, lastSuccess: fixedDate
        )
        XCTAssertTrue(label.contains("主站"))
        XCTAssertTrue(label.contains("当前节点"), "新 a11y 用‘当前节点’语义")
        XCTAssertTrue(label.contains("连通"))
        XCTAssertTrue(label.contains("最近成功"))
    }

    func testModeSubtitle() {
        XCTAssertEqual(EndpointSettingsPresentation.modeSubtitle(.auto), "自动选择")
        XCTAssertEqual(EndpointSettingsPresentation.modeSubtitle(.manual(.mirror100)), "手动固定")
    }

    // MARK: - 单面板展示层

    func testLatencyTextBoundaryValues() {
        // 边界明确：非正数与非有限显示“—”
        XCTAssertEqual(EndpointSettingsPresentation.latencyText(0), "—")
        XCTAssertEqual(EndpointSettingsPresentation.latencyText(-0.001), "—")
        XCTAssertEqual(EndpointSettingsPresentation.latencyText(Double.nan), "—")
        XCTAssertEqual(EndpointSettingsPresentation.latencyText(-Double.infinity), "—")
        // 正数毫秒取整
        XCTAssertEqual(EndpointSettingsPresentation.latencyText(0.0999), "100 ms")
        XCTAssertEqual(EndpointSettingsPresentation.latencyText(0.1), "100 ms")
        XCTAssertEqual(EndpointSettingsPresentation.latencyText(0.800), "800 ms")
        XCTAssertEqual(EndpointSettingsPresentation.latencyText(0.801), "801 ms")
    }

    func testFailureTextAllCategoriesUIB25() {
        XCTAssertEqual(EndpointSettingsPresentation.failureText(.none), "可用")
        XCTAssertEqual(EndpointSettingsPresentation.failureText(.connectivity), "网络不可达")
        XCTAssertEqual(EndpointSettingsPresentation.failureText(.timeout), "超时")
        XCTAssertEqual(EndpointSettingsPresentation.failureText(.cancelled), "已取消")
        XCTAssertEqual(EndpointSettingsPresentation.failureText(.unauthorized), "鉴权失败")
        XCTAssertEqual(EndpointSettingsPresentation.failureText(.clientError), "客户端错误")
        XCTAssertEqual(EndpointSettingsPresentation.failureText(.serverError), "服务端错误")
        XCTAssertEqual(EndpointSettingsPresentation.failureText(.decode), "解析失败")
        XCTAssertEqual(EndpointSettingsPresentation.failureText(.business), "业务不可用")
        XCTAssertEqual(EndpointSettingsPresentation.failureText(.unexpectedHTTP), "异常响应")
    }

    func testLatencyBandBoundaries() {
        // 按延迟阈值分段：800ms 归入 upTo800，超过 800ms 归入 over800。
        XCTAssertEqual(EndpointSettingsPresentation.latencyBand(latency: 0.099), .under100)
        XCTAssertEqual(EndpointSettingsPresentation.latencyBand(latency: 0.0999), .under100)
        XCTAssertEqual(EndpointSettingsPresentation.latencyBand(latency: 0.1), .under300)
        XCTAssertEqual(EndpointSettingsPresentation.latencyBand(latency: 0.299), .under300)
        XCTAssertEqual(EndpointSettingsPresentation.latencyBand(latency: 0.3), .upTo800)
        XCTAssertEqual(EndpointSettingsPresentation.latencyBand(latency: 0.8), .upTo800, "800 边界落 upTo800")
        XCTAssertEqual(EndpointSettingsPresentation.latencyBand(latency: 0.801), .over800)
    }

    func testLatencyBandUnavailableForNonFinite() {
        XCTAssertEqual(EndpointSettingsPresentation.latencyBand(latency: 0), .unavailable)
        XCTAssertEqual(EndpointSettingsPresentation.latencyBand(latency: -0.001), .unavailable)
        XCTAssertEqual(EndpointSettingsPresentation.latencyBand(latency: Double.nan), .unavailable)
        XCTAssertEqual(EndpointSettingsPresentation.latencyBand(latency: -Double.infinity), .unavailable)
    }

    func testColorObjectsAccessible() {
        // 颜色对象存在性（确认 API 可达，不比较不等）
        let _: Color = EndpointColors.connectivityOKColor
        let _: Color = EndpointColors.connectivityFailColor
        let _: Color = EndpointColors.businessOKColor
        let _: Color = EndpointColors.businessFailColor
        let _: Color = EndpointColors.lastSuccessColor
        let _: Color = EndpointColors.networkUnreachableColor
        let _: Color = EndpointColors.timeoutColor
        let _: Color = EndpointColors.serverErrorColor
        let _: Color = EndpointColors.decodeColor
        let _: Color = EndpointColors.effectiveAccent
        let _: Color = EndpointColors.bandColor(.under100)
        let _: Color = EndpointColors.bandColor(.under300)
        let _: Color = EndpointColors.bandColor(.upTo800)
        let _: Color = EndpointColors.bandColor(.over800)
        let _: Color = EndpointColors.bandColor(.unavailable)
        let _: Color = EndpointColors.segmentColor(.connectivityOK)
        let _: Color = EndpointColors.segmentColor(.businessFail)
        let _: Color = EndpointColors.segmentColor(.failure(.connectivity))
        let _: Color = EndpointColors.segmentColor(.lastSuccess)
        let _: Color = EndpointColors.failureColor(.timeout)
        let _: Color = EndpointColors.failureColor(.serverError)
        let _: Color = EndpointColors.failureColor(.decode)
    }

    func testRelativeTimeFormatting() {
        // 相对时间只显时间不显日期（格式稳定可解析）
        let text = EndpointSettingsPresentation.relativeTime(fixedDate)
        XCTAssertFalse(text.isEmpty, "相对时间应非空")
        XCTAssertFalse(text.contains("年"))
        XCTAssertFalse(text.contains("/"))
    }

    // MARK: - 状态片段组合

    func testStatusSegmentsHealthyShowsConnectivityAndBusiness() throws {
        let endpoint = EndpointID.official.endpoint
        guard let snap = EndpointHealthSnapshot.healthy(
            endpoint: endpoint, latency: 0.05, measuredAt: fixedDate, validUntil: fixedDate.addingTimeInterval(600)
        ) else { XCTFail("工厂应返回非 nil 快照"); return }
        let segs = EndpointSettingsPresentation.statusSegments(for: snap, hasLastSuccess: true)
        XCTAssertEqual(segs, [.connectivityOK, .businessOK, .lastSuccess])
    }

    func testStatusSegmentsFirstLayerFailureOmitsBusiness() throws {
        // 第一层失败（connectivityOK=false）：只显 failure，不显业务（避免假语义）
        let endpoint = EndpointID.mirror200.endpoint
        guard let snap = EndpointHealthSnapshot.connectionProbeFailure(
            endpoint: endpoint, failure: .connectivity, measuredAt: fixedDate,
            validUntil: fixedDate.addingTimeInterval(600)
        ) else { XCTFail("工厂应返回非 nil 快照"); return }
        let segs = EndpointSettingsPresentation.statusSegments(for: snap, hasLastSuccess: false)
        XCTAssertEqual(segs, [.failure(.connectivity)])
        XCTAssertFalse(segs.contains(.businessFail), "第一层失败不应显业务不可用")
        XCTAssertFalse(segs.contains(.businessOK), "第一层失败不应显业务正常")
    }

    func testStatusSegmentsFirstLayerTimeoutOmitsBusiness() throws {
        // 第一层超时（connectivityOK=false, failure=.timeout）：只显超时，不显业务
        let endpoint = EndpointID.mirror200.endpoint
        guard let snap = EndpointHealthSnapshot.connectionProbeFailure(
            endpoint: endpoint, failure: .timeout, measuredAt: fixedDate,
            validUntil: fixedDate.addingTimeInterval(600)
        ) else { XCTFail("工厂应返回非 nil 快照"); return }
        let segs = EndpointSettingsPresentation.statusSegments(for: snap, hasLastSuccess: true)
        XCTAssertEqual(segs, [.failure(.timeout), .lastSuccess])
    }

    func testStatusSegmentsSecondLayerFailureBusinessShowsBusinessFail() throws {
        // 第二层失败 failure=.business：显连通 + 业务不可用（business 仍用 .businessFail）
        let endpoint = EndpointID.mirror100.endpoint
        guard let snap = EndpointHealthSnapshot.businessProbeFailure(
            endpoint: endpoint, failure: .business, measuredAt: fixedDate,
            validUntil: fixedDate.addingTimeInterval(600), latency: 0.2
        ) else { XCTFail("工厂应返回非 nil 快照"); return }
        let segs = EndpointSettingsPresentation.statusSegments(for: snap, hasLastSuccess: false)
        XCTAssertEqual(segs, [.connectivityOK, .businessFail])
    }

    func testStatusSegmentsSecondLayerFailureServerErrorPreservesFailure() throws {
        // 第二层失败 failure=.serverError：显连通 + .failure(.serverError)，保留真实状态与颜色
        let endpoint = EndpointID.mirror100.endpoint
        guard let snap = EndpointHealthSnapshot.businessProbeFailure(
            endpoint: endpoint, failure: .serverError, measuredAt: fixedDate,
            validUntil: fixedDate.addingTimeInterval(600), latency: 0.2
        ) else { XCTFail("工厂应返回非 nil 快照"); return }
        let segs = EndpointSettingsPresentation.statusSegments(for: snap, hasLastSuccess: false)
        XCTAssertEqual(segs, [.connectivityOK, .failure(.serverError)])
        XCTAssertFalse(segs.contains(.businessFail), "serverError 不应笼统为业务不可用")
    }

    func testStatusSegmentsSecondLayerFailureTimeoutPreservesFailure() throws {
        // 第二层失败 failure=.timeout：显连通 + .failure(.timeout)
        let endpoint = EndpointID.mirror200.endpoint
        guard let snap = EndpointHealthSnapshot.businessProbeFailure(
            endpoint: endpoint, failure: .timeout, measuredAt: fixedDate,
            validUntil: fixedDate.addingTimeInterval(600), latency: 0.5
        ) else { XCTFail("工厂应返回非 nil 快照"); return }
        let segs = EndpointSettingsPresentation.statusSegments(for: snap, hasLastSuccess: true)
        XCTAssertEqual(segs, [.connectivityOK, .failure(.timeout), .lastSuccess])
    }

    func testStatusSegmentsSecondLayerFailureDecodePreservesFailure() throws {
        // 第二层失败 failure=.decode：显连通 + .failure(.decode)
        let endpoint = EndpointID.mirror300.endpoint
        guard let snap = EndpointHealthSnapshot.businessProbeFailure(
            endpoint: endpoint, failure: .decode, measuredAt: fixedDate,
            validUntil: fixedDate.addingTimeInterval(600), latency: 0.3
        ) else { XCTFail("工厂应返回非 nil 快照"); return }
        let segs = EndpointSettingsPresentation.statusSegments(for: snap, hasLastSuccess: false)
        XCTAssertEqual(segs, [.connectivityOK, .failure(.decode)])
    }

    func testStatusSegmentsNilSnapshotNoLastSuccess() {
        let segs = EndpointSettingsPresentation.statusSegments(for: nil, hasLastSuccess: false)
        XCTAssertTrue(segs.isEmpty, "无快照无最近成功应返回空片段")
    }

    func testStatusSegmentsNilSnapshotWithLastSuccess() {
        let segs = EndpointSettingsPresentation.statusSegments(for: nil, hasLastSuccess: true)
        XCTAssertEqual(segs, [.lastSuccess])
    }

    func testSegmentTextMapping() {
        XCTAssertEqual(EndpointSettingsPresentation.segmentText(.connectivityOK), "连通")
        XCTAssertEqual(EndpointSettingsPresentation.segmentText(.connectivityFail), "连通失败")
        XCTAssertEqual(EndpointSettingsPresentation.segmentText(.businessOK), "业务正常")
        XCTAssertEqual(EndpointSettingsPresentation.segmentText(.businessFail), "业务不可用")
        XCTAssertEqual(EndpointSettingsPresentation.segmentText(.failure(.timeout)), "超时")
        XCTAssertEqual(EndpointSettingsPresentation.segmentText(.lastSuccess), "最近成功")
    }

    func testStatusLayoutStrategySeparatorVisibility() {
        // 横向布局渲染“·”分隔符；纵向 fallback 不渲染分隔符（避免孤立分隔点）
        XCTAssertTrue(EndpointSettingsPresentation.StatusLayoutStrategy.horizontal.rendersSeparator)
        XCTAssertFalse(EndpointSettingsPresentation.StatusLayoutStrategy.vertical.rendersSeparator)
    }

    func testStatusSubtextFirstLayerFailureOnlyFailureText() throws {
        // 第一层失败 statusSubtext 只显 failure 文案，不含连通失败/业务
        let endpoint = EndpointID.mirror300.endpoint
        guard let snap = EndpointHealthSnapshot.connectionProbeFailure(
            endpoint: endpoint, failure: .connectivity, measuredAt: fixedDate,
            validUntil: fixedDate.addingTimeInterval(600)
        ) else { XCTFail("工厂应返回非 nil 快照"); return }
        let text = EndpointSettingsPresentation.statusSubtext(for: snap)
        XCTAssertTrue(text.contains("网络不可达"))
        XCTAssertFalse(text.contains("业务"), "第一层失败不应显业务语义")
        XCTAssertFalse(text.contains("连通失败"), "第一层失败用 failure 文案不用连通失败")
    }

    func testEndpointAccessibilityLabelNewSignatureAuto() throws {
        let endpoint = EndpointID.official.endpoint
        guard let snap = EndpointHealthSnapshot.healthy(
            endpoint: endpoint, latency: 0.05, measuredAt: fixedDate, validUntil: fixedDate.addingTimeInterval(600)
        ) else { XCTFail("工厂应返回非 nil 快照"); return }
        let label = EndpointSettingsPresentation.endpointAccessibilityLabel(
            name: "ASMR.ONE",
            selectionMode: .auto,
            effectiveName: "ASMR.ONE",
            snapshot: snap,
            lastSuccess: fixedDate
        )
        XCTAssertTrue(label.contains("ASMR.ONE"))
        XCTAssertTrue(label.contains("自动选择模式"))
        XCTAssertTrue(label.contains("当前节点 ASMR.ONE"))
        XCTAssertTrue(label.contains("连通"))
        XCTAssertTrue(label.contains("业务正常"))
        XCTAssertTrue(label.contains("最近成功"))
    }

    func testEndpointAccessibilityLabelNewSignatureManualNoEffective() throws {
        let endpoint = EndpointID.mirror100.endpoint
        guard let snap = EndpointHealthSnapshot.healthy(
            endpoint: endpoint, latency: 0.15, measuredAt: fixedDate, validUntil: fixedDate.addingTimeInterval(600)
        ) else { XCTFail("工厂应返回非 nil 快照"); return }
        // 手动固定到 mirror200，但查看 mirror100 行：非 effective，无当前节点语义
        let label = EndpointSettingsPresentation.endpointAccessibilityLabel(
            name: "ASMR-100",
            selectionMode: .manual(.mirror200),
            effectiveName: nil,
            snapshot: snap,
            lastSuccess: nil
        )
        XCTAssertTrue(label.contains("ASMR-100"))
        XCTAssertTrue(label.contains("手动固定模式"))
        XCTAssertFalse(label.contains("当前节点"), "非 effective 行不应读当前节点")
        XCTAssertFalse(label.contains("最近成功"), "无最近成功不应读该语义")
        XCTAssertTrue(label.contains("连通"))
    }

    func testAutoRowAccessibilityLabelOmitsStatus() {
        // AUTO SELECT 摘要行：snapshot=nil 不读连通/业务/未测速，只读节点+模式+当前节点
        let label = EndpointSettingsPresentation.endpointAccessibilityLabel(
            name: "AUTO SELECT",
            selectionMode: .auto,
            effectiveName: "ASMR-100",
            snapshot: nil,
            lastSuccess: nil
        )
        XCTAssertTrue(label.contains("AUTO SELECT"))
        XCTAssertTrue(label.contains("自动选择模式"))
        XCTAssertTrue(label.contains("当前节点 ASMR-100"))
        XCTAssertFalse(label.contains("连通"), "AUTO 摘要行不应读端点状态")
        XCTAssertFalse(label.contains("业务"), "AUTO 摘要行不应读业务状态")
        XCTAssertFalse(label.contains("未测速"), "AUTO 摘要行不应读未测速")
        XCTAssertFalse(label.contains("最近成功"), "AUTO 摘要行不应读最近成功")
    }

    func testEndpointAccessibilityLabelFailedSnapshot() throws {
        let endpoint = EndpointID.mirror200.endpoint
        guard let snap = EndpointHealthSnapshot.connectionProbeFailure(
            endpoint: endpoint, failure: .connectivity, measuredAt: fixedDate,
            validUntil: fixedDate.addingTimeInterval(600)
        ) else { XCTFail("工厂应返回非 nil 快照"); return }
        let label = EndpointSettingsPresentation.endpointAccessibilityLabel(
            name: "ASMR-200",
            selectionMode: .manual(.mirror200),
            effectiveName: "ASMR-200",
            snapshot: snap,
            lastSuccess: fixedDate
        )
        XCTAssertTrue(label.contains("网络不可达"), "第一层失败应读 failure 文案")
        XCTAssertFalse(label.contains("连通失败"), "第一层失败不应读连通失败文案")
        XCTAssertFalse(label.contains("业务"), "第一层失败不应读业务语义")
    }

    func testIconNamesForAllEndpoints() {
        XCTAssertEqual(EndpointSettingsPresentation.iconName(for: .official), "network")
        XCTAssertEqual(EndpointSettingsPresentation.iconName(for: .mirror100), "server.rack")
        XCTAssertEqual(EndpointSettingsPresentation.iconName(for: .mirror200), "server.rack")
        XCTAssertEqual(EndpointSettingsPresentation.iconName(for: .mirror300), "server.rack")
    }

    func testDisplayNamesForAllEndpoints() {
        XCTAssertEqual(EndpointSettingsPresentation.displayName(for: .official), "ASMR.ONE")
        XCTAssertEqual(EndpointSettingsPresentation.displayName(for: .mirror100), "ASMR-100")
        XCTAssertEqual(EndpointSettingsPresentation.displayName(for: .mirror200), "ASMR-200")
        XCTAssertEqual(EndpointSettingsPresentation.displayName(for: .mirror300), "ASMR-300")
    }

    func testStatusSubtextSecondLayerFailureBusinessShowsBusinessFail() throws {
        // 第二层失败 failure=.business：显连通·业务不可用
        let endpoint = EndpointID.mirror300.endpoint
        guard let snap = EndpointHealthSnapshot.businessProbeFailure(
            endpoint: endpoint, failure: .business, measuredAt: fixedDate,
            validUntil: fixedDate.addingTimeInterval(600), latency: 0.5
        ) else { XCTFail("工厂应返回非 nil 快照"); return }
        let text = EndpointSettingsPresentation.statusSubtext(for: snap)
        XCTAssertTrue(text.contains("连通"), "第二层失败仍含连通语义")
        XCTAssertTrue(text.contains("业务不可用"))
    }

    func testStatusSubtextSecondLayerFailureTimeoutPreservesFailureText() throws {
        // 第二层失败 failure=.timeout：显连通·超时，保留具体 failure 文案
        let endpoint = EndpointID.mirror300.endpoint
        guard let snap = EndpointHealthSnapshot.businessProbeFailure(
            endpoint: endpoint, failure: .timeout, measuredAt: fixedDate,
            validUntil: fixedDate.addingTimeInterval(600), latency: 0.5
        ) else { XCTFail("工厂应返回非 nil 快照"); return }
        let text = EndpointSettingsPresentation.statusSubtext(for: snap)
        XCTAssertTrue(text.contains("连通"), "第二层失败仍含连通语义")
        XCTAssertTrue(text.contains("超时"), "timeout 应显具体 failure 文案")
        XCTAssertFalse(text.contains("业务不可用"), "timeout 不应笼统显业务不可用")
    }

    func testStatusSubtextSecondLayerFailureDecodePreservesFailureText() throws {
        // 第二层失败 failure=.decode：显连通·解析失败
        let endpoint = EndpointID.mirror100.endpoint
        guard let snap = EndpointHealthSnapshot.businessProbeFailure(
            endpoint: endpoint, failure: .decode, measuredAt: fixedDate,
            validUntil: fixedDate.addingTimeInterval(600), latency: 0.3
        ) else { XCTFail("工厂应返回非 nil 快照"); return }
        let text = EndpointSettingsPresentation.statusSubtext(for: snap)
        XCTAssertTrue(text.contains("连通"))
        XCTAssertTrue(text.contains("解析失败"), "decode 应显具体 failure 文案")
        XCTAssertFalse(text.contains("业务不可用"))
    }

    func testAccessibilityLabelSecondLayerServerErrorPreservesFailureText() throws {
        // 第二层失败 a11y 含具体 failure 文案（与可视 segments 同规则不漂移）
        let endpoint = EndpointID.mirror200.endpoint
        guard let snap = EndpointHealthSnapshot.businessProbeFailure(
            endpoint: endpoint, failure: .serverError, measuredAt: fixedDate,
            validUntil: fixedDate.addingTimeInterval(600), latency: 0.2
        ) else { XCTFail("工厂应返回非 nil 快照"); return }
        let label = EndpointSettingsPresentation.endpointAccessibilityLabel(
            name: "ASMR-200",
            selectionMode: .manual(.mirror200),
            effectiveName: "ASMR-200",
            snapshot: snap,
            lastSuccess: fixedDate
        )
        XCTAssertTrue(label.contains("连通"))
        XCTAssertTrue(label.contains("服务端错误"), "a11y 应读具体 failure 文案")
        XCTAssertFalse(label.contains("业务不可用"), "a11y 不应笼统读业务不可用")
    }

    func testFailureColorsFollowSemanticGroups() {
        let connectivity = EndpointColors.failureColor(.connectivity)
        let timeout = EndpointColors.failureColor(.timeout)
        let business = EndpointColors.failureColor(.business)
        let serverError = EndpointColors.failureColor(.serverError)
        let decode = EndpointColors.failureColor(.decode)
        XCTAssertEqual(connectivity, NeiroTheme.infoText)
        XCTAssertEqual(timeout, NeiroTheme.warningText)
        XCTAssertEqual(business, NeiroTheme.warningText)
        XCTAssertEqual(serverError, NeiroTheme.dangerText)
        XCTAssertEqual(decode, NeiroTheme.infoText)
        XCTAssertNotEqual(connectivity, timeout)
        XCTAssertNotEqual(business, serverError)
        XCTAssertNotEqual(serverError, decode)
    }

    // MARK: - 测试基础设施

    // 先复制日期，Sendable 时钟闭包无需捕获 XCTestCase。
    private func makeClock() -> @Sendable () -> Date {
        let now = fixedDate
        return { now }
    }

    // 仅替换探针，保留真实路由选择；闭包不捕获 XCTestCase。
    private func makeRouter(controller: UnifiedProbeController) throws -> EndpointRouter {
        let config = try EndpointRouterConfig(
            connectivityTimeout: 5, businessTimeout: 5, validityDuration: 600, nearThreshold: 0.3
        )
        let now = fixedDate
        return EndpointRouter(
            config: config,
            connectivityProbe: { endpoint, _ in try await controller.connectivity(endpoint) },
            businessProbe: { endpoint, _ in try await controller.business(endpoint) },
            clock: { now }
        )
    }

    /// 创建独立 UserDefaults suite；创建失败时抛错，不回退到共享存储。
    private func makeDefaults() throws -> UserDefaults {
        let suite = "neiro.tests.endpointSettings.\(UUID().uuidString)"
        guard let d = UserDefaults(suiteName: suite) else {
            throw TestError.suiteCreationFailed(suite)
        }
        createdSuites.append(suite)
        return d
    }

    /// 四端点健康快照（等延迟，供 FakeRouter.snapshots 使用；select 选 official）。
    private func healthySnapshots() -> [EndpointHealthSnapshot] {
        let now = fixedDate
        return EndpointID.allEndpoints.compactMap {
            EndpointHealthSnapshot.healthy(
                endpoint: $0, latency: 0.15, measuredAt: now, validUntil: now.addingTimeInterval(600)
            )
        }
    }

    /// 有限时等待 store 到达指定状态，超时后抛错。
    private func waitForState(
        _ store: EndpointSettingsStore,
        _ expected: EndpointSettingsState,
        timeout: TimeInterval = 2
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while store.state != expected || store.hasInFlightMeasurement {
            if Date() >= deadline {
                throw TestError.stateTimeout("等待状态 \(expected) 超时，当前 \(store.state)")
            }
            try await Task.sleep(nanoseconds: 10_000_000)  // 不吞取消：取消即抛错
        }
    }
}

// MARK: - 测试辅助错误

private enum TestError: Error {
    case suiteCreationFailed(String)
    case pendingTimeout(String)
    case stateTimeout(String)
}

// MARK: - 可配置响应的假路由

/// 模拟快照返回、空结果或传输异常的路由；选择延迟最低的可用快照。
private final class FakeRouter: EndpointRouting, @unchecked Sendable {
    enum Behavior {
        case snapshots([EndpointHealthSnapshot])
        case throwing
        case empty
    }
    private let lock = NSLock()
    private var behavior: Behavior

    init(_ behavior: Behavior) { self.behavior = behavior }

    func setBehavior(_ b: Behavior) {
        lock.lock(); defer { lock.unlock() }
        behavior = b
    }

    func probeAll() async throws -> [EndpointHealthSnapshot] {
        let b: Behavior = { lock.lock(); defer { lock.unlock() }; return behavior }()
        switch b {
        case .snapshots(let snaps): return snaps
        case .throwing: throw TestTransportError()
        case .empty: return []
        }
    }

    func select(
        snapshots: [EndpointHealthSnapshot],
        at referenceDate: Date,
        current: EndpointSelection?
    ) -> EndpointSelection? {
        let usable = snapshots.filter { $0.isUsable(at: referenceDate) }
        guard let best = usable.min(by: { lhs, rhs in
            if lhs.latency != rhs.latency { return lhs.latency < rhs.latency }
            let lo = EndpointID.id(for: lhs.endpoint).map { EndpointID.allCases.firstIndex(of: $0) ?? 0 } ?? 0
            let ro = EndpointID.id(for: rhs.endpoint).map { EndpointID.allCases.firstIndex(of: $0) ?? 0 } ?? 0
            return lo < ro
        }) else { return nil }
        return EndpointSelection(endpoint: best.endpoint, snapshot: best)
    }
}

private struct TestTransportError: Error, Sendable {}

// MARK: - 可控探针

/// 模拟即时、挂起和不响应取消的探针，按请求分别恢复，避免取消污染后续请求。
/// 传输错误产生失败快照，401 产生空响应；hangStale 必须由测试显式释放。
/// SAFETY: 可变模式、令牌和 continuation 受同一锁保护，恢复 continuation 前先解锁。
private final class UnifiedProbeController: @unchecked Sendable {
    enum Mode: Sendable { case healthy, allFail, cancel, transportError, unauthorized, hang, hangStale }
    private let lock = NSLock()
    private var mode: Mode = .healthy
    private var nextToken: Int = 0
    /// 注册顺序的 token 列表（releaseSequentially 按此顺序）。
    private var pendingTokens: [Int] = []
    private var continuations: [Int: CheckedContinuation<ConnectivityProbeOutcome, Error>] = [:]
    /// 已取消但尚未注册的 token（onCancel 早于 register 时，register 立即 throw）。
    private var cancelledTokens: Set<Int> = []
    private var pendingCount: Int = 0

    func setMode(_ m: Mode) { lock.lock(); defer { lock.unlock() }; mode = m }

    func connectivity(_ endpoint: APIEndpoint) async throws -> ConnectivityProbeOutcome {
        let m = currentMode()
        if (m == .hang || m == .hangStale) && EndpointID.id(for: endpoint) == .official {
            return try await hangConnectivity(cooperative: m == .hang)
        }
        switch m {
        case .cancel: throw CancellationError()
        case .transportError: throw URLError(.notConnectedToInternet)
        case .unauthorized: return ConnectivityProbeOutcome(latency: 0.1, httpStatus: 401)
        case .allFail: return ConnectivityProbeOutcome(latency: 0.1, httpStatus: 500)
        case .healthy, .hang, .hangStale: return ConnectivityProbeOutcome(latency: 0.1, httpStatus: 200)
        }
    }

    func business(_ endpoint: APIEndpoint) async throws -> BusinessProbeOutcome {
        let m = currentMode()
        switch m {
        case .cancel: throw CancellationError()
        case .transportError: throw URLError(.notConnectedToInternet)
        case .unauthorized, .allFail:
            return BusinessProbeOutcome(latency: 0.05, httpStatus: 200, businessValid: false)
        case .healthy, .hang, .hangStale:
            return BusinessProbeOutcome(latency: 0.05, httpStatus: 200, businessValid: true)
        }
    }

    // 挂起主站探针；非协作模式故意忽略取消，由测试显式释放以制造迟到响应。
    private func hangConnectivity(cooperative: Bool) async throws -> ConnectivityProbeOutcome {
        let token = allocateToken()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<ConnectivityProbeOutcome, Error>) in
                self.register(token: token, continuation: cont)
            }
        } onCancel: {
            if cooperative {
                self.cancelToken(token)
            }
        }
    }

    private func allocateToken() -> Int {
        lock.lock(); defer { lock.unlock() }
        let t = nextToken
        nextToken += 1
        return t
    }

    /// 注册 continuation；若 token 已被 cancel（onCancel 早于 register），立即恢复 throwing。
    private func register(token: Int, continuation: CheckedContinuation<ConnectivityProbeOutcome, Error>) {
        lock.lock()
        if continuations[token] != nil {
            lock.unlock()
            continuation.resume(throwing: URLError(.unknown))
            return
        }
        continuations[token] = continuation
        pendingTokens.append(token)
        pendingCount += 1
        let alreadyCancelled = cancelledTokens.contains(token)
        lock.unlock()
        if alreadyCancelled {
            _ = resumeTokenThrowing(token)
        }
    }

    /// 异步轮询等待至少 count 个探针挂起。超时抛错（不 try? 吞取消）。
    func waitForPending(atLeast count: Int, timeout: TimeInterval = 2) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while pending() < count {
            if Date() >= deadline {
                throw TestError.pendingTimeout("等待 \(count) 个挂起探针超时，当前 \(pending())")
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// 释放所有挂起探针，返回同一 outcome（按 token 注册顺序）。
    func releaseAll(with outcome: ConnectivityProbeOutcome) {
        let conts = drainPending()
        for (_, c) in conts { c.resume(returning: outcome) }
    }

    /// 按 token 注册顺序释放不同 outcome（供两轮可区分结果测试）。
    func releaseSequentially(_ outcomes: [ConnectivityProbeOutcome]) {
        let conts = drainPending()
        for (i, (_, c)) in conts.enumerated() {
            c.resume(returning: outcomes[min(i, outcomes.count - 1)])
        }
    }

    /// 取消所有当前挂起探针（resume throwing）。仅取消当前注册的，不影响后续新请求（无全局标志）。
    func cancelAll() {
        let conts = drainPending()
        for (_, c) in conts { c.resume(throwing: CancellationError()) }
    }

    // 取消可能先于注册到达，先记下令牌，让后续注册立即失败。
    private func cancelToken(_ token: Int) {
        lock.lock()
        cancelledTokens.insert(token)
        let cont = continuations.removeValue(forKey: token)
        if cont != nil {
            pendingTokens.removeAll { $0 == token }
            pendingCount -= 1
        }
        lock.unlock()
        cont?.resume(throwing: CancellationError())
    }

    /// 恢复 token throwing（恰好一次）。返回是否实际恢复。
    private func resumeTokenThrowing(_ token: Int) -> Bool {
        lock.lock()
        let cont = continuations.removeValue(forKey: token)
        if cont != nil {
            pendingTokens.removeAll { $0 == token }
            pendingCount -= 1
        }
        lock.unlock()
        cont?.resume(throwing: CancellationError())
        return cont != nil
    }

    // 按注册顺序移出 continuation，调用方在锁外恢复。
    private func drainPending() -> [(Int, CheckedContinuation<ConnectivityProbeOutcome, Error>)] {
        lock.lock()
        let tokens = pendingTokens
        pendingTokens.removeAll()
        var conts: [(Int, CheckedContinuation<ConnectivityProbeOutcome, Error>)] = []
        for t in tokens {
            if let c = continuations.removeValue(forKey: t) {
                conts.append((t, c))
                pendingCount -= 1
            }
        }
        lock.unlock()
        return conts
    }

    /// 重置控制器。resume 剩余挂起 throwing（防泄漏），返回剩余挂起数（0 表示干净）。
    func reset() -> Int {
        lock.lock()
        let leftover = pendingCount
        let conts = Array(continuations.values)
        continuations.removeAll()
        pendingTokens.removeAll()
        pendingCount = 0
        cancelledTokens.removeAll()
        nextToken = 0
        lock.unlock()
        for c in conts { c.resume(throwing: CancellationError()) }
        return leftover
    }

    private func currentMode() -> Mode { lock.lock(); defer { lock.unlock() }; return mode }
    private func pending() -> Int { lock.lock(); defer { lock.unlock() }; return pendingCount }
}
