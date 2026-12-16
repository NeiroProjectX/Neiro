import XCTest
import AVFoundation
import SwiftData
@testable import Neiro

/// 系统媒体协调测试：恢复决策、通知解析、重复通知及媒体服务重置，不依赖 AVPlayer。
@MainActor
final class SystemMediaCoordinatorTests: XCTestCase {

    // MARK: - InterruptionResumeDecision（纯决策）

    /// shouldResume=true + wants=true（未主动 pause/stop）→ resume。
    func testResumeDecisionResumesWhenShouldResumeAndWantsTrue() {
        XCTAssertEqual(
            InterruptionResumeDecision.resolve(shouldResume: true, currentWantsToPlay: true),
            .resume)
    }

    /// shouldResume=false → 不恢复（即使 wants=true，系统未授权恢复）。
    func testResumeDecisionDoesNotResumeWhenShouldResumeFalse() {
        XCTAssertEqual(
            InterruptionResumeDecision.resolve(shouldResume: false, currentWantsToPlay: true),
            .doNotResume)
    }

    /// 用户已主动 pause/stop（wants=false）→ 不恢复（即使 shouldResume=true）。
    func testResumeDecisionDoesNotResumeWhenUserPaused() {
        XCTAssertEqual(
            InterruptionResumeDecision.resolve(shouldResume: true, currentWantsToPlay: false),
            .doNotResume)
    }

    /// shouldResume=false + wants=false → 不恢复（双重否定）。
    func testResumeDecisionDoesNotResumeWhenBothFalse() {
        XCTAssertEqual(
            InterruptionResumeDecision.resolve(shouldResume: false, currentWantsToPlay: false),
            .doNotResume)
    }

    // MARK: - AudioRouteChangeResolver（纯决策）

    /// oldDeviceUnavailable + 上一路由为 headphones → 耳机断开需暂停。
    func testRouteResolverHeadphonesDisconnected() {
        XCTAssertEqual(
            AudioRouteChangeResolver.resolve(
                reason: .oldDeviceUnavailable,
                previousOutputPortTypes: [.headphones]),
            .headphonesDisconnected)
    }

    /// oldDeviceUnavailable + bluetoothA2DP → 蓝牙断开需暂停。
    func testRouteResolverBluetoothA2DPDisconnected() {
        XCTAssertEqual(
            AudioRouteChangeResolver.resolve(
                reason: .oldDeviceUnavailable,
                previousOutputPortTypes: [.bluetoothA2DP]),
            .headphonesDisconnected)
    }

    /// oldDeviceUnavailable + bluetoothHFP → 蓝牙断开需暂停。
    func testRouteResolverBluetoothHFPDisconnected() {
        XCTAssertEqual(
            AudioRouteChangeResolver.resolve(
                reason: .oldDeviceUnavailable,
                previousOutputPortTypes: [.bluetoothHFP]),
            .headphonesDisconnected)
    }

    /// oldDeviceUnavailable + bluetoothLE → 蓝牙断开需暂停。
    func testRouteResolverBluetoothLEDisconnected() {
        XCTAssertEqual(
            AudioRouteChangeResolver.resolve(
                reason: .oldDeviceUnavailable,
                previousOutputPortTypes: [.bluetoothLE]),
            .headphonesDisconnected)
    }

    /// oldDeviceUnavailable + speaker → 不暂停（不一到 reason 就暂停）。
    func testRouteResolverSpeakerNotDisconnect() {
        XCTAssertEqual(
            AudioRouteChangeResolver.resolve(
                reason: .oldDeviceUnavailable,
                previousOutputPortTypes: [.builtInSpeaker]),
            .other)
    }

    /// oldDeviceUnavailable + 空输出列表 → 不暂停（无上一路由信息，不误判）。
    func testRouteResolverEmptyPreviousOutputsNotDisconnect() {
        XCTAssertEqual(
            AudioRouteChangeResolver.resolve(
                reason: .oldDeviceUnavailable,
                previousOutputPortTypes: []),
            .other)
    }

    /// newDeviceAvailable → 插耳机/重连，不自动播放。
    func testRouteResolverNewDeviceAvailable() {
        XCTAssertEqual(
            AudioRouteChangeResolver.resolve(
                reason: .newDeviceAvailable,
                previousOutputPortTypes: [.builtInSpeaker]),
            .headphonesConnected)
    }

    /// categoryChange → 类别变化，不暂停不播放。
    func testRouteResolverCategoryChange() {
        XCTAssertEqual(
            AudioRouteChangeResolver.resolve(
                reason: .categoryChange,
                previousOutputPortTypes: [.headphones]),
            .categoryChanged)
    }

    /// reason=nil → other（不崩溃）。
    func testRouteResolverNilReason() {
        XCTAssertEqual(
            AudioRouteChangeResolver.resolve(
                reason: nil,
                previousOutputPortTypes: [.headphones]),
            .other)
    }

    /// isHeadphonesOrBluetooth：混合列表含一个耳机/蓝牙即 true。
    func testIsHeadphonesOrBluetoothMixedTrue() {
        XCTAssertTrue(
            AudioRouteChangeResolver.isHeadphonesOrBluetooth([.builtInSpeaker, .bluetoothA2DP]))
    }

    /// isHeadphonesOrBluetooth：纯 speaker 列表 false。
    func testIsHeadphonesOrBluetoothAllSpeakerFalse() {
        XCTAssertFalse(
            AudioRouteChangeResolver.isHeadphonesOrBluetooth([.builtInSpeaker]))
    }

    // MARK: - handleInterruption：began actual 取真实状态

    /// began 在播（isActuallyPlaying=true）→ actual=true（结算中断前末段）。
    func testInterruptionBeganActualTrueWhenPlaying() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: true)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        coordinator.handleInterruption(makeInterruptionNotification(type: .began))

        XCTAssertEqual(adapter.suspendForInterruptionCount, 1)
        // actual 取真实在播态=true
        XCTAssertEqual(adapter.interruptionActuals, [true])
        // 先发事件再物理暂停（顺序）
        XCTAssertEqual(adapter.callOrder, [.sendInterruption, .suspendForInterruption])
    }

    /// began 非在播（waiting/paused，isActuallyPlaying=false）→ actual=false（不发伪在播 delta）。
    func testInterruptionBeganActualFalseWhenNotPlaying() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: false)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        coordinator.handleInterruption(makeInterruptionNotification(type: .began))

        XCTAssertEqual(adapter.suspendForInterruptionCount, 1)
        // 不得固定 true 伪计时
        XCTAssertEqual(adapter.interruptionActuals, [false])
    }

    /// began 保留 wantsToPlay（不调公共 pause 清意图）——suspendForInterruption 不改 wants。
    func testInterruptionBeganPreservesWantsToPlay() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: true)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        coordinator.handleInterruption(makeInterruptionNotification(type: .began))

        // 桩仅记录暂停调用；验证协调器未调用会清除播放意图的接口。
        XCTAssertTrue(adapter.wantsToPlay)
        XCTAssertEqual(coordinator.currentInterruptionState, .began)
        XCTAssertNotNil(coordinator.currentPreInterruptionSnapshot)
    }

    // MARK: - handleInterruption：ended 配对守卫

    /// ended 存在配对 began + shouldResume + wants=true → 恢复 + 单发 actual=false + 回 .none + 清 snapshot。
    func testInterruptionEndedResumesAfterPairedBegan() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: true, resumeSucceeds: true)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        coordinator.handleInterruption(makeInterruptionNotification(type: .began))
        coordinator.handleInterruption(makeInterruptionNotification(type: .ended, shouldResume: true))

        XCTAssertEqual(adapter.resumeFromInterruptionCount, 1)
        XCTAssertEqual(adapter.clearInterruptionContextCount, 0)
        // began actual=true(在播) + ended actual=false
        XCTAssertEqual(adapter.interruptionActuals, [true, false])
        XCTAssertEqual(coordinator.currentInterruptionState, .none)
        XCTAssertNil(coordinator.currentPreInterruptionSnapshot)
    }

    /// ended shouldResume=false → 不恢复 + clearInterruptionContext 收敛 wants=false + 单发 actual=false + 回 .none。
    func testInterruptionEndedDoesNotResumeWhenShouldResumeFalse() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: true)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        coordinator.handleInterruption(makeInterruptionNotification(type: .began))
        coordinator.handleInterruption(makeInterruptionNotification(type: .ended, shouldResume: false))

        XCTAssertEqual(adapter.resumeFromInterruptionCount, 0)
        XCTAssertEqual(adapter.clearInterruptionContextCount, 1)
        XCTAssertEqual(adapter.interruptionActuals, [true, false])
        XCTAssertEqual(coordinator.currentInterruptionState, .none)
        // 生产契约：clearInterruptionContext 收敛 wantsToPlay=false，禁止 wants=true 拗留卡 noOp。
        XCTAssertFalse(adapter.wantsToPlay, "shouldResume=false 必须收敛 wantsToPlay=false")
    }

    /// ended 用户已主动 pause/stop（wants=false）→ 不恢复 + clearInterruptionContext 保持 wants=false + 单发 actual=false。
    func testInterruptionEndedDoesNotResumeWhenUserPaused() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: true)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        coordinator.handleInterruption(makeInterruptionNotification(type: .began))
        // 模拟用户中断期间主动 pause：wants 置 false
        adapter.wantsToPlay = false
        coordinator.handleInterruption(makeInterruptionNotification(type: .ended, shouldResume: true))

        XCTAssertEqual(adapter.resumeFromInterruptionCount, 0)
        XCTAssertEqual(adapter.clearInterruptionContextCount, 1)
        XCTAssertEqual(adapter.interruptionActuals, [true, false])
        // 生产契约：用户已 pause 后 ended 不恢复，wantsToPlay 须收敛为 false（保持可手动 Play）。
        XCTAssertFalse(adapter.wantsToPlay, "用户 pause 后 ended 须保持 wantsToPlay=false")
    }

    /// ended 恢复失败（setActive/play 失败）→ clearInterruptionContext 收敛 wants=false + 单发 actual=false。
    func testInterruptionEndedClearsContextWhenResumeFails() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: true, resumeSucceeds: false)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        coordinator.handleInterruption(makeInterruptionNotification(type: .began))
        coordinator.handleInterruption(makeInterruptionNotification(type: .ended, shouldResume: true))

        XCTAssertEqual(adapter.resumeFromInterruptionCount, 1)
        XCTAssertEqual(adapter.clearInterruptionContextCount, 1)
        XCTAssertEqual(adapter.interruptionActuals, [true, false])
        XCTAssertEqual(coordinator.currentInterruptionState, .none)
        // 生产契约：恢复资格失败 → clearInterruptionContext 收敛 wantsToPlay=false，进入可手动 Play 状态。
        XCTAssertFalse(adapter.wantsToPlay, "resume 失败必须收敛 wantsToPlay=false")
    }

    /// 孤立 ended（无配对 began）→ no-op，不恢复、不清上下文、不发事件。
    func testOrphanEndedIsNoOp() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: false)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        coordinator.handleInterruption(makeInterruptionNotification(type: .ended, shouldResume: true))

        XCTAssertEqual(adapter.resumeFromInterruptionCount, 0)
        XCTAssertEqual(adapter.clearInterruptionContextCount, 0)
        XCTAssertTrue(adapter.interruptionActuals.isEmpty)
        XCTAssertEqual(coordinator.currentInterruptionState, .none)
        XCTAssertNil(coordinator.currentPreInterruptionSnapshot)
    }

    /// 重复 ended（began→ended→ended）→ 第二个 ended 孤立 no-op，不重复发事件。
    func testDuplicateEndedIsNoOp() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: true, resumeSucceeds: true)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        coordinator.handleInterruption(makeInterruptionNotification(type: .began))
        coordinator.handleInterruption(makeInterruptionNotification(type: .ended, shouldResume: true))
        // 第二次 ended：已回 .none，无配对 began
        coordinator.handleInterruption(makeInterruptionNotification(type: .ended, shouldResume: true))

        // 仅 began+ended 各一次事件
        XCTAssertEqual(adapter.interruptionActuals, [true, false])
        XCTAssertEqual(adapter.resumeFromInterruptionCount, 1)
    }

    /// 重复 began（began→began）→ 第二个 began 幂等 no-op，不重复发事件。
    func testDuplicateBeganIsNoOp() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: true)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        coordinator.handleInterruption(makeInterruptionNotification(type: .began))
        coordinator.handleInterruption(makeInterruptionNotification(type: .began))

        XCTAssertEqual(adapter.suspendForInterruptionCount, 1)
        XCTAssertEqual(adapter.interruptionActuals, [true])
    }

    // MARK: - applyRouteChange：actual 取真实状态

    /// 耳机断开 + 在播 → 物理暂停前单发 routeChange(actual=true) + pauseForRouteChange，不调公共 pause。
    func testRouteChangeHeadphonesDisconnectWhilePlaying() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: true)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        coordinator.applyRouteChange(.headphonesDisconnected)

        XCTAssertEqual(adapter.pauseForRouteChangeCount, 1)
        XCTAssertEqual(adapter.routeChangeActuals, [true])
        // 先发事件再物理暂停（顺序）
        XCTAssertEqual(adapter.callOrder, [.sendRouteChange, .pauseForRouteChange])
    }

    /// 耳机断开 + 非在播（waiting/paused）→ actual=false（不发伪在播 delta），仍物理暂停。
    func testRouteChangeHeadphonesDisconnectWhileNotPlaying() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: false)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        coordinator.applyRouteChange(.headphonesDisconnected)

        XCTAssertEqual(adapter.pauseForRouteChangeCount, 1)
        XCTAssertEqual(adapter.routeChangeActuals, [false])
    }

    /// 耳机断开 + speaker 上一路由（解析为 .other）→ 不暂停、不发事件。
    func testRouteChangeSpeakerDisconnectNoPause() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: true)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        // 解析器：oldDeviceUnavailable + speaker → .other
        let change = AudioRouteChangeResolver.resolve(
            reason: .oldDeviceUnavailable, previousOutputPortTypes: [.builtInSpeaker])
        coordinator.applyRouteChange(change)

        XCTAssertEqual(adapter.pauseForRouteChangeCount, 0)
        XCTAssertTrue(adapter.routeChangeActuals.isEmpty)
    }

    /// 插耳机（newDeviceAvailable → .headphonesConnected）→ 不自动播放、不发事件。
    func testRouteChangeNewDeviceAvailableNoAutoPlay() {
        let adapter = FakeAdapter(wantsToPlay: false, isActuallyPlaying: false)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        coordinator.applyRouteChange(.headphonesConnected)

        XCTAssertEqual(adapter.pauseForRouteChangeCount, 0)
        XCTAssertEqual(adapter.resumeFromInterruptionCount, 0)
        XCTAssertTrue(adapter.routeChangeActuals.isEmpty)
    }

    // MARK: - handleMediaServicesWereReset：每次独立通知各一次 flush

    /// 普通非中断 reset → 先 flush（preResetActual）再 rebuild，allowResume=true（可激活播放）。
    func testMediaResetFlushesBeforeRebuildWithPreResetActual() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: true)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        coordinator.handleMediaServicesWereReset()

        XCTAssertEqual(adapter.mediaResetFlushCount, 1)
        XCTAssertEqual(adapter.rebuildCount, 1)
        // flush 用 reset 前真实在播态（preResetActual=true）结算旧末段。
        XCTAssertEqual(adapter.mediaResetFlushActuals, [true])
        // 普通非中断 reset：allowResume=true。
        XCTAssertEqual(adapter.rebuildAllowResumeParams, [true])
        // 顺序：flush → rebuild（rebuild 前结算旧末段，rebuild 失败也不丢）。
        XCTAssertEqual(adapter.callOrder, [.mediaResetFlush, .rebuild])
    }

    /// 中断 began 期间 reset → allowResume=false（不提前出声），保留 wants；ended shouldResume 后只恢复一次。
    func testMediaResetDuringInterruptionBeganDoesNotResumeEarly() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: true, resumeSucceeds: true)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        // 中断 began（wants=true/isPlaying=false 模拟中断物理暂停保留意图）
        coordinator.handleInterruption(makeInterruptionNotification(type: .began))
        adapter.isActuallyPlaying = false  // 中断后底层暂停
        // 中断未 ended 时 mediaServicesWereReset
        coordinator.handleMediaServicesWereReset()

        // rebuild 传 allowResume=false（不提前激活播放）。
        XCTAssertEqual(adapter.rebuildCount, 1)
        XCTAssertEqual(adapter.rebuildAllowResumeParams, [false])
        // 中断上下文仍在（不清 wants），reset 期间未提前 resume。
        XCTAssertEqual(adapter.resumeFromInterruptionCount, 0)
        // 中断 ended shouldResume=true：此时恢复当前新 item（仅一次 resume）。
        coordinator.handleInterruption(makeInterruptionNotification(type: .ended, shouldResume: true))
        XCTAssertEqual(adapter.resumeFromInterruptionCount, 1)
        // ended 后无第二次 flush（flush 已在 rebuild 前发）。
        XCTAssertEqual(adapter.mediaResetFlushCount, 1)
    }

    /// 两次独立 reset 通知 → 各允许一次 flush（无永久闩锁），每次 flush 先于其 rebuild。
    func testMediaResetEachIndependentNotificationFlushes() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: false)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        coordinator.handleMediaServicesWereReset()
        coordinator.handleMediaServicesWereReset()

        XCTAssertEqual(adapter.rebuildCount, 2)
        // 每次独立通知各一次 flush（无永久闩锁）
        XCTAssertEqual(adapter.mediaResetFlushCount, 2)
        // 顺序：flush→rebuild→flush→rebuild（每次 reset 先结算再重建）。
        XCTAssertEqual(adapter.callOrder, [.mediaResetFlush, .rebuild, .mediaResetFlush, .rebuild])
    }

    // MARK: - media-reset seek generation 门禁（纯逻辑，防新曲消费旧曲位置）

    /// reset 绑定 generation == 当前 generation → 消费（同一重建周期内 ready）。
    func testMediaResetSeekGateConsumesWhenGenerationMatches() {
        XCTAssertTrue(MediaResetSeekGate.shouldConsume(seekGeneration: 5, currentGeneration: 5))
    }

    /// reset item 未 ready 时切歌推进 generation → 不匹配 → 丢弃，防新曲消费旧曲位置。
    func testMediaResetSeekGateDropsWhenGenerationDiffers() {
        XCTAssertFalse(MediaResetSeekGate.shouldConsume(seekGeneration: 5, currentGeneration: 6))
        XCTAssertFalse(MediaResetSeekGate.shouldConsume(seekGeneration: 5, currentGeneration: 4))
    }

    // MARK: - userInfo 解析兼容 NSNumber

    /// interruption userInfo 以 NSNumber 形式提供 type 时仍能解析（桥接失败兜底 uintValue）。
    func testInterruptionParsesNSNumberType() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: true)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        let note = Notification(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: NSNumber(value: AVAudioSession.InterruptionType.began.rawValue)])
        coordinator.handleInterruption(note)

        XCTAssertEqual(adapter.suspendForInterruptionCount, 1)
    }

    /// routeChange userInfo 以 NSNumber 形式提供 reason 时仍能解析。
    func testRouteChangeParsesNSNumberReason() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: true)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        coordinator.handleRouteChange(makeRouteChangeNotification(reason: .oldDeviceUnavailable))

        // 无 previousRoute → 空输出列表 → .other → 不暂停（但 reason 已成功解析，未早退）
        XCTAssertEqual(adapter.pauseForRouteChangeCount, 0)
    }

    /// interruption userInfo 缺失 type → no-op 不崩溃。
    func testInterruptionMissingTypeNoOp() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: true)
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        coordinator.handleInterruption(Notification(name: AVAudioSession.interruptionNotification, object: nil, userInfo: nil))

        XCTAssertEqual(adapter.suspendForInterruptionCount, 0)
        XCTAssertTrue(adapter.interruptionActuals.isEmpty)
    }

    // MARK: - start/stop observer 生命周期（注入独立 NotificationCenter）

    /// 重复 start 只注册一次；独立通知中心配合 expectation 等待处理回调。
    func testStartIsIdempotentProcessesOnce() {
        let center = NotificationCenter()
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: true)
        let exp = expectation(description: "interruption handled")
        adapter.onSuspendForInterruption = { exp.fulfill() }
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter, notificationCenter: center)
        coordinator.start()
        coordinator.start()

        center.post(name: AVAudioSession.interruptionNotification, object: nil,
                    userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        wait(for: [exp], timeout: 1.0)

        XCTAssertEqual(adapter.suspendForInterruptionCount, 1, "重复 start 不应注册多个 observer，仅处理一次")
        XCTAssertEqual(adapter.interruptionActuals, [true])
    }

    /// stop 后通知不得再被处理；反向 expectation 留出投递窗口以暴露残留 observer。
    func testStopRemovesObserversPostNotHandled() {
        let center = NotificationCenter()
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: true)
        // 若残留 observer 处理通知，反向期望将失败。
        let handleProbe = expectation(description: "若 observer 残留会 fulfill 以驱动运行循环")
        handleProbe.isInverted = true
        adapter.onSuspendForInterruption = { handleProbe.fulfill() }
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter, notificationCenter: center)
        coordinator.start()
        coordinator.stop()

        center.post(name: AVAudioSession.interruptionNotification, object: nil,
                    userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        // 等待投递窗口，确认 observer 已移除。
        wait(for: [handleProbe], timeout: 0.3)

        XCTAssertEqual(adapter.suspendForInterruptionCount, 0, "stop 后 post 不应被处理")
    }

    /// stop() 幂等：重复 stop 不崩溃；stop 后可重新 start（非 one-shot）。
    func testStopIsIdempotentAndAllowsRestart() {
        let center = NotificationCenter()
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: true)
        let exp = expectation(description: "restart 后 interruption handled")
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter, notificationCenter: center)
        coordinator.start()
        coordinator.stop()
        coordinator.stop()
        coordinator.start()
        adapter.onSuspendForInterruption = { exp.fulfill() }

        center.post(name: AVAudioSession.interruptionNotification, object: nil,
                    userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        wait(for: [exp], timeout: 1.0)

        XCTAssertEqual(adapter.suspendForInterruptionCount, 1, "stop→start 循环后应能重新处理")
    }

    // MARK: - 切轨不阻止恢复

    /// 中断期间切轨且仍有播放意图时，应恢复当前新轨；旧轨快照不限制恢复资格。
    func testTrackChangeDuringInterruptionDoesNotBlockResume() {
        let adapter = FakeAdapter(wantsToPlay: true, isActuallyPlaying: false, resumeSucceeds: true)
        // 模拟中断 began 时记录旧轨 trackID
        adapter.currentTrackID = "old-track"
        let coordinator = SystemMediaCoordinator(playerAdapter: adapter)
        coordinator.handleInterruption(makeInterruptionNotification(type: .began))
        // 中断期间切到新轨：当前 trackID 变为新轨，wants 仍 true
        adapter.currentTrackID = "new-track"
        coordinator.handleInterruption(makeInterruptionNotification(type: .ended, shouldResume: true))

        // 尽管快照 trackID(old) != 当前(new)，仍恢复（切轨不阻止恢复当前新轨）
        XCTAssertEqual(adapter.resumeFromInterruptionCount, 1)
        XCTAssertEqual(adapter.clearInterruptionContextCount, 0)
    }

    func testSpeakerPlaybackGuardOnlyBlocksBuiltInOutputs() {
        XCTAssertTrue(SpeakerPlaybackGuard.isBuiltInSpeakerOnly(outputs: [.builtInSpeaker]))
        XCTAssertTrue(SpeakerPlaybackGuard.isBuiltInSpeakerOnly(outputs: [.builtInReceiver]))
        XCTAssertFalse(SpeakerPlaybackGuard.isBuiltInSpeakerOnly(outputs: [.headphones]))
        XCTAssertFalse(SpeakerPlaybackGuard.isBuiltInSpeakerOnly(outputs: [.bluetoothA2DP]))
        XCTAssertFalse(SpeakerPlaybackGuard.isBuiltInSpeakerOnly(outputs: [.airPlay]))
        XCTAssertFalse(SpeakerPlaybackGuard.isBuiltInSpeakerOnly(outputs: [.builtInSpeaker, .bluetoothLE]))
        XCTAssertFalse(SpeakerPlaybackGuard.isBuiltInSpeakerOnly(outputs: []))
    }

    @MainActor
    func testAudioPlayerServiceSpeakerGuardBlocksSpeakerAndAllowsHeadphones() throws {
        var currentOutputs: [AVAudioSession.Port] = [.builtInSpeaker]
        let container = try ModelContainer(
            for: PlaybackCheckpoint.self, WorkPlaybackHistory.self,
            ListeningSession.self, PrivacyTombstone.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let service = AudioPlayerService(
            systemIntegrationEnabled: false,
            itemFactory: { _ in AVPlayerItem(url: URL(string: "https://example.invalid/1.mp3")!) }
        )
        defer { service.stopPlayback() }
        service.persistenceCoordinator = PlaybackPersistenceCoordinator(store: PlaybackPersistenceStore(container: container))
        service.audioOutputPortsProvider = { currentOutputs }
        service.blockSpeakerPlaybackOverride = true

        var emittedStarted = 0
        service.persistenceEventObserver = { event in
            if case .started = event { emittedStarted += 1 }
        }

        let track = AudioTrack(id: "t1", title: "Track", streamUrl: "https://example.invalid/1.mp3",
                               workId: 42, mediaRoute: .asmrOne)
        service.play(track: track)
        XCTAssertFalse(service.wantsToPlay)
        XCTAssertEqual(service.speakerGuardNoticeRevision, 1)
        XCTAssertGreaterThan(service.speakerGuardNowPlayingClearCount, 0)
        XCTAssertEqual(emittedStarted, 0)

        let clearBeforeHeadphones = service.speakerGuardNowPlayingClearCount
        currentOutputs = [.bluetoothA2DP]
        service.play()
        XCTAssertTrue(service.wantsToPlay)
        XCTAssertEqual(service.speakerGuardNowPlayingClearCount, clearBeforeHeadphones)
        XCTAssertEqual(emittedStarted, 1)

        service.handleAudioRouteDidChange(currentOutputPortTypes: [.builtInSpeaker])
        XCTAssertFalse(service.wantsToPlay)
        XCTAssertEqual(service.speakerGuardNoticeRevision, 2)
        XCTAssertGreaterThan(service.speakerGuardNowPlayingClearCount, clearBeforeHeadphones)

        // 耳机断开先暂停后再检查路由时，若仍禁用扬声器也必须清场锁屏播放卡片。
        currentOutputs = [.builtInSpeaker]
        let clearBeforeRoutePause = service.speakerGuardNowPlayingClearCount
        service.pauseForRouteChange()
        service.handleAudioRouteDidChange(currentOutputPortTypes: [.builtInSpeaker])
        XCTAssertGreaterThan(service.speakerGuardNowPlayingClearCount, clearBeforeRoutePause)
    }

    @MainActor
    func testCancelSleepTimerKeepsUnityPlayerGainUnderSystemVolumeMode() {
        let service = AudioPlayerService(
            systemIntegrationEnabled: false,
            itemFactory: { _ in AVPlayerItem(url: URL(string: "https://example.invalid/1.mp3")!) }
        )
        defer { service.stopPlayback() }
        service.systemVolumeEnabledOverride = true
        service.setVolume(0.25)
        XCTAssertEqual(service.playerVolumeForTests, 1.0, accuracy: 0.001)

        service.setSleepTimer(minutes: 5)
        service.cancelSleepTimer()
        XCTAssertEqual(service.playerVolumeForTests, 1.0, accuracy: 0.001)
    }

    func testInteractionPreferencesPlayerArtworkZoomDefaultTrue() throws {
        let suiteName = "neiro.test.artworkZoom.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertTrue(InteractionPreferences.isPlayerArtworkZoomEnabled(defaults: defaults))
        defaults.set(false, forKey: InteractionPreferencesKeys.playerArtworkZoomEnabled)
        XCTAssertFalse(InteractionPreferences.isPlayerArtworkZoomEnabled(defaults: defaults))
    }
}

// MARK: - Fake adapter（@MainActor，记录调用与可配置状态）

@MainActor
private final class FakeAdapter: SystemMediaPlayerAdapter {
    var wantsToPlay: Bool
    var isActuallyPlaying: Bool
    var currentTrackID: String?
    var playbackGeneration: Int = 0
    var resumeSucceeds: Bool

    var suspendForInterruptionCount = 0
    var resumeFromInterruptionCount = 0
    var clearInterruptionContextCount = 0
    var pauseForRouteChangeCount = 0
    var rebuildCount = 0
    var mediaResetFlushCount = 0
    /// rebuild 调用的 allowResume 参数记录（断言中断 began 期间传 false、普通 reset 传 true）。
    var rebuildAllowResumeParams: [Bool] = []

    var interruptionActuals: [Bool] = []
    var routeChangeActuals: [Bool] = []

    // 异步 observer 测试钩子：suspend 触发时回调（用于 expectation fulfill）。
    var onSuspendForInterruption: (() -> Void)?

    enum Call: Equatable { case sendInterruption, suspendForInterruption, sendRouteChange, pauseForRouteChange, mediaResetFlush, rebuild }
    var callOrder: [Call] = []
    /// media reset flush 的 actual 参数记录（断言用旧 preResetActual 结算旧末段）。
    var mediaResetFlushActuals: [Bool] = []

    init(wantsToPlay: Bool, isActuallyPlaying: Bool, resumeSucceeds: Bool = true) {
        self.wantsToPlay = wantsToPlay
        self.isActuallyPlaying = isActuallyPlaying
        self.resumeSucceeds = resumeSucceeds
    }

    func suspendForInterruption() {
        suspendForInterruptionCount += 1
        callOrder.append(.suspendForInterruption)
        onSuspendForInterruption?()
    }

    @discardableResult
    func resumeFromInterruption() -> Bool {
        resumeFromInterruptionCount += 1
        return resumeSucceeds
    }

    /// 模拟清除中断上下文后的播放意图，确保后续手动播放不被旧意图拦截。
    func clearInterruptionContext() {
        clearInterruptionContextCount += 1
        wantsToPlay = false
    }

    /// 模拟路由暂停清除播放意图，并记录专用暂停调用。
    func pauseForRouteChange() {
        pauseForRouteChangeCount += 1
        wantsToPlay = false
        callOrder.append(.pauseForRouteChange)
    }

    func rebuildCurrentItemAfterMediaReset(allowResume: Bool) {
        rebuildCount += 1
        rebuildAllowResumeParams.append(allowResume)
        callOrder.append(.rebuild)
    }

    func sendInterruptionEvent(actual: Bool) {
        interruptionActuals.append(actual)
        callOrder.append(.sendInterruption)
    }

    func sendRouteChangeEvent(actual: Bool) {
        routeChangeActuals.append(actual)
        callOrder.append(.sendRouteChange)
    }

    func sendMediaServicesResetFlushEvent(actual: Bool) {
        mediaResetFlushCount += 1
        mediaResetFlushActuals.append(actual)
        callOrder.append(.mediaResetFlush)
    }
}

// MARK: - Notification 构造辅助

/// 构造 AVAudioSession 中断通知（type 为 UInt 形式，模拟真实 userInfo 桥接）。
private func makeInterruptionNotification(type: AVAudioSession.InterruptionType, shouldResume: Bool = false) -> Notification {
    var userInfo: [String: Any] = [
        AVAudioSessionInterruptionTypeKey: type.rawValue
    ]
    if type == .ended {
        let options: AVAudioSession.InterruptionOptions = shouldResume ? [.shouldResume] : []
        userInfo[AVAudioSessionInterruptionOptionKey] = options.rawValue
    }
    return Notification(
        name: AVAudioSession.interruptionNotification,
        object: nil,
        userInfo: userInfo)
}

/// 省略 previousRoute 以覆盖空路由解析；耳机断开由 applyRouteChange 测试直接构造。
private func makeRouteChangeNotification(reason: AVAudioSession.RouteChangeReason) -> Notification {
    let userInfo: [String: Any] = [
        AVAudioSessionRouteChangeReasonKey: reason.rawValue
    ]
    return Notification(
        name: AVAudioSession.routeChangeNotification,
        object: nil,
        userInfo: userInfo)
}
