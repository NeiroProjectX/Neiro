import XCTest
@testable import Neiro

/// Verifies slice validation, boundary handling, seek completion, and loop policies.
final class SliceLoopEngineTests: XCTestCase {

    // MARK: - 辅助

    /// 使用时长 10 秒、循环区间 2–8 秒的默认输入。
    private func standardInput(
        sliceModeEnabled: Bool = true,
        userScrubbing: Bool = false,
        mediaId: String = "m1",
        positionMs: Int64 = 0,
        durationMs: Int64 = 10_000
    ) -> SliceLoopInput {
        let slice = Slice(startMs: 2_000, endMs: 8_000)
        return SliceLoopInput(
            sliceModeEnabled: sliceModeEnabled,
            userScrubbing: userScrubbing,
            mediaId: mediaId,
            positionMs: positionMs,
            durationMs: durationMs,
            activeSlice: slice
        )
    }

    // MARK: - boundary 与 seek 完成

    func testBoundaryAtBSeeksToA() {
        var engine = SliceLoopEngine()
        let input = standardInput(positionMs: 8_000)
        let action = engine.onBoundaryReached(nowElapsedMs: 1_000, input: input)
        XCTAssertEqual(action, .seekTo(positionMs: 2_000))
    }

    func testDuplicateBoundaryWhileSeekIsInFlightReturnsNone() {
        var engine = SliceLoopEngine()
        let input = standardInput(positionMs: 8_000)
        _ = engine.onBoundaryReached(nowElapsedMs: 1_000, input: input)
        let action = engine.onBoundaryReached(nowElapsedMs: 1_200, input: input)
        XCTAssertEqual(action, .none)
    }

    func testSlowSeekDoesNotAllowDuplicateBoundaryAfterWallClockDelay() {
        var engine = SliceLoopEngine()
        let input = standardInput(positionMs: 8_000)
        _ = engine.onBoundaryReached(nowElapsedMs: 1_000, input: input)
        // Elapsed time must not substitute for seek completion.
        let action = engine.onBoundaryReached(nowElapsedMs: 1_700, input: input)
        XCTAssertEqual(action, .none)
    }

    func testShortestSliceAtDoubleSpeedLoopsForTwentyConsecutiveRounds() {
        var engine = SliceLoopEngine()
        let input = SliceLoopInput(sliceModeEnabled: true, userScrubbing: false, mediaId: "short",
                                   positionMs: 3_000, durationMs: 10_000,
                                   activeSlice: Slice(startMs: 2_000, endMs: 3_000))
        for round in 0..<20 {
            let elapsed = Int64(round * 500)
            XCTAssertEqual(engine.onBoundaryReached(nowElapsedMs: elapsed, input: input), .seekTo(positionMs: 2_000))
            XCTAssertEqual(engine.onBoundaryReached(nowElapsedMs: elapsed + 1, input: input), .none)
            engine.seekCompleted()
        }
    }

    // MARK: - 无激活区间 / scrubbing

    func testBoundaryNoActiveSliceReturnsNone() {
        var engine = SliceLoopEngine()
        var input = standardInput(positionMs: 8_000)
        input.activeSlice = nil
        let action = engine.onBoundaryReached(nowElapsedMs: 1_000, input: input)
        XCTAssertEqual(action, .none)
    }

    func testBoundaryUserScrubbingIgnoresSeek() {
        var engine = SliceLoopEngine()
        let input = standardInput(userScrubbing: true, positionMs: 8_000)
        let action = engine.onBoundaryReached(nowElapsedMs: 1_000, input: input)
        XCTAssertEqual(action, .none)
    }

    // MARK: - 切 mediaId 重置

    func testMediaIdChangeResetsInFlightSeek() {
        var engine = SliceLoopEngine()
        let input = standardInput(positionMs: 8_000)
        _ = engine.onBoundaryReached(nowElapsedMs: 1_000, input: input)
        var input2 = input
        input2.mediaId = "m2"
        let action = engine.onBoundaryReached(nowElapsedMs: 1_050, input: input2)
        XCTAssertEqual(action, .seekTo(positionMs: 2_000),
                       "切轨后旧 seek 不应阻止新轨的第一次 boundary")
    }

    func testMediaIdChangeResetsLastTarget() {
        var engine = SliceLoopEngine()
        _ = engine.onBoundaryReached(nowElapsedMs: 1_000, input: standardInput(positionMs: 8_000))
        let m2Slice = Slice(startMs: 1_500, endMs: 8_000)
        let input2 = SliceLoopInput(
            sliceModeEnabled: true, userScrubbing: false, mediaId: "m2",
            positionMs: 8_000, durationMs: 10_000, activeSlice: m2Slice
        )
        let action = engine.onBoundaryReached(nowElapsedMs: 1_050, input: input2)
        XCTAssertEqual(action, .seekTo(positionMs: 1_500))
    }

    // MARK: - A-B 优先于 LoopMode（引擎逻辑）

    /// 验证引擎到达 B 后回到 A，不依赖外部 LoopMode；服务层的播放结束优先级另行验证。
    func testABLoopSeeksToAEvenIfLoopModeWouldBeSingle() {
        var engine = SliceLoopEngine()
        let input = standardInput(positionMs: 8_000)
        let action = engine.onBoundaryReached(nowElapsedMs: 1_000, input: input)
        XCTAssertEqual(action, .seekTo(positionMs: 2_000))
    }

    // MARK: - decide 校准：position 已过 B → seekTo A

    func testDecidePositionBeforeBReturnsNone() {
        var engine = SliceLoopEngine()
        let input = standardInput(positionMs: 5_000)
        let action = engine.decide(nowElapsedMs: 1_000, input: input)
        XCTAssertEqual(action, .none)
    }

    func testDecidePositionBeforeASeeksToA() {
        var engine = SliceLoopEngine()
        let input = standardInput(positionMs: 1_500)
        let action = engine.decide(nowElapsedMs: 1_000, input: input)
        XCTAssertEqual(action, .seekTo(positionMs: 2_000))
    }

    func testDecidePositionAtBSeeksToA() {
        var engine = SliceLoopEngine()
        let input = standardInput(positionMs: 8_000)
        let action = engine.decide(nowElapsedMs: 1_000, input: input)
        XCTAssertEqual(action, .seekTo(positionMs: 2_000))
    }

    func testDecidePositionPastBSeeksToA() {
        var engine = SliceLoopEngine()
        let input = standardInput(positionMs: 9_500)
        let action = engine.decide(nowElapsedMs: 1_000, input: input)
        XCTAssertEqual(action, .seekTo(positionMs: 2_000))
    }

    func testDecideUserScrubbingIgnoresSeek() {
        var engine = SliceLoopEngine()
        let input = standardInput(userScrubbing: true, positionMs: 9_500)
        let action = engine.decide(nowElapsedMs: 1_000, input: input)
        XCTAssertEqual(action, .none)
    }

    func testDecideNoActiveSliceReturnsNone() {
        var engine = SliceLoopEngine()
        var input = standardInput(positionMs: 9_500)
        input.activeSlice = nil
        let action = engine.decide(nowElapsedMs: 1_000, input: input)
        XCTAssertEqual(action, .none)
    }

    // MARK: - reset()

    func testResetClearsInFlightSeek() {
        var engine = SliceLoopEngine()
        let input = standardInput(positionMs: 8_000)
        _ = engine.onBoundaryReached(nowElapsedMs: 1_000, input: input)
        engine.reset()
        let action = engine.onBoundaryReached(nowElapsedMs: 1_050, input: input)
        XCTAssertEqual(action, .seekTo(positionMs: 2_000))
    }

    // MARK: - Slice.validated 非法选择

    func testSliceValidatedTooCloseReturnsNil() {
        let s = Slice.validated(a: 2_000, b: 2_400, durationMs: 10_000)
        XCTAssertNil(s)
    }

    func testSliceValidatedExceedsDurationReturnsNil() {
        let s = Slice.validated(a: 2_000, b: 12_000, durationMs: 10_000)
        XCTAssertNil(s)
    }

    func testSliceValidatedNegativeReturnsNil() {
        let s = Slice.validated(a: -1_000, b: 5_000, durationMs: 10_000)
        XCTAssertNil(s)
    }

    func testSliceValidatedUnknownDurationSkipsUpperCheck() {
        let s = Slice.validated(a: 2_000, b: 50_000, durationMs: 0)
        XCTAssertNotNil(s)
        XCTAssertEqual(s?.startMs, 2_000)
        XCTAssertEqual(s?.endMs, 50_000)
    }

    func testSliceValidatedSortsEndpoints() {
        let s = Slice.validated(a: 8_000, b: 2_000, durationMs: 10_000)
        XCTAssertEqual(s?.startMs, 2_000)
        XCTAssertEqual(s?.endMs, 8_000)
    }

    func testSliceValidatedAtMinGapSucceeds() {
        let s = Slice.validated(a: 2_000, b: 3_000, durationMs: 10_000)
        XCTAssertNotNil(s)
    }

    // MARK: - observer registration identity

    func testObserverGateRejectsLateCallbackAfterInvalidation() {
        var gate = SliceLoopObserverGate()
        let old = gate.register(mediaId: "m1", playbackGeneration: 3, endMs: 8_000)
        gate.invalidate()

        XCTAssertFalse(gate.accepts(old,
                                    mediaId: "m1",
                                    playbackGeneration: 3,
                                    endMs: 8_000,
                                    active: true))
    }

    func testObserverGateRejectsOldRegistrationAfterReplacementAndAcceptsNew() {
        var gate = SliceLoopObserverGate()
        let old = gate.register(mediaId: "m1", playbackGeneration: 3, endMs: 8_000)
        let current = gate.register(mediaId: "m1", playbackGeneration: 3, endMs: 7_500)

        XCTAssertFalse(gate.accepts(old,
                                    mediaId: "m1",
                                    playbackGeneration: 3,
                                    endMs: 8_000,
                                    active: true))
        XCTAssertTrue(gate.accepts(current,
                                   mediaId: "m1",
                                   playbackGeneration: 3,
                                   endMs: 7_500,
                                   active: true))
        XCTAssertFalse(gate.accepts(current,
                                    mediaId: "m2",
                                    playbackGeneration: 3,
                                    endMs: 7_500,
                                    active: true))
    }

    // MARK: - UI reset policy

    func testUIResetPolicyResetsWhenServiceClearsLoop() {
        XCTAssertTrue(ABLoopUIResetPolicy.shouldReset(
            previousTrackID: "m1", currentTrackID: "m1", serviceActive: false))
    }

    func testUIResetPolicyResetsWhenTrackIdentityChanges() {
        XCTAssertTrue(ABLoopUIResetPolicy.shouldReset(
            previousTrackID: "m1", currentTrackID: "m2", serviceActive: true))
    }

    func testUIResetPolicyKeepsStateForSameActiveLoop() {
        XCTAssertFalse(ABLoopUIResetPolicy.shouldReset(
            previousTrackID: "m1", currentTrackID: "m1", serviceActive: true))
    }

    // MARK: - endpoint drag clamp

    func testStartEndpointClampDoesNotCrossEndOrSwapIdentity() {
        let active = Slice(startMs: 2_000, endMs: 8_000)
        let adjusted = SliceLoopEndpointPolicy.adjustedSlice(
            endpoint: .start,
            requestedMs: 9_500,
            activeSlice: active,
            durationMs: 10_000)

        XCTAssertEqual(adjusted?.startMs, 7_000)
        XCTAssertEqual(adjusted?.endMs, 8_000)
        XCTAssertLessThan(adjusted?.startMs ?? 0, adjusted?.endMs ?? 0)
    }

    func testEndEndpointClampDoesNotCrossStartOrSwapIdentity() {
        let active = Slice(startMs: 2_000, endMs: 8_000)
        let adjusted = SliceLoopEndpointPolicy.adjustedSlice(
            endpoint: .end,
            requestedMs: 500,
            activeSlice: active,
            durationMs: 10_000)

        XCTAssertEqual(adjusted?.startMs, 2_000)
        XCTAssertEqual(adjusted?.endMs, 3_000)
        XCTAssertGreaterThan(adjusted?.endMs ?? 0, adjusted?.startMs ?? 0)
    }

    // MARK: - canSetABLoop policy

    func testABLoopSetPolicyRequiresReadyCurrentSeekableItemAndDuration() {
        XCTAssertTrue(ABLoopSetPolicy.canSet(
            currentItemMatches: true, statusReady: true, durationMs: 10_000, seekable: true))
        XCTAssertFalse(ABLoopSetPolicy.canSet(
            currentItemMatches: false, statusReady: true, durationMs: 10_000, seekable: true))
        XCTAssertFalse(ABLoopSetPolicy.canSet(
            currentItemMatches: true, statusReady: false, durationMs: 10_000, seekable: true))
        XCTAssertFalse(ABLoopSetPolicy.canSet(
            currentItemMatches: true, statusReady: true, durationMs: 0, seekable: true))
        XCTAssertFalse(ABLoopSetPolicy.canSet(
            currentItemMatches: true, statusReady: true, durationMs: 10_000, seekable: false))
    }

    // MARK: - manual seek commit event

    func testManualSeekCommitPastBUsesEventDrivenCalibration() {
        var engine = SliceLoopEngine()
        let input = standardInput(positionMs: 9_500)
        let action = SliceLoopSeekCommitPolicy.decide(
            nowElapsedMs: 4_000,
            input: input,
            engine: &engine)

        XCTAssertEqual(action, .seekTo(positionMs: 2_000))
    }

    func testManualSeekCommitInsideSliceDoesNotSeek() {
        var engine = SliceLoopEngine()
        let input = standardInput(positionMs: 5_000)
        let action = SliceLoopSeekCommitPolicy.decide(
            nowElapsedMs: 4_000,
            input: input,
            engine: &engine)

        XCTAssertEqual(action, .none)
    }

    // MARK: - track-end priority

    func testABLoopTrackEndPolicyWinsWhenLoopModeWouldOtherwiseRun() {
        XCTAssertTrue(ABLoopTrackEndPolicy.shouldRestart(
            abLoopActive: true,
            slice: Slice(startMs: 2_000, endMs: 8_000)))
        XCTAssertFalse(ABLoopTrackEndPolicy.shouldRestart(abLoopActive: false, slice: nil))
        XCTAssertFalse(ABLoopTrackEndPolicy.shouldRestart(abLoopActive: true, slice: nil))
    }

    /// stop-after-current-track 保持终止优先；A-B 仅在 continueLoop 时优先 LoopMode。
    func testStopAfterCurrentTrackRemainsTerminalBeforeAB() {
        XCTAssertEqual(
            AudioPlayerService.PersistenceTrackEndAction.resolve(stopAfterCurrentTrack: true),
            .stopAfterTerminal)
        XCTAssertEqual(
            AudioPlayerService.PersistenceTrackEndAction.resolve(stopAfterCurrentTrack: false),
            .continueLoop)
    }

    /// A-B 首次启用/明确 commit 若 position 已过 B，现有引擎校准路径回 A。
    func testInitialActivationPastBUsesExistingCalibrationPolicy() {
        var engine = SliceLoopEngine()
        let input = standardInput(positionMs: 9_000)
        let action = SliceLoopSeekCommitPolicy.decide(
            nowElapsedMs: 6_000,
            input: input,
            engine: &engine)
        XCTAssertEqual(action, .seekTo(positionMs: 2_000))
    }

    // MARK: - 端点拖动后越界校准

    /// authoritativePlaybackTime 的秒值转换为整数毫秒后，仍能驱动现有 B 后校准路径。
    func testAuthoritativePlaybackTimeConversionFeedsCalibration() {
        let authoritativeSeconds = 9.123
        let authoritativeMs = SliceLoopTime.millisecondsAllowingZero(from: authoritativeSeconds)
        XCTAssertEqual(authoritativeMs, 9_123)

        var engine = SliceLoopEngine()
        let input = standardInput(positionMs: authoritativeMs ?? 0)
        let action = SliceLoopSeekCommitPolicy.decide(
            nowElapsedMs: 7_000,
            input: input,
            engine: &engine)
        XCTAssertEqual(action, .seekTo(positionMs: 2_000))
    }

    /// 端点拖动后 current position >= 新 B → seek commit 校准应回 A。
    /// 模拟 B 从 8000 拖到 4000，而 position 仍在 5000（已越过新 B）。
    func testEndpointDragCommitCalibratesWhenPositionPastNewB() {
        var engine = SliceLoopEngine()
        let newSlice = Slice(startMs: 2_000, endMs: 4_000)
        let input = SliceLoopInput(
            sliceModeEnabled: true,
            userScrubbing: false,
            mediaId: "m1",
            positionMs: 5_000,            // 已越过新 B(4000)
            durationMs: 10_000,
            activeSlice: newSlice)
        let action = SliceLoopSeekCommitPolicy.decide(
            nowElapsedMs: 5_000,
            input: input,
            engine: &engine)

        XCTAssertEqual(action, .seekTo(positionMs: 2_000))
    }

    /// 端点拖动后 position 仍在新区间内 → 不 seek。
    func testEndpointDragCommitNoSeekWhenPositionInsideNewSlice() {
        var engine = SliceLoopEngine()
        let newSlice = Slice(startMs: 2_000, endMs: 7_000)
        let input = SliceLoopInput(
            sliceModeEnabled: true,
            userScrubbing: false,
            mediaId: "m1",
            positionMs: 5_000,            // 在新 [2000,7000] 内
            durationMs: 10_000,
            activeSlice: newSlice)
        let action = SliceLoopSeekCommitPolicy.decide(
            nowElapsedMs: 5_000,
            input: input,
            engine: &engine)

        XCTAssertEqual(action, .none)
    }

    // MARK: - seekability policy

    func testSeekabilityPolicyRejectsUnknownDuration() {
        XCTAssertFalse(ABLoopSeekabilityPolicy.canSeek(
            ranges: [ABLoopSeekabilityPolicy.SeekableRange(startMs: 0, endMs: 8_000)],
            durationMs: 0))
    }

    func testSeekabilityPolicyRejectsEmptyRanges() {
        XCTAssertFalse(ABLoopSeekabilityPolicy.canSeek(ranges: [], durationMs: 10_000))
    }

    func testSeekabilityPolicyAcceptsNonZeroStartRange() {
        // 非零起点但有效正长度的 seekable range（VOD/HLS 窗口）应允许进入选择模式。
        let ranges = [ABLoopSeekabilityPolicy.SeekableRange(startMs: 2_000, endMs: 8_000)]
        XCTAssertTrue(ABLoopSeekabilityPolicy.canSeek(ranges: ranges, durationMs: 10_000))
    }

    func testSeekabilityPolicyRejectsRangeCompletelyAfterDuration() {
        let ranges = [ABLoopSeekabilityPolicy.SeekableRange(startMs: 11_000, endMs: 12_000)]
        XCTAssertFalse(ABLoopSeekabilityPolicy.canSeek(ranges: ranges, durationMs: 10_000))
    }

    func testSeekabilityPolicyRejectsRangeCompletelyBeforeDuration() {
        let ranges = [ABLoopSeekabilityPolicy.SeekableRange(startMs: -2_000, endMs: -1_000)]
        XCTAssertFalse(ABLoopSeekabilityPolicy.canSeek(ranges: ranges, durationMs: 10_000))
    }

    func testSeekabilityPolicyAcceptsRangeIntersectingDurationFromBeforeStart() {
        let ranges = [ABLoopSeekabilityPolicy.SeekableRange(startMs: -2_000, endMs: 2_000)]
        XCTAssertTrue(ABLoopSeekabilityPolicy.canSeek(ranges: ranges, durationMs: 10_000))
    }

    func testSeekabilityPolicyRejectsZeroLengthRange() {
        let ranges = [ABLoopSeekabilityPolicy.SeekableRange(startMs: 2_000, endMs: 2_000)]
        XCTAssertFalse(ABLoopSeekabilityPolicy.canSeek(ranges: ranges, durationMs: 10_000))
    }

    func testSeekabilityPolicyAcceptsRangeCoveringStart() {
        let ranges = [ABLoopSeekabilityPolicy.SeekableRange(startMs: 0, endMs: 10_000)]
        XCTAssertTrue(ABLoopSeekabilityPolicy.canSeek(ranges: ranges, durationMs: 10_000))
    }

    func testSeekabilityPolicyPointIsSeekable() {
        let ranges = [ABLoopSeekabilityPolicy.SeekableRange(startMs: 0, endMs: 10_000)]
        XCTAssertTrue(ABLoopSeekabilityPolicy.pointIsSeekable(2_000, in: ranges))
        XCTAssertTrue(ABLoopSeekabilityPolicy.pointIsSeekable(8_000, in: ranges))
        XCTAssertFalse(ABLoopSeekabilityPolicy.pointIsSeekable(12_000, in: ranges))
        XCTAssertFalse(ABLoopSeekabilityPolicy.pointIsSeekable(-1, in: ranges))
    }

    /// 非零起点 range：范围内 A/B 落点允许，范围外落点仍拒绝（setABLoop 逐点把关）。
    func testSeekabilityPolicyPointOutsideNonZeroRangeRejected() {
        let ranges = [ABLoopSeekabilityPolicy.SeekableRange(startMs: 2_000, endMs: 8_000)]
        XCTAssertTrue(ABLoopSeekabilityPolicy.pointIsSeekable(3_000, in: ranges))
        XCTAssertTrue(ABLoopSeekabilityPolicy.pointIsSeekable(7_000, in: ranges))
        XCTAssertFalse(ABLoopSeekabilityPolicy.pointIsSeekable(1_000, in: ranges))
        XCTAssertFalse(ABLoopSeekabilityPolicy.pointIsSeekable(9_000, in: ranges))
    }

    // MARK: - range start=0 保留（adapter 语义对应纯策略）

    /// start=0 必须能转成 0 毫秒（允许零值），不能被严格正转换丢弃。
    func testRangeStartZeroIsPreservedAsZeroMilliseconds() {
        XCTAssertEqual(SliceLoopTime.millisecondsAllowingZero(from: 0), 0)
        XCTAssertEqual(SliceLoopTime.millisecondsAllowingZero(from: 2.0), 2_000)
    }

    /// start=0 + end=duration 的 range 应被保留且 canSeek=true（本地/on-demand 典型）。
    func testRangeFromZeroToDurationIsSeekable() {
        let ranges = [ABLoopSeekabilityPolicy.SeekableRange(startMs: 0, endMs: 10_000)]
        XCTAssertTrue(ABLoopSeekabilityPolicy.canSeek(ranges: ranges, durationMs: 10_000))
        XCTAssertTrue(ABLoopSeekabilityPolicy.pointIsSeekable(0, in: ranges))
    }

    /// 严格正转换仍拒绝 0：duration/range end 不能用 0。
    func testStrictPositiveMillisecondsRejectsZero() {
        XCTAssertNil(SliceLoopTime.milliseconds(from: 0))
        XCTAssertEqual(SliceLoopTime.milliseconds(from: 2.0), 2_000)
    }

    /// 负 start 不能通过允许零值转换。
    func testRangeNegativeStartRejected() {
        XCTAssertNil(SliceLoopTime.millisecondsAllowingZero(from: -1.0))
    }

    /// VoiceOver 一步调整使用 authoritative Slice 后，仍由整数策略 clamp，不能违反 minimumGap。
    func testAuthoritativeEndpointStepPreservesMinimumGap() {
        let authoritative = Slice(startMs: 2_000, endMs: 3_000)
        let endAdjusted = SliceLoopEndpointPolicy.adjustedSlice(
            endpoint: .end,
            requestedMs: 2_100,
            activeSlice: authoritative,
            durationMs: 10_000)
        XCTAssertEqual(endAdjusted?.startMs, 2_000)
        XCTAssertEqual(endAdjusted?.endMs, 3_000)
        XCTAssertEqual(endAdjusted?.lengthMs, Slice.minimumGapMs)
    }

    // MARK: - 端点重叠命中按最近

    /// 只命中 start。
    func testEndpointHitOnlyStart() {
        let hit = SliceLoopEndpointHitPolicy.hitEndpoint(
            touchX: 100, startPx: 100, endPx: 300, hitHalfWidth: 16)
        XCTAssertEqual(hit, .start)
    }

    /// 只命中 end。
    func testEndpointHitOnlyEnd() {
        let hit = SliceLoopEndpointHitPolicy.hitEndpoint(
            touchX: 300, startPx: 100, endPx: 300, hitHalfWidth: 16)
        XCTAssertEqual(hit, .end)
    }

    /// 都不命中。
    func testEndpointHitNeither() {
        let hit = SliceLoopEndpointHitPolicy.hitEndpoint(
            touchX: 200, startPx: 100, endPx: 300, hitHalfWidth: 16)
        XCTAssertNil(hit)
    }

    /// 重叠区且更靠近 start → 命中 start。
    func testEndpointHitOverlapCloserToStart() {
        // 触点落在两端命中区域的交集内，且更靠近 start。
        let hit = SliceLoopEndpointHitPolicy.hitEndpoint(
            touchX: 106, startPx: 100, endPx: 120, hitHalfWidth: 16)
        XCTAssertEqual(hit, .start)
    }

    /// 重叠区且更靠近 end → 命中 end。
    func testEndpointHitOverlapCloserToEnd() {
        let hit = SliceLoopEndpointHitPolicy.hitEndpoint(
            touchX: 114, startPx: 100, endPx: 120, hitHalfWidth: 16)
        XCTAssertEqual(hit, .end)
    }

    /// 重叠区正中点（距离相等）→ 按触点在中点左/右稳定选择。
    func testEndpointHitTieAtMidpointLeftPicksStart() {
        // 触点恰好位于中点，验证等距时稳定选择 start。
        let hit = SliceLoopEndpointHitPolicy.hitEndpoint(
            touchX: 110, startPx: 100, endPx: 120, hitHalfWidth: 16)
        XCTAssertEqual(hit, .start)
    }

    func testEndpointHitTieAtMidpointRightPicksEnd() {
        // touchX=111 > mid(110) → 选 end。
        let hit = SliceLoopEndpointHitPolicy.hitEndpoint(
            touchX: 111, startPx: 100, endPx: 120, hitHalfWidth: 16)
        XCTAssertEqual(hit, .end)
    }
}
