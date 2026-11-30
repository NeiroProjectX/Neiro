import Foundation

// MARK: - A–B slice loop

/// 以毫秒表示的 A-B 循环区间；需要校验端点时使用 validated 构造。
struct Slice: Equatable, Hashable {
    let startMs: Int64
    let endMs: Int64

    static let minimumGapMs: Int64 = 1_000

    /// 用任意两点构造，内部排序为 start<=end。两点过近（< minGapMs）返回 nil。
    /// `durationMs` 用于上界校验（<=0 视为未知，跳过上界检查但仍做 gap 校验）。
    static func validated(a: Int64, b: Int64, durationMs: Int64,
                          minGapMs: Int64 = Slice.minimumGapMs) -> Slice? {
        guard a >= 0, b >= 0 else { return nil }             // 负值非法
        let lo = Swift.min(a, b)
        let hi = Swift.max(a, b)
        guard hi - lo >= minGapMs else { return nil }        // 过近不启用
        if durationMs > 0, hi > durationMs { return nil }    // 超 duration 不启用
        return Slice(startMs: lo, endMs: hi)
    }

    var startSeconds: Double { Double(startMs) / 1000 }
    var endSeconds: Double { Double(endMs) / 1000 }
    var lengthMs: Int64 { endMs - startMs }
}

/// 循环决策的播放快照；拖动期间抑制定位，提交后再校准。
/// sliceModeEnabled 仅记录选择模式，不影响已激活区间的循环。
struct SliceLoopInput: Equatable {
    var sliceModeEnabled: Bool
    var userScrubbing: Bool
    var mediaId: String
    var positionMs: Int64
    var durationMs: Int64
    var activeSlice: Slice?
}

/// 由播放器执行的循环决策。
enum SliceLoopAction: Equatable {
    case none
    case seekTo(positionMs: Int64)
}

/// 秒数与毫秒之间的安全转换，避免异常媒体时长转换为 Int64 时溢出。
enum SliceLoopTime {
    /// 严格正数转换：用于 duration / range end，要求 seconds > 0 且毫秒 >=1。
    static func milliseconds(from seconds: Double) -> Int64? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        let milliseconds = seconds * 1000
        guard milliseconds.isFinite,
              milliseconds < Double(Int64.max),
              milliseconds >= 1 else { return nil }
        return Int64(milliseconds.rounded(.down))
    }

    /// 允许零起点，避免过滤从零开始的本地音频区间；无效值或溢出返回 nil。
    static func millisecondsAllowingZero(from seconds: Double) -> Int64? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        let milliseconds = seconds * 1000
        guard milliseconds.isFinite,
              milliseconds < Double(Int64.max),
              milliseconds >= 0 else { return nil }
        return Int64(milliseconds.rounded(.down))
    }
}

/// 绑定边界观察器与曲目身份，使旧注册的排队回调失效。
struct SliceLoopObserverIdentity: Equatable {
    let generation: Int
    let mediaId: String
    let playbackGeneration: Int
    let endMs: Int64
}

/// 校验边界回调是否仍对应当前注册、曲目和区间。
struct SliceLoopObserverGate {
    private(set) var generation: Int = 0

    mutating func register(mediaId: String, playbackGeneration: Int,
                           endMs: Int64) -> SliceLoopObserverIdentity {
        generation &+= 1
        return SliceLoopObserverIdentity(
            generation: generation,
            mediaId: mediaId,
            playbackGeneration: playbackGeneration,
            endMs: endMs)
    }

    mutating func invalidate() {
        generation &+= 1
    }

    func accepts(_ identity: SliceLoopObserverIdentity,
                 mediaId: String,
                 playbackGeneration: Int,
                 endMs: Int64,
                 active: Bool) -> Bool {
        active &&
            identity.generation == generation &&
            identity.mediaId == mediaId &&
            identity.playbackGeneration == playbackGeneration &&
            identity.endMs == endMs
    }
}

/// 手动 seek/scrub commit 的事件驱动校准入口。
/// 不依赖 periodic observer；调用方只在明确的 seek commit 后调用一次。
enum SliceLoopSeekCommitPolicy {
    static func decide(nowElapsedMs: Int64,
                       input: SliceLoopInput,
                       engine: inout SliceLoopEngine) -> SliceLoopAction {
        engine.decide(nowElapsedMs: nowElapsedMs, input: input)
    }
}

/// 仅当前播放项就绪、时长有效且可定位时允许设置循环。
enum ABLoopSetPolicy {
    static func canSet(currentItemMatches: Bool,
                       statusReady: Bool,
                       durationMs: Int64,
                       seekable: Bool) -> Bool {
        currentItemMatches && statusReady && seekable && durationMs > 0
    }
}

/// 分别校验媒体可定位性与 A/B 端点是否位于可定位区间。
enum ABLoopSeekabilityPolicy {
    struct SeekableRange: Equatable {
        let startMs: Int64
        let endMs: Int64
    }

    /// 有效区间与媒体时长相交即可进入选择模式，不要求从零开始；端点另行逐点校验。
    static func canSeek(ranges: [SeekableRange],
                        durationMs: Int64) -> Bool {
        guard durationMs > 0 else { return false }
        guard !ranges.isEmpty else { return false }
        // 完全位于媒体时长之外的区间不能解锁选择模式。
        return ranges.contains { range in
            range.endMs > range.startMs &&
                range.endMs > 0 &&
                range.startMs < durationMs
        }
    }

    /// 端点位于任一可定位区间内时允许设置，区间两端均包含。
    static func pointIsSeekable(_ pointMs: Int64, in ranges: [SeekableRange]) -> Bool {
        guard pointMs >= 0 else { return false }
        return ranges.contains { range in
            range.startMs <= pointMs && pointMs <= range.endMs
        }
    }
}

/// A-B 循环在自然 item end 事件中的优先级策略。
enum ABLoopTrackEndPolicy {
    static func shouldRestart(abLoopActive: Bool, slice: Slice?) -> Bool {
        abLoopActive && slice != nil
    }
}

/// 端点身份。拖动时不允许 start/end 互换；初次两点选择仍由 `Slice.validated` 排序。
enum SliceLoopEndpoint: Equatable {
    case start
    case end
}

/// 已激活区间的端点拖动策略：始终 clamp 到合法区间，不通过自动排序交换视觉身份。
enum SliceLoopEndpointPolicy {
    static func clampedPositionMs(endpoint: SliceLoopEndpoint,
                                  requestedMs: Int64,
                                  activeSlice: Slice,
                                  durationMs: Int64) -> Int64 {
        switch endpoint {
        case .start:
            let upper = max(0, activeSlice.endMs - Slice.minimumGapMs)
            return min(max(0, requestedMs), upper)
        case .end:
            let lower = activeSlice.startMs + Slice.minimumGapMs
            let upper = max(lower, durationMs)
            return min(max(lower, requestedMs), upper)
        }
    }

    static func adjustedSlice(endpoint: SliceLoopEndpoint,
                              requestedMs: Int64,
                              activeSlice: Slice,
                              durationMs: Int64) -> Slice? {
        guard durationMs > 0 else { return nil }
        let adjusted = clampedPositionMs(endpoint: endpoint,
                                          requestedMs: requestedMs,
                                          activeSlice: activeSlice,
                                          durationMs: durationMs)
        let startMs: Int64
        let endMs: Int64
        switch endpoint {
        case .start:
            startMs = adjusted
            endMs = activeSlice.endMs
        case .end:
            startMs = activeSlice.startMs
            endMs = adjusted
        }
        guard startMs >= 0,
              endMs <= durationMs,
              endMs - startMs >= Slice.minimumGapMs else { return nil }
        return Slice(startMs: startMs, endMs: endMs)
    }

    /// VoiceOver 增减一步：约 1% 时长，限制在 100ms...1s。
    static func accessibilityStepMs(durationMs: Int64) -> Int64 {
        min(1_000, max(100, durationMs / 100))
    }
}

/// 端点触摸命中纯策略。当 A/B 间隔小于两个热区宽度时，重叠区按"最近端点"命中，
/// 而非固定优先 start。完全相等时按触点在中点左/右稳定选择。
enum SliceLoopEndpointHitPolicy {
    /// 按轨道坐标和热区半宽判断命中端点；均未命中时返回 nil。
    static func hitEndpoint(touchX: CGFloat,
                            startPx: CGFloat,
                            endPx: CGFloat,
                            hitHalfWidth: CGFloat) -> SliceLoopEndpoint? {
        let dStart = abs(touchX - startPx)
        let dEnd = abs(touchX - endPx)
        let startHit = dStart <= hitHalfWidth
        let endHit = dEnd <= hitHalfWidth
        switch (startHit, endHit) {
        case (false, false):
            return nil
        case (true, false):
            return .start
        case (false, true):
            return .end
        case (true, true):
            if dStart == dEnd {
                let mid = (startPx + endPx) / 2
                return touchX <= mid ? .start : .end
            }
            return dStart < dEnd ? .start : .end
        }
    }
}

/// 曲目改变或服务停用循环时清空界面的本地区间状态。
enum ABLoopUIResetPolicy {
    static func shouldReset(previousTrackID: String?,
                            currentTrackID: String?,
                            serviceActive: Bool) -> Bool {
        !serviceActive || previousTrackID != currentTrackID
    }
}

/// 根据边界事件与定位提交决定是否回到 A 点，不直接操作播放器。
/// 定位未完成时抑制重复动作，曲目改变时重置；拖动期间不回跳，提交后校准。
struct SliceLoopEngine {
    private var seekInFlight = false
    private var lastMediaId: String = ""

    /// 到达 B 点时回到 A；拖动、无区间或已有定位未完成时不执行动作。
    /// nowElapsedMs 不参与去重；调用方须在定位完成后调用 seekCompleted。
    mutating func onBoundaryReached(nowElapsedMs: Int64, input: SliceLoopInput) -> SliceLoopAction {
        reconcileMediaChange(input.mediaId)
        guard let slice = input.activeSlice else { return .none }
        guard !input.userScrubbing else { return .none }
        let target = slice.startMs
        guard !seekInFlight else { return .none }
        seekInFlight = true
        return .seekTo(positionMs: target)
    }

    /// 提交位置不在 [A, B) 时回到 A；拖动或定位未完成时不重复校准。
    /// nowElapsedMs 保留在接口中，但不参与决策。
    mutating func decide(nowElapsedMs: Int64, input: SliceLoopInput) -> SliceLoopAction {
        reconcileMediaChange(input.mediaId)
        guard let slice = input.activeSlice else { return .none }
        guard !input.userScrubbing else { return .none }
        guard input.positionMs < slice.startMs || input.positionMs >= slice.endMs else {
            return .none
        }
        let target = slice.startMs
        guard !seekInFlight else { return .none }
        seekInFlight = true
        return .seekTo(positionMs: target)
    }

    /// 仅由当前 seek 的完成回调调用；播放器负责拒绝旧 item/旧命令的迟到完成。
    mutating func seekCompleted() {
        seekInFlight = false
    }

    /// 清除待完成定位状态，保留曲目身份；适用于停止或清除当前区间。
    mutating func reset() {
        seekInFlight = false
    }

    // MARK: - 内部

    /// 曲目变化时解除旧定位的忙碌状态，避免阻塞新曲。
    private mutating func reconcileMediaChange(_ mediaId: String) {
        guard mediaId != lastMediaId else { return }
        lastMediaId = mediaId
        reset()
    }
}
