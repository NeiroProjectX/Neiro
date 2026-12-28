import AVFoundation
import Combine
import Darwin
import MediaPlayer
import Observation
import SwiftUI
import UIKit

enum AudioEffectTrackLoadResult {
    case track(AVAssetTrack)
    case unsupported(String)
}

/// Injectable asset preparation, so lifecycle tests can deliver results out of order.
typealias AudioEffectTrackLoader = @MainActor (AVPlayerItem) async throws -> AudioEffectTrackLoadResult

typealias ExternalAudioEffectsPreparer = @MainActor (
    URL, SourceRequestContext, String, @escaping @Sendable (HLSAudioPreparation.Progress) -> Void
) async throws -> HLSAudioPreparation.PreparedAudio

enum ExternalAudioEffectsPreparationState: Equatable {
    case idle
    case preparing(HLSAudioPreparation.Progress)
    case installing
    case failed(String)
}

// MARK: - 循环模式

/// 决定曲目自然结束后的播放顺序与循环方式。
enum LoopMode: String, CaseIterable, Identifiable {
    case list     // 列表：按顺序播完队列最后一首后停止
    case single   // 单曲循环
    case random   // 随机播放：避免连续重复同一首

    var id: String { rawValue }

    var iconName: String {
        switch self {
        case .list:    return "repeat"
        case .single:  return "repeat.1"
        case .random:  return "shuffle"
        }
    }

    /// 界面文案：`Text` 只有拿到 `LocalizedStringKey` 才会查 `Localizable.strings`。
    var label: LocalizedStringKey {
        switch self {
        case .list:    return "列表"
        case .single:  return "单曲"
        case .random:  return "随机"
        }
    }
}

/// 变速时的音调策略，通过 AVPlayer 算法生效，不提供独立移调。
enum PlaybackPitchMode: String, CaseIterable, Identifiable {
    case preserve
    case followSpeed

    var id: String { rawValue }

    /// 界面文案：`Text` 只有拿到 `LocalizedStringKey` 才会查 `Localizable.strings`。
    var title: LocalizedStringKey {
        switch self {
        case .preserve: return "保留音调"
        case .followSpeed: return "随速度变调"
        }
    }

    var algorithm: AVAudioTimePitchAlgorithm {
        switch self {
        case .preserve: return .spectral
        case .followSpeed: return .varispeed
        }
    }
}

/// 同步系统 SDK 回调读取的只读投影；不接受播放命令，不参与任何播放决策。
struct SystemPlaybackSnapshot: Sendable, Equatable {
    let duration: Double
    let isPlaying: Bool
    /// 是否处于播放或起播缓冲会话中（含 `wantsToPlay`），避免起播瞬间把 PiP 代理误判为暂停。
    let isSessionActive: Bool
    let position: Double
    let hostTime: Double
    let speed: Float

    init(
        duration: Double,
        isPlaying: Bool,
        isSessionActive: Bool? = nil,
        position: Double = 0,
        hostTime: Double = 0,
        speed: Float = 1.0
    ) {
        self.duration = duration
        self.isPlaying = isPlaying
        self.isSessionActive = isSessionActive ?? isPlaying
        self.position = position
        self.hostTime = hostTime
        self.speed = speed
    }

    /// 推算当前音轨内的实时播放进度（秒），供 PiP 播放代理对齐主控时间线。
    var interpolatedPosition: Double {
        let base = position.isFinite ? max(0, position) : 0
        let raw: Double
        if isPlaying, hostTime > 0 {
            let elapsed = CMClockGetTime(CMClockGetHostTimeClock()).seconds - hostTime
            raw = (elapsed > 0 && elapsed < 60) ? base + elapsed * Double(speed) : base
        } else {
            raw = base
        }
        if duration.isFinite, duration > 0 {
            return min(max(raw, 0), duration)
        }
        return max(raw, 0)
    }
}

enum SystemRemotePlaybackCommand: Sendable {
    case play, pause, nextTrack, previousTrack, skipForward, skipBackward
    case changePosition(Double)
}

/// 仅持有 Sendable 标量，全部读写使用同一把锁。
private final class SystemPlaybackSnapshotStore: @unchecked Sendable {
    private let lock = NSLock()
    private var value = SystemPlaybackSnapshot(duration: 0, isPlaying: false)

    func read() -> SystemPlaybackSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func update(
        duration: Double,
        isPlaying: Bool,
        isSessionActive: Bool,
        position: Double,
        hostTime: Double,
        speed: Float
    ) {
        lock.lock()
        defer { lock.unlock() }
        value = SystemPlaybackSnapshot(
            duration: duration,
            isPlaying: isPlaying,
            isSessionActive: isSessionActive,
            position: position,
            hostTime: hostTime,
            speed: speed
        )
    }
}

// MARK: - 播放器服务

/// 管理音频播放队列、进度、后台播放与系统媒体控制。
/// 播放命令和可观察状态由主 actor 管理；异步回调按播放代次隔离，释放时移除观察器与远程命令。
@Observable
@MainActor
final class AudioPlayerService {
    static let shared = AudioPlayerService()

    /// asmr.one 原生播放所需的 Referer；外部音源不得复用该值。
    static let asmrOneReferer = "https://www.asmr.one/"

    typealias ExternalMediaResolver = @MainActor (SourceTrackRef) async throws -> ResolvedExternalMedia

    /// 配置和 DSP 生命周期只有一个控制对象，弹窗不保存第二份音效状态。
    let audioEffects: AudioEffectGraph
    private(set) var externalEffectsPreparation: ExternalAudioEffectsPreparationState = .idle
    private let preparedAudioSourceIDs: Set<String>

    var canPrepareExternalAudioEffects: Bool {
        currentTrack.map(canPrepareExternalAudioEffects(for:)) ?? false
    }

    private func canPrepareExternalAudioEffects(for track: AudioTrack) -> Bool {
        guard !track.isVideoAudioTrack else { return false }
        guard case .external(let route) = track.mediaRoute,
              let sourceID = track.validatedSourceTrackRef?.work.descriptor.identityKey else { return false }
        return preparedAudioSourceIDs.contains(sourceID)
            && (route.kind == .hls || (route.kind == .progressiveAudio && track.pendingSourceTrackRef != nil))
    }

    var isPreparingExternalAudioEffects: Bool {
        switch externalEffectsPreparation {
        case .preparing, .installing: return true
        case .idle, .failed: return false
        }
    }

    // MARK: - 可观察状态

    private(set) var currentTrack: AudioTrack?
    /// 从 AVPlayer 时间控制状态同步实际播放状态；缓冲时为 false，锁屏速率据此更新。
    private(set) var isPlaying: Bool = false {
        didSet { updateSystemPlaybackSnapshot() }
    }
    private nonisolated let systemPlaybackState = SystemPlaybackSnapshotStore()
    /// PiP 的同步 delegate 可从任意队列读取，无需阻塞等待主线程。
    nonisolated var systemPlaybackSnapshot: SystemPlaybackSnapshot { systemPlaybackState.read() }

    private func updateSystemPlaybackSnapshot() {
        systemPlaybackState.update(
            duration: duration,
            isPlaying: isPlaying,
            isSessionActive: isPlaybackSessionActive,
            position: position,
            hostTime: lastPositionHostTime,
            speed: speed
        )
    }
    /// 播放意图独立于实际播放状态；缓冲时仍为 true，使用户可以暂停尚未出声的播放。
    /// 不可标注 `@ObservationIgnored`：`isPlaybackSessionActive` 同时依赖 `isPlaying` 与 `wantsToPlay`，
    /// 只有两者都可观察，SwiftUI 才能在"缓冲结束、意图被清除"（`isPlaying` 已为 false、仅 `wantsToPlay` 变化）时重新求值。
    private(set) var wantsToPlay: Bool = false {
        didSet { updateSystemPlaybackSnapshot() }
    }

    /// 是否处于播放会话中：包含缓冲等尚未出声但已保留播放意图的阶段。
    /// 详情页据此决定是否展示续播询问；只看 `isPlaying` 会把缓冲中的会话误判成空闲。
    /// 计算属性读取的两个存储属性都可观察，因此本属性可被 `onChange` 观察。
    var isPlaybackSessionActive: Bool { isPlaying || wantsToPlay }

    /// 播放/暂停按钮统一真相源：常规起播与缓冲随 `wantsToPlay` 即时切换，
    /// 若音频准备已失败且未出声则显示“播放”以便单次点击重试。
    var showsPauseControl: Bool {
        isPlaying || (wantsToPlay && itemEffectsState != .failed && error == nil)
    }
    /// 当前播放位置（秒）。
    private(set) var position: Double = 0
    /// 已缓冲可播放到的比例（0…1），供进度条画缓冲层；未知时为 0。
    private(set) var bufferedProgress: Double = 0
    /// 当前曲目封面的已播放段花色；空数组表示没有可用封面色，由视图回退到单色。
    /// 放在服务里是为了让全屏播放器和展开歌词页读同一个值，避免两处各自取色、各自缓存。
    private(set) var playedPalette = ArtworkPlayedPalette.empty
    /// 上次位置更新时间的 host clock，用于后台 PiP 推算；AVPlayer 后台 timebase 可能不更新。
    @ObservationIgnored private var lastPositionHostTime: Double = 0
    /// PiP 歌词位置监听器；显式位置变更时通知，不通过周期观察器推进。
    @ObservationIgnored private var pipLyricPositionListeners: [UUID: (Double) -> Void] = [:]

    // MARK: - 作品元数据内存缓存

    private static let workMetadataCacheLimit = 24
    @ObservationIgnored private var workMetadataCache: [Int: Work] = [:]
    @ObservationIgnored private var workMetadataCacheOrder: [Int] = []
    private(set) var workMetadataRevision: Int = 0

    /// 读取已缓存的作品详情，供全屏播放器展开首帧同步展示完整元数据。
    func cachedWork(for workID: Int) -> Work? {
        workMetadataCache[workID]
    }

    /// 缓存作品详情（上限 24 条），同 ID 覆盖并刷新最近访问顺序。
    func cacheWork(_ work: Work) {
        workMetadataCache[work.id] = work
        if let idx = workMetadataCacheOrder.firstIndex(of: work.id) {
            workMetadataCacheOrder.remove(at: idx)
        }
        workMetadataCacheOrder.append(work.id)
        while workMetadataCacheOrder.count > Self.workMetadataCacheLimit {
            let evictedID = workMetadataCacheOrder.removeFirst()
            workMetadataCache.removeValue(forKey: evictedID)
        }
        workMetadataRevision &+= 1
    }

    /// 直接读取播放器时间，避免依赖后台可能停更的周期位置快照；无效值返回零。
    var authoritativePlaybackTime: Double {
        let seconds = player.currentTime().seconds
        guard seconds.isFinite, seconds >= 0 else { return 0 }
        return seconds
    }

    // MARK: - PiP 推算播放位置

    /// 同步位置及其 host clock 基准；后台 timebase 停更时用于推算 PiP 位置。
    /// 不在周期回调中通知歌词，避免后台观察器停更导致歌词推进中断；显式位置变更另行通知。
    func updatePositionTracking(_ newPosition: Double) {
        position = newPosition
        lastPositionHostTime = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        updateSystemPlaybackSnapshot()
    }

    /// 根据当前位置筛选匹配的 `loadedTimeRanges` 缓冲终点并归一化为进度比例；
    /// 时长未知或目标位置尚未命中有效已缓冲区间时归 0。
    static func bufferedProgress(for ranges: [CMTimeRange], currentTime: Double, duration: Double) -> Double {
        guard duration.isFinite, duration > 0, currentTime.isFinite else { return 0 }
        let valid = ranges.compactMap { range -> (start: Double, end: Double)? in
            let start = range.start.seconds
            let length = range.duration.seconds
            guard start.isFinite, length.isFinite, length > 0 else { return nil }
            return (start, start + length)
        }
        guard let covering = valid
            .filter({ $0.start <= currentTime + 0.5 && $0.end >= currentTime })
            .max(by: { $0.end < $1.end }) else {
            return 0
        }
        return min(max(covering.end / duration, 0), 1)
    }

    /// 由当前正在播放/定位的目标位置所在区间刷新缓冲进度比例。
    private func updateBufferedProgress() {
        guard duration.isFinite, duration > 0,
              let item = player.currentItem else {
            if bufferedProgress != 0 { bufferedProgress = 0 }
            return
        }
        let ratio = Self.bufferedProgress(
            for: item.loadedTimeRanges.map(\.timeRangeValue),
            currentTime: position,
            duration: duration
        )
        if abs(ratio - bufferedProgress) > 0.001 { bufferedProgress = ratio }
    }

    /// 以 host clock 推算 PiP 位置；暂停或基准超过一分钟未更新时使用最近快照。
    var pipPlaybackPosition: Double {
        let hostNow = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let elapsed = hostNow - lastPositionHostTime
        if isPlaying, elapsed > 0, elapsed < 60 {
            return position + elapsed * Double(speed)
        }
        return position
    }

    // MARK: - PiP 歌词位置事件

    /// 注册歌词位置监听器，并立即以当前位置通知新监听器。
    @discardableResult
    func addPiPLyricPositionListener(_ handler: @escaping (Double) -> Void) -> UUID {
        let id = UUID()
        pipLyricPositionListeners[id] = handler
        handler(position)
        return id
    }

    /// 按注册标识移除歌词位置监听器；`nil` 不执行操作。
    func removePiPLyricPositionListener(_ id: UUID?) {
        guard let id else { return }
        pipLyricPositionListeners.removeValue(forKey: id)
    }

    /// 发布显式位置变更；先快照监听器，允许回调安全地注销自身。
    private func notifyPiPLyricPositionListeners(_ seconds: Double) {
        for listener in Array(pipLyricPositionListeners.values) {
            listener(seconds)
        }
    }

    // MARK: - PiP 歌词边界观察

    @ObservationIgnored private var pipBoundaryObserverToken: Any?
    /// 专用串行队列，避免后台 main queue 周期回调停更时歌词边界也停止推进。
    @ObservationIgnored private let pipBoundaryQueue = DispatchQueue(label: "pip.lyric.boundary")

    /// 在字幕起点触发主线程回调，避免依赖后台周期观察器；索引带 50ms 容差，回传时间保持原值。
    @discardableResult
    func addPiPLyricBoundaryObserver(times: [Double], handler: @escaping @MainActor @Sendable (Int, Double) -> Void) -> Any? {
        if let old = pipBoundaryObserverToken {
            player.removeTimeObserver(old)
            pipBoundaryObserverToken = nil
        }
        var sorted = times.filter { $0.isFinite && $0 >= 0 }
        sorted.sort()
        var unique: [Double] = []
        for v in sorted where unique.last != v { unique.append(v) }
        guard !unique.isEmpty else {
            return nil
        }
        let cmTimes: [NSValue] = unique.map { NSValue(time: CMTime(seconds: $0, preferredTimescale: 600)) }
        // 专用队列只读 AVPlayer 时间线，不跨 actor 读取服务的可变状态。
        let boundaryPlayer = player
        let boundaries = unique
        let token = player.addBoundaryTimeObserver(forTimes: cmTimes, queue: pipBoundaryQueue) { [weak boundaryPlayer] in
            guard let boundaryPlayer else { return }
            let t = boundaryPlayer.currentTime().seconds
            guard t.isFinite, t >= 0 else { return }
            // 回调可能略早于目标边界；解析索引时增加 50ms 容差，但保留原始时间传给 handler。
            let effectiveTime = t + 0.05
            var lo = 0, hi = boundaries.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if boundaries[mid] <= effectiveTime { lo = mid + 1 } else { hi = mid }
            }
            let idx = lo - 1
            DispatchQueue.main.async {
                handler(idx, t)
            }
        }
        pipBoundaryObserverToken = token
        return token
    }

    /// 移除当前 PiP boundary observer；过期 token 不会误删新观察器。
    func removePiPLyricBoundaryObserver(_ token: Any?) {
        guard let token else { return }
        if let current = pipBoundaryObserverToken, (current as AnyObject) === (token as AnyObject) {
            player.removeTimeObserver(current)
            pipBoundaryObserverToken = nil
        }
    }
    // MARK: - A-B 循环观察

    /// A-B 与 PiP 使用独立边界观察器，避免相互移除。
    @ObservationIgnored private var abLoopBoundaryObserverToken: Any?
    @ObservationIgnored private let abLoopQueue = DispatchQueue(label: "abloop.boundary")
    /// 拒绝观察器移除或重建后到达的迟到回调。
    @ObservationIgnored private var abLoopObserverGate = SliceLoopObserverGate()
    private(set) var abLoopActive: Bool = false
    /// A-B 状态清除版本，即使循环已停用也可通知观察者。
    private(set) var abLoopStateRevision: Int = 0
    /// 当前循环区间（毫秒）；未启用时为 nil。
    private(set) var abLoopSlice: Slice?
    /// 拖动期间忽略边界 seek，提交后再校准。
    @ObservationIgnored private(set) var abLoopUserScrubbing = false
    @ObservationIgnored private var abLoopEngine = SliceLoopEngine()
    @ObservationIgnored private var abLoopMediaId: String = ""
    /// 待就绪后激活的 A-B 循环区间（用于声音拾遗胶囊冷启动点播）。
    @ObservationIgnored private(set) var pendingABLoopSlice: Slice?

    /// 当前 item 就绪且具有有效时长和可 seek 范围时，才允许设置 A-B 区间。
    /// 直播、时长未知或不可 seek 的媒体返回 `false`。
    var canSetABLoop: Bool {
        guard !sleepTimerState.isWaitingForTrackEnd,
              currentTrack != nil,
              let item = player.currentItem,
              let observedItem = observedPlayerItem,
              observedItem === item,
              item.status == .readyToPlay,
              let durationMs = SliceLoopTime.milliseconds(from: duration) else {
            return false
        }
        let seekableRanges = ABLoopSeekabilityAdapter.ranges(from: item)
        let seekable = ABLoopSeekabilityPolicy.canSeek(ranges: seekableRanges,
                                                       durationMs: durationMs)
        return ABLoopSetPolicy.canSet(
            currentItemMatches: observedItem === item,
            statusReady: item.status == .readyToPlay,
            durationMs: durationMs,
            seekable: seekable)
    }

    /// 设置或清除 A-B 区间并更新边界观察器；无效或不可 seek 的区间不会启用。
    @discardableResult
    func setABLoop(slice: Slice?, restartAtStart: Bool = false) -> Bool {
        guard let slice else {
            clearABLoopState()
            return true
        }
        guard canSetABLoop,
              let durationMs = SliceLoopTime.milliseconds(from: duration),
              Slice.validated(a: slice.startMs, b: slice.endMs,
                              durationMs: durationMs) == slice else {
            return false
        }
        let seekableRanges = ABLoopSeekabilityAdapter.ranges(from: player.currentItem)
        guard ABLoopSeekabilityPolicy.pointIsSeekable(slice.startMs, in: seekableRanges),
              ABLoopSeekabilityPolicy.pointIsSeekable(slice.endMs, in: seekableRanges) else {
            return false
        }
        syncABLoopMediaId(currentTrack?.id ?? "")
        abLoopSlice = slice
        abLoopActive = true
        unqueueStandbyFromAVQueuePlayer()
        installABLoopBoundaryObserver(at: slice.endMs)
        if restartAtStart {
            // 创建选区后无论原播放头位置如何，都从最早端点开始；seek 不改变播放/暂停意图。
            seek(to: slice.startSeconds, shouldCalibrateABLoop: false)
        }
        return true
    }

    /// 设置拖动状态；松手后由 seek 提交事件校准，不依赖周期轮询。
    func setABLoopUserScrubbing(_ scrubbing: Bool) {
        abLoopUserScrubbing = scrubbing
    }

    /// 拖动端点时同步内存区间状态。
    func updateABLoopLive(slice: Slice) {
        guard canSetABLoop,
              let durationMs = SliceLoopTime.milliseconds(from: duration),
              Slice.validated(a: slice.startMs, b: slice.endMs,
                              durationMs: durationMs) == slice else { return }
        abLoopSlice = slice
        abLoopActive = true
    }

    /// 端点松手时校准播放位置并安装边界观察器。
    func commitABLoopEndpointDrag() {
        if let slice = abLoopSlice {
            installABLoopBoundaryObserver(at: slice.endMs)
        }
        let authoritativeMs = SliceLoopTime.millisecondsAllowingZero(from: authoritativePlaybackTime)
        calibrateABLoopAfterSeek(positionMs: authoritativeMs)
    }

    /// 使旧回调失效并移除当前 A-B 边界观察器；无 token 时也推进注册代次。
    func removeABLoopBoundaryObserver() {
        abLoopObserverGate.invalidate()
        if let token = abLoopBoundaryObserverToken {
            player.removeTimeObserver(token)
            abLoopBoundaryObserverToken = nil
        }
    }

    /// 为当前循环注册 B 点观察器；回调绑定曲目、播放代次与区间端点，防止旧回调触发新循环。
    private func installABLoopBoundaryObserver(at endMs: Int64) {
        removeABLoopBoundaryObserver()
        guard endMs > 0,
              let mediaId = currentTrack?.id else { return }
        let identity = abLoopObserverGate.register(
            mediaId: mediaId,
            playbackGeneration: playbackGeneration,
            endMs: endMs)
        let cmTime = NSValue(time: CMTime(seconds: Double(endMs) / 1000,
                                           preferredTimescale: 600))
        let token = player.addBoundaryTimeObserver(forTimes: [cmTime], queue: abLoopQueue) { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.abLoopObserverGate.accepts(
                        identity,
                        mediaId: self.currentTrack?.id ?? "",
                        playbackGeneration: self.playbackGeneration,
                        endMs: self.abLoopSlice?.endMs ?? -1,
                        active: self.abLoopActive) else { return }
                self.handleABLoopBoundaryReached(identity: identity)
            }
        }
        abLoopBoundaryObserverToken = token
    }

    /// 处理 B 点边界；注册门禁拒绝迟到回调，拖动期间忽略 seek。
    private func handleABLoopBoundaryReached(identity: SliceLoopObserverIdentity) {
        guard !checkSleepDeadline() else { return }
        guard abLoopObserverGate.accepts(
                identity,
                mediaId: currentTrack?.id ?? "",
                playbackGeneration: playbackGeneration,
                endMs: abLoopSlice?.endMs ?? -1,
                active: abLoopActive),
              let slice = abLoopSlice else { return }
        let nowMs = Self.continuousUptimeMs()
        let input = SliceLoopInput(
            sliceModeEnabled: true,
            userScrubbing: abLoopUserScrubbing,
            mediaId: abLoopMediaId,
            positionMs: SliceLoopTime.millisecondsAllowingZero(from: position) ?? 0,
            durationMs: SliceLoopTime.milliseconds(from: duration) ?? 0,
            activeSlice: slice)
        let action = abLoopEngine.onBoundaryReached(nowElapsedMs: nowMs, input: input)
        if case .seekTo(let targetMs) = action {
            seek(to: Double(targetMs) / 1000, source: .loop, shouldCalibrateABLoop: false)
        }
    }

    /// 在 seek 或拖动提交后校准循环，不依赖周期观察器；端点拖动使用播放器实时时间。
    private func calibrateABLoopAfterSeek(positionMs: Int64? = nil) {
        guard abLoopActive, !abLoopUserScrubbing, let slice = abLoopSlice else { return }
        let nowMs = Self.continuousUptimeMs()
        let input = SliceLoopInput(
            sliceModeEnabled: true,
            userScrubbing: false,
            mediaId: abLoopMediaId,
            positionMs: positionMs ?? SliceLoopTime.millisecondsAllowingZero(from: position) ?? 0,
            durationMs: SliceLoopTime.milliseconds(from: duration) ?? 0,
            activeSlice: slice)
        let action = SliceLoopSeekCommitPolicy.decide(
            nowElapsedMs: nowMs,
            input: input,
            engine: &abLoopEngine)
        if case .seekTo(let targetMs) = action {
            seek(to: Double(targetMs) / 1000, source: .loop, shouldCalibrateABLoop: false)
        }
    }

    private func syncABLoopMediaId(_ mediaId: String) {
        if mediaId != abLoopMediaId {
            abLoopMediaId = mediaId
            abLoopEngine.reset()
        }
    }

    /// 清除区间和引擎状态，并使已排队的边界回调失效。
    private func clearABLoopState() {
        seekRevision &+= 1
        removeABLoopBoundaryObserver()
        abLoopStateRevision &+= 1
        abLoopSlice = nil
        abLoopActive = false
        abLoopEngine.reset()
        abLoopUserScrubbing = false
        pendingABLoopSlice = nil
    }

    private(set) var duration: Double = 0 {
        didSet { updateSystemPlaybackSnapshot() }
    }
    private(set) var speed: Float = 1.0 {
        didSet { updateSystemPlaybackSnapshot() }
    }
    private(set) var playbackPitchMode: PlaybackPitchMode = .preserve
    private(set) var volume: Float = 1.0
    private(set) var speakerGuardNoticeRevision: Int = 0
    private(set) var speakerGuardNoticeMessage: String?
    @ObservationIgnored internal private(set) var speakerGuardNowPlayingClearCount: Int = 0
    @ObservationIgnored internal var audioOutputPortsProvider: () -> [AVAudioSession.Port] = {
        AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType)
    }
    @ObservationIgnored internal var systemVolumeEnabledOverride: Bool?
    @ObservationIgnored internal var blockSpeakerPlaybackOverride: Bool?
    internal var playerVolumeForTests: Float { player.volume }
    private(set) var queue: [AudioTrack] = []
    private(set) var currentIndex: Int = 0
    private(set) var loopMode: LoopMode = .list
    private(set) var error: String?

    // MARK: - 睡眠定时器
    private(set) var sleepTimerState: SleepTimerState = .inactive
    var sleepDeadline: Date? { sleepTimerState.deadline }
    var stopAfterCurrentTrack: Bool { sleepTimerState.finishCurrentTrack }
    @ObservationIgnored private let sleepNow: () -> Date
    @ObservationIgnored private var sleepDeadlineTimer: Timer?

    static let availableSpeeds: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    // MARK: - 私有存储

    private let player: AVQueuePlayer
    @ObservationIgnored private let systemIntegrationEnabled: Bool
    @ObservationIgnored private var standbyStore: StandbyQueueStore?
    @ObservationIgnored private var standbyQueueNeedsHydration = false
    @ObservationIgnored private var standbyPrivacyClearRequests = 0
    @ObservationIgnored private var standbySuppressedWorks = Set<Int>()
    @ObservationIgnored private var standbySuppressed = false
    @ObservationIgnored private let itemFactory: ((AudioTrack) -> AVPlayerItem?)?
    @ObservationIgnored private var externalMediaResolver: ExternalMediaResolver?
    @ObservationIgnored private let externalMediaNow: () -> Date
    @ObservationIgnored private(set) var externalMediaResolutionTask: Task<Void, Never>?
    @ObservationIgnored private let effectTrackLoader: AudioEffectTrackLoader
    @ObservationIgnored private(set) var itemPreparationTask: Task<Void, Never>?
    @ObservationIgnored private let externalAudioEffectsPreparer: ExternalAudioEffectsPreparer
    @ObservationIgnored private(set) var externalAudioEffectsPreparationTask: Task<Void, Never>?
    @ObservationIgnored private var preparedExternalAudio: HLSAudioPreparation.PreparedAudio?
    @ObservationIgnored private var effectDiagnosticsTask: Task<Void, Never>?
    @ObservationIgnored private var itemPreparationRevision: UInt64 = 0
    private var itemEffectsState: ItemEffectsState = .idle
    /// 正在等待 completion 的定位修订号，也是"定位完成前不出声"的门禁。
    @ObservationIgnored private var pendingPlaybackSeekRevision: UInt64?
    /// seek completion 的看门狗；防止系统漏回调时播放门禁永久无法解除。
    @ObservationIgnored private var seekWatchdogTask: Task<Void, Never>?
    /// 看门狗刚刚因超时解除门禁的定位修订号。
    /// 迟到的真实 completion 仍要收敛（它证明定位确实完成，此时启动播放不会跳回
    /// seek 之前的位置），但被更新 seek 取代的旧 completion 不得借此释放新门禁。
    @ObservationIgnored private var watchdogReleasedSeekRevision: UInt64?
    /// 判定定位门禁是否已被看门狗释放但真实定位结果仍在途。
    private var awaitsReleasedSeekConfirmation: Bool {
        watchdogReleasedSeekRevision != nil
    }
    /// 看门狗释放门禁的 host clock 时刻，用于给"拒绝实时读数"加一个上限。
    @ObservationIgnored private var watchdogReleasedSeekAt: Double?
    /// 实时时间落在这个容差内即认定定位已落地（涵盖 HLS 按分片对齐的落点偏差）。
    private static let releasedSeekLandingTolerance: Double = 5
    /// 释放后的宽限期；超过它仍未落地就停止冻结，接受实时读数反映播放器真实状态。
    private static let releasedSeekGraceSeconds: Double = 5
    /// 清除"看门狗已释放但真实结果未到达"的标记（含释放时刻）。
    private func clearReleasedSeekMarker() {
        watchdogReleasedSeekRevision = nil
        watchdogReleasedSeekAt = nil
    }
    /// 解析周期观察器的有效位置：定位在途（含尚未下发到 player 的待定位 seek）或看门狗释放窗口期避免读取未到位的旧时间。
    private func resolvedPeriodicTime(_ live: Double) -> Double? {
        guard pendingPlaybackSeekRevision == nil,
              pendingSeek == nil,
              mediaResetPendingSeek == nil else { return nil }
        let hostNow = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let elapsed = watchdogReleasedSeekAt.map { hostNow - $0 } ?? Double.infinity
        guard awaitsReleasedSeekConfirmation else {
            return live.isFinite && live >= 0 ? live : nil
        }
        // 非有限时间也须按宽限期到期清除标记，避免冻结窗口永久不自愈。
        guard live.isFinite, live >= 0 else {
            if elapsed >= Self.releasedSeekGraceSeconds { clearReleasedSeekMarker() }
            return nil
        }
        let landed = abs(live - position) <= Self.releasedSeekLandingTolerance
        guard landed || elapsed >= Self.releasedSeekGraceSeconds else { return nil }
        clearReleasedSeekMarker()
        return live
    }
    /// 媒体重置可能保留 wantsToPlay，但系统明确不允许自动续播。
    @ObservationIgnored private var itemAllowsAutomaticPlayback = true
    @ObservationIgnored private weak var reportedSourceFailureItem: AVPlayerItem?
    /// Tap 可能先于 AVPlayerItem 的具体网络错误失败；保留当时意图供原恢复策略分类。
    @ObservationIgnored private var tapSourceFailureWantsToPlay = false
    @ObservationIgnored private let recoverySleep: @Sendable (UInt64) async throws -> Void
    @ObservationIgnored private let interruptionSessionReclaimer: (@MainActor () -> Bool)?
    @ObservationIgnored private let stallWatchdogDelayNanoseconds: UInt64
    @ObservationIgnored private var isInterrupted = false
    /// 使已被新 seek/stop/换轨取代的完成回调失效。
    @ObservationIgnored private var seekRevision: UInt64 = 0
    /// 隔离音频资源请求与播放切轨；旧网络请求不得回写新曲目。
    @ObservationIgnored private let audioResourceGenerationGate = AudioResourceGenerationGate()
    @ObservationIgnored private var audioResourceLoader: AudioCacheResourceLoader?
    @ObservationIgnored var audioRangeCacheStore: any AudioRangeCacheStore = NoopAudioRangeCacheStore()
    @ObservationIgnored var audioStreamResolver: AudioStreamEndpointResolver = .default
    @ObservationIgnored var audioCacheMaintenance: AudioCacheMaintenance?
    /// 串行执行缓存保护迁移；丢弃旧迁移会使旧 key 永久保持受保护状态。
    @ObservationIgnored private var protectionCoordinator: AudioCacheProtectionCoordinator?
    /// 未启用时流媒体直接走原生 AVURLAsset，避免缓存探测延迟。
    @ObservationIgnored private(set) var isAudioCachingEnabled = false
    @ObservationIgnored private var timeObserverToken: Any?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    /// KVO 绑定的 item identity，用于拒绝已被替换的观察结果。
    @ObservationIgnored private var observedPlayerItem: AVPlayerItem?
    @ObservationIgnored private var timeControlObservation: NSKeyValueObservation?
    @ObservationIgnored private var currentItemObservation: NSKeyValueObservation?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var stalledObserver: NSObjectProtocol?
    @ObservationIgnored private var foregroundObserver: NSObjectProtocol?
    @ObservationIgnored private var stallWatchdogTask: Task<Void, Never>?
    @ObservationIgnored private var stallRebuildCount = 0
    @ObservationIgnored private var isStallRebuild = false
    private static let maxStallRebuilds = 2
    /// 配对保存命令与 target，以便释放时精确移除。
    @ObservationIgnored private var remoteCommandTargets: [(MPRemoteCommand, Any)] = []
    private var didSetupRemoteCommands = false
    @ObservationIgnored let systemNowPlayingSession: AudioNowPlayingSession?
    private var isHandlingCompletion = false
    private var didSetupAudioSession = false

    // MARK: - 无缝预缓冲（True Gapless Preload）
    private struct StandbyItem {
        let targetIndex: Int
        let track: AudioTrack
        let playerItem: AVPlayerItem
        let resourceLoader: AudioCacheResourceLoader?
        let preparedAudio: HLSAudioPreparation.PreparedAudio?
        let generation: Int
        let isReady: Bool
        let effectsPrepared: Bool
        let effectsUnsupportedReason: String?
    }
    @ObservationIgnored private var standbyItem: StandbyItem?
    @ObservationIgnored private var standbyPreloadTask: Task<Void, Never>?
    @ObservationIgnored private var didTriggerGaplessPreload = false
    @ObservationIgnored private var lastGaplessPreloadFailureUptime: Double?
    @ObservationIgnored private var isCommittingGaplessAdvance = false
    @ObservationIgnored private var authoritativeDurationState: (generation: Int, trackID: String, duration: TimeInterval)?
    @ObservationIgnored private var durationProbeTask: Task<Void, Never>?
    @ObservationIgnored var streamingDurationProber: (@Sendable (URL, String, [String: String], Bool) async -> Double?)?

    // MARK: - 本地断点与播放持久化
    /// 断点存储；未注入时禁用断点保存。
    var checkpointStore: PlaybackCheckpointStore?
    /// 持久化协调器；未注入时不发送历史、session 或断点事件。播放器仅发送不可变快照。
    var persistenceCoordinator: PlaybackPersistenceCoordinator?
    /// 持久化修订号分配器（供跨站隔离容器共享单调修订空间）。
    @ObservationIgnored var persistenceRevisionAllocator: PersistentRevisionAllocator?
    /// 测试可覆盖作用域数据库路径解析，默认使用 AccountStorageScope 标准目录。
    @ObservationIgnored var scopeStoreURLProvider: (String?) -> URL? = { AccountStorageScope.playbackStoreURL(forAccountKey: $0) }
    enum StorageSwitchReleaseTarget: Sendable, Equatable {
        case none
        case scope(String?)
    }

    private struct PendingScopeSwitchHandoff: Sendable {
        let originScopeToken: String
        let trackID: String
        let subjectTrack: AudioTrack
        let handoff: PlaybackPersistenceCoordinator.ActiveSessionHandoff
    }

    @ObservationIgnored private var didBindMountedStorageScope = false
    @ObservationIgnored private var isSuspendingPersistenceForScopeSwitch = false
    @ObservationIgnored private var mountedStorageScopeKey: String?
    @ObservationIgnored private var mountedOfficialAccountKey: String?
    @ObservationIgnored private var mountedPersistenceStore: PlaybackPersistenceStore?
    @ObservationIgnored private var mountedCheckpointStore: PlaybackCheckpointStore?
    @ObservationIgnored private var auxiliaryPersistenceEntries: [String: AuxiliaryPersistenceEntry] = [:]
    @ObservationIgnored private var pendingScopeSwitchHandoff: PendingScopeSwitchHandoff?
    @ObservationIgnored private var suspendedScopeSwitchEvents: [(event: PlaybackCoordinatorEvent, track: AudioTrack?)] = []

    @MainActor
    private final class AuxiliaryPersistenceEntry {
        let scopeToken: String
        let rawAccountKey: String?
        let selfHostedServerID: UUID?
        let store: PlaybackPersistenceStore
        let checkpointStore: PlaybackCheckpointStore
        let coordinator: PlaybackPersistenceCoordinator
        var pendingTask: Task<Void, Never>?

        init(
            scopeToken: String,
            rawAccountKey: String?,
            selfHostedServerID: UUID?,
            store: PlaybackPersistenceStore,
            checkpointStore: PlaybackCheckpointStore,
            coordinator: PlaybackPersistenceCoordinator
        ) {
            self.scopeToken = scopeToken
            self.rawAccountKey = rawAccountKey
            self.selfHostedServerID = selfHostedServerID
            self.store = store
            self.checkpointStore = checkpointStore
            self.coordinator = coordinator
        }
    }
    /// 切轨时递增，丢弃旧 item 的异步回调。
    private(set) var playbackGeneration = 0
    /// 曲目自然完播时递增，供详情与目录视图及时刷新「已听完」标记（含单曲循环）。
    private(set) var completedTrackRevision = 0
    /// 隐私清理只隔离持久化事件，不作废正在准备/定位的音频 item。
    @ObservationIgnored private var persistenceGeneration = 0
    /// 记录直接视频播放器当前接管的持久化会话，避免与后台暂停中的音频轨道互相覆盖。
    @ObservationIgnored private var activeDirectVideoSession: (generation: Int, track: AudioTrack, position: Double, duration: Double, isPlaying: Bool)? = nil
    /// 切轨时递增，防止迟到的封面覆盖新曲。
    private var artworkGeneration = 0
    @ObservationIgnored private var artworkTask: Task<Void, Never>?
    /// 拒绝迟到的旧断点写入，避免覆盖新位置或复活已清除断点。
    private var checkpointRevision = 0
    private var lastCheckpointPosition: Double = 0
    private var lastCheckpointTime: Date = .distantPast
    /// 恢复位置绑定到本次播放代次；普通切轨须清除，避免新曲消费旧位置。
    private var pendingSeek: Double?
    /// Media reset 专用恢复位置仅由同一播放代次消费，不发送普通 seek/tick 事件。
    private var mediaResetPendingSeek: (position: Double, generation: Int)?
    /// 曲末清除断点后避免重复清理；跳回有效区间时重置。
    private var didClearNearEnd = false
    /// 持久化事件链尾；新事件等待前一事件完成，保证提交顺序。
    @ObservationIgnored private var pendingPersistenceTask: Task<Void, Never>?
    /// 最近一次持久化失败仅保存在内存，不记录可能含路径或用户信息的底层错误。
    private(set) var lastPersistenceFailure: CoordinatorApplyOutcome?
    private(set) var persistenceFailureCount: UInt64 = 0
#if DEBUG
    /// 集成验证观察实际提交事件，不替代持久化协调器。
    @ObservationIgnored var persistenceEventObserver: ((PlaybackCoordinatorEvent) -> Void)?
#endif
    /// 基于单调时钟的周期 tick 节流基准，避免系统时间调整影响间隔。
    @ObservationIgnored private var lastPersistenceTickTimeMs: Int64 = 0
    /// 外源与自建文件树本地收听追踪基准（与主站协调器完全隔离）。
    @ObservationIgnored private var externalTrackingLastUptimeMs: Int64 = 0
    @ObservationIgnored private var externalTrackedTrackID: String?
    /// 跨过继续收听 5 秒门槛后已刷过一次即时入账的曲目 ID，避免前 15 秒等待导致列表漏同步。
    @ObservationIgnored private var eligibilityFlushedTrackID: String?

    /// 锁屏熄屏期间系统仍持续递增的单调时钟（毫秒），避免休眠期停表导致计时偏差。
    private static func continuousUptimeMs() -> Int64 {
        Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000)
    }
    /// stop 后重播创建新 session；暂停恢复则复用当前 session 并重置基准。
    @ObservationIgnored private var persistenceNeedsRestartAfterStop = false
    /// 协调系统音频中断、路由变化和媒体服务重置；适配器弱引用本服务。
    @ObservationIgnored private var systemMediaCoordinator: SystemMediaCoordinator?

    // MARK: - 网络恢复

    /// 按曲目隔离恢复失败窗口，默认每个窗口最多重建一次，总等待预算为 15 秒。
    @ObservationIgnored var recoveryPolicy = PlaybackRecoveryPolicy()
    /// 恢复预算使用可注入的单调时钟，避免系统时间调整影响判断。
    @ObservationIgnored var recoveryClock: PlaybackRecoveryClock = PlaybackRecoveryMonotonicClock()
    @ObservationIgnored private(set) var recoveryTask: Task<Void, Never>?
    /// 每次调度或取消时递增；迟到任务必须匹配当前 token，避免重建已变更状态或清除新任务。
    @ObservationIgnored private var recoveryToken: UInt64 = 0
    /// 自动重建保留当前失败窗口，且不取消触发重建的任务。
    @ObservationIgnored private var isRecoveryRebuild = false

    // MARK: - 持久化纯决策

    /// 根据恢复前的状态选择持久化事件。
    /// stop 后或启动时已有暂停曲目需要创建新 session；普通暂停恢复只需重置基准。
    enum PersistenceResumeAction: Equatable {
        case none
        case baselineReset
        case started
        static func resolve(isPlaying: Bool, wasStopped: Bool) -> PersistenceResumeAction {
            if isPlaying { return .none }
            return wasStopped ? .started : .baselineReset
        }
    }

    /// 决定曲目结束后是执行定时停止，还是继续应用循环模式。
    enum PersistenceTrackEndAction: Equatable {
        case stopAfterTerminal
        case continueLoop
        static func resolve(stopAfterCurrentTrack: Bool) -> PersistenceTrackEndAction {
            stopAfterCurrentTrack ? .stopAfterTerminal : .continueLoop
        }
    }

    // MARK: - 播放状态决策

    /// 将 AVPlayer 状态映射为实际播放、暂停或等待，避免把播放意图等同于正在出声。
    /// 等待时保留用户意图但不发送暂停事件；未知状态按暂停处理。
    enum PlaybackStateDecision: Equatable {
        case playing
        case paused
        case waiting

        static func resolve(timeControlStatus: AVPlayer.TimeControlStatus) -> PlaybackStateDecision {
            switch timeControlStatus {
            case .playing: return .playing
            case .paused: return .paused
            case .waitingToPlayAtSpecifiedRate: return .waiting
            @unknown default: return .paused
            }
        }

        var isActuallyPlaying: Bool { self == .playing }
    }

    /// 根据播放意图切换播放或暂停，使缓冲中的播放也能被用户取消。
    enum TogglePlayPauseDecision: Equatable {
        case shouldPlay
        case shouldPause

        static func resolve(wantsToPlay: Bool) -> TogglePlayPauseDecision {
            wantsToPlay ? .shouldPause : .shouldPlay
        }
    }

    /// 区分失败 item 的重建、重复播放请求与暂停后的实际恢复。
    enum ResumePlayDecision: Equatable {
        case rebuildAndResume
        case noOp
        case resume

        /// 失败 item 有当前曲目时先重建；已有播放意图则不重复启动。
        static func resolve(itemStatus: AVPlayerItem.Status?,
                            hasCurrentTrack: Bool,
                            wantsToPlay: Bool) -> ResumePlayDecision {
            if itemStatus == .failed, hasCurrentTrack { return .rebuildAndResume }
            return wantsToPlay ? .noOp : .resume
        }
    }

    init(player: AVQueuePlayer = AVQueuePlayer(),
         systemIntegrationEnabled: Bool = true,
         standbyStore: StandbyQueueStore? = nil,
         audioEffects: AudioEffectGraph? = nil,
         itemFactory: ((AudioTrack) -> AVPlayerItem?)? = nil,
         externalMediaResolver: ExternalMediaResolver? = nil,
         externalMediaNow: @escaping () -> Date = Date.init,
         effectTrackLoader: AudioEffectTrackLoader? = nil,
         externalAudioEffectsPreparer: ExternalAudioEffectsPreparer? = nil,
         preparedAudioSourceIDs: Set<String> = [],
         recoverySleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
         sleepNow: @escaping () -> Date = Date.init,
         interruptionSessionReclaimer: (@MainActor () -> Bool)? = nil,
         stallWatchdogDelayNanoseconds: UInt64 = 8_000_000_000) {
        self.player = player
        self.systemIntegrationEnabled = systemIntegrationEnabled
        self.standbyStore = standbyStore ?? (systemIntegrationEnabled ? StandbyQueueStore.production() : nil)
        self.audioEffects = audioEffects ?? AudioEffectGraph(
            settingsStore: systemIntegrationEnabled ? AudioEffectsSettingsStore(userDefaults: .standard) : nil)
        self.itemFactory = itemFactory
        self.externalMediaResolver = externalMediaResolver
        self.externalMediaNow = externalMediaNow
        self.effectTrackLoader = effectTrackLoader ?? Self.loadEffectTrack
        self.externalAudioEffectsPreparer = externalAudioEffectsPreparer ?? { url, context, identity, progress in
            try await HLSAudioPreparation.prepare(url: url, context: context, sourceIdentity: identity, onProgress: progress)
        }
        self.preparedAudioSourceIDs = preparedAudioSourceIDs
        self.recoverySleep = recoverySleep
        self.sleepNow = sleepNow
        self.interruptionSessionReclaimer = interruptionSessionReclaimer
        self.stallWatchdogDelayNanoseconds = stallWatchdogDelayNanoseconds
        self.systemNowPlayingSession = systemIntegrationEnabled ? AudioNowPlayingSession(player: player) : nil
        systemNowPlayingSession?.wantsActivation = { [weak self] in
            guard let self else { return false }
            return self.currentTrack != nil && self.wantsToPlay && !self.isInterrupted
        }
        systemNowPlayingSession?.didBecomeActive = { [weak self] in
            self?.refreshRemoteCommandAvailability()
            self?.updateNowPlayingInfo()
        }
        player.allowsExternalPlayback = true
        // 由服务统一处理曲目结束，避免播放器自动推进绕过队列策略。
        player.actionAtItemEnd = .none
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(
            forInterval: interval,
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.player.currentItem != nil else { return }
                let allowPositionUpdate = !self.isPreparingExternalAudioEffects
                    && self.pendingSeek == nil
                    && self.mediaResetPendingSeek == nil
                    && self.pendingPlaybackSeekRevision == nil
                if allowPositionUpdate {
                    let seconds = time.seconds
                    // 看门狗刚释放门禁时播放器时间仍是定位前的旧值，不能用它覆盖 position。
                    guard let resolved = self.resolvedPeriodicTime(seconds) else { return }
                    self.updatePositionTracking(resolved)
                    self.updateBufferedProgress()
                    self.updateNowPlayingInfoProgress()
                    self.checkSleepDeadline()
                    self.updateSleepFadeout()
                    self.maybePeriodicCheckpoint()
                    self.maybeClearNearEndCheckpoint()
                    self.maybeTriggerGaplessPreload()
                }
                self.maybePeriodicPersistenceTick(allowsEligibilityFlush: allowPositionUpdate)
            }
        }

        // 全局结束通知必须核对 item identity，避免 FilePreview 等独立播放器误触发队列切歌。
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard let item = note.object as? AVPlayerItem,
                      item === self.player.currentItem else { return }
                self.handleTrackEnd()
            }
        }

        stalledObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard let item = note.object as? AVPlayerItem,
                      item === self.player.currentItem else { return }
                self.handleRemoteStallRebuild(expectedItem: item, generation: self.playbackGeneration, requireNotPlaying: false)
            }
        }

        if systemIntegrationEnabled {
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.clearStaleInterruptionOnForegroundIfIdle()
                }
            }
        }

        // 无缝排队生效时由 AVQueuePlayer 直接推进至下一轨；监听 currentItem 变化完成轻量状态交接。
        currentItemObservation = player.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      let oldItem = self.observedPlayerItem,
                      let newItem = self.player.currentItem,
                      oldItem !== newItem,
                      let standby = self.standbyItem,
                      standby.playerItem === newItem else { return }
                self.commitGaplessAdvance(from: oldItem, to: standby)
            }
        }

        restoreStandbyTrackIfNeeded()
    }

    deinit {
        sleepDeadlineTimer?.invalidate()
        standbyPreloadTask?.cancel()
        externalMediaResolutionTask?.cancel()
        externalAudioEffectsPreparationTask?.cancel()
        if preparedExternalAudio != nil {
            player.pause()
            player.removeAllItems()
        }
        itemPreparationTask?.cancel()
        effectDiagnosticsTask?.cancel()
        // 看门狗弱引用 self，但任务本身仍会持有 item 直到超时；释放时一并取消。
        seekWatchdogTask?.cancel()
        stallWatchdogTask?.cancel()
        audioResourceLoader?.cancel()
        recoveryTask?.cancel()
        artworkTask?.cancel()
        // 释放当前缓存保护；已提交的迁移会持有维护器直至完成。
        protectionCoordinator?.migrate(to: nil)
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
        }
        if let token = abLoopBoundaryObserverToken { player.removeTimeObserver(token) }
        if let token = pipBoundaryObserverToken {
            player.removeTimeObserver(token)
        }
        if let observer = endObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = stalledObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = foregroundObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        statusObservation?.invalidate()
        timeControlObservation?.invalidate()
        currentItemObservation?.invalidate()
        for (command, target) in remoteCommandTargets {
            command.removeTarget(target)
        }
    }

    // MARK: - 音频会话

    /// 配置播放音频会话并注册系统媒体事件；配置失败会保留错误，后续调用可重试。
    func setupAudioSession() {
        guard systemIntegrationEnabled, !didSetupAudioSession else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [])
        } catch {
            self.error = "配置音频会话失败：\(NetworkErrorText.message(for: error, fallback: "音频会话配置失败，请重试"))"
            return
        }
        didSetupAudioSession = true
        // 同步注册通知，避免会话配置完成到下一次 actor 调度之间漏接系统事件。
        startSystemMediaCoordinatorOnMain()
    }

    @MainActor
    func attachSystemMediaCoordinator(_ coordinator: SystemMediaCoordinator) {
        systemMediaCoordinator = coordinator
    }

    @MainActor
    private func startSystemMediaCoordinatorOnMain() {
        guard systemMediaCoordinator == nil else { return }
        let coordinator = SystemMediaCoordinator(playerAdapter: self)
        coordinator.start()
        systemMediaCoordinator = coordinator
    }

    // MARK: - 队列与播放控制

    /// 替换队列并从指定索引开始播放；可指定初始 seek 位置（断点恢复用）与 A-B 循环区间（声音拾遗胶囊冷启动用）。
    func playQueue(_ tracks: [AudioTrack], from index: Int = 0, seekTo position: Double? = nil, abLoopSlice: Slice? = nil) {
        guard !tracks.isEmpty else { return }
        standbyQueueNeedsHydration = false
        queue = tracks
        loadAndPlay(at: clampIndex(index, in: tracks), seekTo: position, abLoopSlice: abLoopSlice)
    }

    /// 设置队列但不立即播放。
    func setQueue(_ tracks: [AudioTrack]) {
        standbyQueueNeedsHydration = false
        queue = tracks
        discardStandbyPreload()
    }

    /// 追加到队尾；当前没有曲目时从队首开始播放。
    func addToQueue(_ track: AudioTrack) {
        queue.append(track)
        if currentTrack == nil {
            loadAndPlay(at: 0)
        }
    }

    /// 替换为单曲队列并播放。
    func play(track: AudioTrack) {
        standbyQueueNeedsHydration = false
        queue = [track]
        NeiroLogger(category: "Player").info("开始播放音轨: \(track.title)")
        loadAndPlay(at: 0)
    }
    /// 恢复当前曲目；暂停恢复重置持久化基准，stop 后重播则创建新 session。
    func play() {
        guard !checkSleepDeadline(), currentTrack != nil else { return }
        itemAllowsAutomaticPlayback = true
        stallRebuildCount = 0
        if isInterrupted {
            if attemptReclaimStaleInterruption() {
                // 系统未补发 `.ended` 且当前会话可正常激活时，清除滞留中断状态并恢复。
            } else {
                wantsToPlay = true
                return
            }
        }
        _ = resumePlayback(fromInterruption: false)
    }

    private func attemptReclaimStaleInterruption() -> Bool {
        guard isInterrupted else { return true }
        if let reclaimer = interruptionSessionReclaimer {
            guard reclaimer() else { return false }
            isInterrupted = false
            systemMediaCoordinator?.clearStaleInterruptionState()
            return true
        }
        guard systemIntegrationEnabled else { return false }
        setupAudioSession()
        guard didSetupAudioSession else { return false }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            isInterrupted = false
            systemMediaCoordinator?.clearStaleInterruptionState()
            return true
        } catch {
            return false
        }
    }

    private func clearStaleInterruptionOnForegroundIfIdle() {
        guard systemIntegrationEnabled, isInterrupted else { return }
        let session = AVAudioSession.sharedInstance()
        guard !session.isOtherAudioPlaying else { return }
        guard attemptReclaimStaleInterruption() else { return }
        if wantsToPlay {
            _ = resumePlayback(fromInterruption: true)
        }
    }

    /// 集中处理用户恢复和系统中断恢复，共用失败 item 重建及持久化语义。
    private func resumePlayback(fromInterruption: Bool) -> Bool {
        guard !checkSleepDeadline(), let track = currentTrack else { return false }
        if enforceSpeakerPlaybackGuardBeforePlay() { return false }
        // 外部音源正在异步解析时，保留在途解析任务并升级自动起播许可，避免重复取消与重建造成挂起或二次请求。
        if externalMediaResolutionTask != nil {
            wantsToPlay = true
            itemAllowsAutomaticPlayback = true
            return true
        }
        // 普通暂停沿用当前 item；地址过期、item 丢失或 stop 后的新一轮播放重新构建/解析。
        let needsMediaRenewal = externalMediaResolutionTask == nil
            && (!wantsToPlay || fromInterruption || persistenceNeedsRestartAfterStop)
            && track.needsExternalMediaResolution(at: externalMediaNow(),
                                                  startingPlayback: persistenceNeedsRestartAfterStop)
        if itemEffectsState == .idle || itemEffectsState == .failed || player.currentItem == nil || needsMediaRenewal {
            let resumePosition = pendingSeek ?? mediaResetPendingSeek?.position ?? position
            loadAndPlay(at: currentIndex, seekTo: resumePosition, preservingSleepTimer: true)
            return error == nil
        }
        let decision = ResumePlayDecision.resolve(
            itemStatus: player.currentItem?.status,
            hasCurrentTrack: currentTrack != nil,
            wantsToPlay: fromInterruption ? false : wantsToPlay)
        if decision == .noOp {
            reconcilePlaybackIfReady()
            return true
        }
        setupAudioSession()
        guard !systemIntegrationEnabled || didSetupAudioSession else {
            wantsToPlay = false
            return false
        }
        do {
            if systemIntegrationEnabled { try AVAudioSession.sharedInstance().setActive(true) }
        } catch {
            self.error = "恢复音频会话失败：\(NetworkErrorText.message(for: error, fallback: "音频会话配置失败，请重试"))"
            NeiroLogger(category: "Player").error("恢复音频会话失败", detail: error.localizedDescription)
            wantsToPlay = false
            updateNowPlayingInfoProgress()
            return false
        }
        switch decision {
        case .rebuildAndResume:
            // failed item 无法由 player.play() 恢复；重建时保留位置并应用中断回退，不按自然结束处理。
            let resumePosition: TimeInterval
            if fromInterruption, position > 0.5,
               UserDefaults.standard.object(forKey: PlayerPreferencesKeys.rewindOnInterruption) as? Bool ?? true {
                resumePosition = max(0, position - 3)
            } else {
                resumePosition = position
            }
            loadAndPlay(at: currentIndex, seekTo: resumePosition, preservingSleepTimer: true)
            return error == nil
        case .noOp:
            return true
        case .resume:
            self.error = nil
            break
        }
        // 先设播放意图，再 play。timeControl KVO 只据此收敛 isPlaying，不改意图。
        if fromInterruption, position > 0.5,
           UserDefaults.standard.object(forKey: PlayerPreferencesKeys.rewindOnInterruption) as? Bool ?? true {
            seek(to: max(0, position - 3))
        }
        wantsToPlay = true
        let action = PersistenceResumeAction.resolve(isPlaying: isPlaying, wasStopped: persistenceNeedsRestartAfterStop)
        if action == .none { return true }
        activeDirectVideoSession = nil
        // 仅自定义 loader 消费缓存，因此恢复流式播放时重新保护当前 key。
        if audioResourceLoader != nil {
            migrateAudioCacheProtection(to: currentTrack.flatMap { AudioCacheKey(track: $0) })
        }
        updateSleepFadeout()
        reconcilePlaybackIfReady()
        // 恢复播放且未受防外放拦截时，补齐远控与完整锁屏元数据；否则清空锁屏信息。
        if !isSpeakerOutputCurrentlyBlocked {
            setupRemoteCommandsIfNeeded()
            updateNowPlayingInfo()
            systemNowPlayingSession?.activateIfPossible()
        } else {
            clearSystemNowPlayingForSpeakerGuard()
        }
        // 实际播放状态由 timeControlStatus KVO 更新，避免把播放命令当作已经出声。
        switch action {
        case .started:
            if let snap = makePersistenceSnapshot(isActuallyPlaying: true) {
                sendPersistenceEvent(.started(snap))
            }
            persistenceNeedsRestartAfterStop = false
            lastPersistenceTickTimeMs = Self.continuousUptimeMs()
        case .baselineReset:
            // 真实 .playing 到达时重置基准，不能把异步音轨准备/缓冲时间计入收听。
            break
        case .none:
            break
        }
        return true
    }

    /// 暂停当前曲目，保存断点并清除播放意图。
    func pause() {
        // 暂停会取消待执行的重建并重置失败窗口，使恢复后仍可再次尝试。
        cancelStallWatchdog()
        stallRebuildCount = 0
        cancelPendingRecovery(.reset)
        saveCurrentCheckpointIfAny()
        saveStandbySnapshot()
        let wasPlaying = isPlaying
        flushExternalOrFileTreePlayback(wasPlayingInterval: wasPlaying, willContinuePlaying: false)
        player.pause()
        isPlaying = false
        wantsToPlay = false
        updateNowPlayingInfoProgress()
        // 使用事件前的播放状态结算暂停前的末段时长。
        if let snap = makePersistenceSnapshot(isActuallyPlaying: wasPlaying) {
            sendPersistenceEvent(.paused(snap))
        }
    }

    /// 根据播放意图切换播放或暂停，缓冲时也可取消尚未出声的播放；失败停播时单次点击即重试。
    func togglePlayPause() {
        if (itemEffectsState == .failed || error != nil) && !isPlaying {
            _ = play()
            return
        }
        switch TogglePlayPauseDecision.resolve(wantsToPlay: wantsToPlay) {
        case .shouldPause: pause()
        case .shouldPlay: play()
        }
    }

    /// 以零容差跳转到指定秒数；距结尾至少 10 秒时恢复断点保存。
    func seek(to target: Double) {
        seek(to: target, source: .user, shouldCalibrateABLoop: true)
    }

    private enum SeekSource {
        case user, restoration, loop
    }

    /// 用户 seek 重开恢复窗口；恢复和循环定位保留已消耗的重试预算。
    private func seek(to target: Double, source: SeekSource = .user, shouldCalibrateABLoop: Bool) {
        guard target.isFinite, currentTrack != nil,
              SliceLoopTime.millisecondsAllowingZero(from: max(0, target)) != nil else { return }
        if source == .user {
            cancelStallWatchdog()
            stallRebuildCount = 0
            cancelPendingRecovery(.reset)
            pendingSeek = nil
            mediaResetPendingSeek = nil
        }
        seekRevision &+= 1
        let revision = seekRevision
        let generation = playbackGeneration
        let item = player.currentItem
        let sliceAtSeekStart = abLoopSlice
        // Seek 前结算当前播放时长，避免跳转丢失末段时间。
        if isPlaying {
            if source != .restoration {
                flushExternalOrFileTreePlayback(wasPlayingInterval: true, willContinuePlaying: true)
            }
            if let preSnap = makePersistenceSnapshot(isActuallyPlaying: true) {
                sendPersistenceEvent(.tick(preSnap))
            }
        }
        var clamped = max(0, min(target, duration.isFinite && duration > 0 ? duration : target))
        if let slice = abLoopSlice, abLoopActive {
            clamped = max(slice.startSeconds, min(slice.endSeconds, clamped))
        }
        // item 已 ready 也可能仍在等 Tap，两个准备条件都满足后再定位。
        let defersSeek = item?.status != .readyToPlay || itemEffectsState != .ready
        if defersSeek {
            pendingSeek = clamped
        }
        updatePositionTracking(clamped)
        updateBufferedProgress()
        // Seek 后边界观察器不会补发当前位置，因此显式通知监听器刷新歌词。
        notifyPiPLyricPositionListeners(clamped)
        let time = CMTime(seconds: clamped, preferredTimescale: 600)
        if abLoopActive { removeABLoopBoundaryObserver() }
        if !defersSeek {
            performTimelineSeek(to: time) { [weak self] finished in
                guard let self, self.seekRevision == revision,
                      self.playbackGeneration == generation,
                      self.player.currentItem === item else { return }
                self.abLoopEngine.seekCompleted()
                if self.abLoopActive, let slice = self.abLoopSlice {
                    // 旧注册已失效，避免迟到的 B 点回调抢占新一轮观察器。
                    self.installABLoopBoundaryObserver(at: slice.endMs)
                }
                if finished, shouldCalibrateABLoop || self.abLoopSlice != sliceAtSeekStart {
                    // seek 完成后按最新区间校准；同一区间的循环 seek 不递归触发。
                    self.calibrateABLoopAfterSeek(
                        positionMs: SliceLoopTime.millisecondsAllowingZero(from: self.authoritativePlaybackTime))
                }
            }
        }
        updateNowPlayingInfoProgress()
        if duration <= 0 || (duration - clamped >= 10 && duration - clamped >= 0) {
            didClearNearEnd = false
            lastCheckpointPosition = clamped
            lastCheckpointTime = Date()
        }
        if clamped < ResumeEligibilityPolicy.minPosition {
            eligibilityFlushedTrackID = nil
        }
        if duration <= 0 || (duration - clamped >= 20) {
            discardStandbyPreload()
        }
        saveCurrentCheckpointIfAny()
        // 提交新位置并重置基准，不累计 seek 期间时长。
        if let snap = makePersistenceSnapshot(isActuallyPlaying: isPlaying) {
            sendPersistenceEvent(.seekCommitted(snap))
        }
    }

    /// 定位看门狗预算（15 秒）：为弱网下 HLS 零容差定位重取分片与解码就位留出余量，
    /// 避免慢速健康定位误触发门禁解除，同时保证真卡死时能在单次交互内释放。
    private static let seekWatchdogBudgetNanoseconds: UInt64 = 15_000_000_000

    /// 取消待执行的定位看门狗。
    ///
    /// 与门禁成对：调用方必须在同一路径上处理 `pendingPlaybackSeekRevision`
    /// （清除它，或紧接着重新发起定位并重新布防）。只取消看门狗而留下门禁，
    /// 会让 `reconcilePlaybackIfReady` 永久拒绝启动播放。
    private func cancelSeekWatchdog() {
        seekWatchdogTask?.cancel()
        seekWatchdogTask = nil
    }

    /// 一次性解除定位门禁：清除修订号、丢弃看门狗释放记录并取消看门狗。
    private func releasePlaybackSeekGate() {
        pendingPlaybackSeekRevision = nil
        clearReleasedSeekMarker()
        cancelSeekWatchdog()
    }

    /// 消费到位的定位回调，释放对应修订号的定位门禁并取消看门狗。
    private func consumeSeekCompletion(revision: UInt64, finished: Bool) -> Bool {
        if pendingPlaybackSeekRevision == revision {
            pendingPlaybackSeekRevision = nil
            cancelSeekWatchdog()
            return true
        }
        guard finished, watchdogReleasedSeekRevision == revision else { return false }
        clearReleasedSeekMarker()
        cancelSeekWatchdog()
        return true
    }

    /// 启动定位完成看门狗任务，防范底层漏回调导致门禁死锁。
    private func scheduleSeekWatchdog(revision: UInt64, generation: Int,
                                      preparation: UInt64, item: AVPlayerItem) {
        seekWatchdogTask?.cancel()
        seekWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: AudioPlayerService.seekWatchdogBudgetNanoseconds)
            guard !Task.isCancelled, let self else { return }
            guard self.pendingPlaybackSeekRevision == revision,
                  self.playbackGeneration == generation,
                  self.itemPreparationRevision == preparation,
                  self.player.currentItem === item else { return }
            self.pendingPlaybackSeekRevision = nil
            self.seekWatchdogTask = nil
            self.watchdogReleasedSeekRevision = revision
            self.watchdogReleasedSeekAt = CMClockGetTime(CMClockGetHostTimeClock()).seconds
            if self.abLoopActive, let slice = self.abLoopSlice {
                self.abLoopEngine.seekCompleted()
                self.installABLoopBoundaryObserver(at: slice.endMs)
            }
        }
    }

    /// 当前定位完成前不出声；过期 completion 不得解除较新 seek 的播放门禁。
    private func performTimelineSeek(to time: CMTime,
                                     completion: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        guard let item = player.currentItem else { return }
        let revision = seekRevision
        let generation = playbackGeneration
        let preparation = itemPreparationRevision
        pendingPlaybackSeekRevision = revision
        // 新定位取代旧定位：上一次的看门狗释放记录不再适用于任何迟到 completion。
        clearReleasedSeekMarker()
        player.pause()
        isPlaying = false
        scheduleSeekWatchdog(revision: revision, generation: generation,
                             preparation: preparation, item: item)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            DispatchQueue.main.async {
                guard let self,
                      self.playbackGeneration == generation,
                      self.itemPreparationRevision == preparation,
                      self.player.currentItem === item else { return }
                guard self.consumeSeekCompletion(revision: revision, finished: finished) else {
                    if !finished, self.seekRevision == revision,
                       self.abLoopActive, let slice = self.abLoopSlice {
                        self.abLoopEngine.seekCompleted()
                        self.installABLoopBoundaryObserver(at: slice.endMs)
                    }
                    return
                }
                completion?(finished)
                // 只有"本次定位仍持有门禁"时才会走到失败分支：看门狗释放后的迟到回调
                // 已被 `consumeSeekCompletion` 用 `finished` 过滤，不会停掉已恢复的会话。
                if !finished {
                    if completion == nil, self.seekRevision == revision,
                       self.abLoopActive, let slice = self.abLoopSlice {
                        self.abLoopEngine.seekCompleted()
                        self.installABLoopBoundaryObserver(at: slice.endMs)
                    }
                    self.wantsToPlay = false
                    self.error = "播放定位未完成，请重试"
                }
                self.reconcilePlaybackIfReady()
                self.updateNowPlayingInfoProgress()
            }
        }
    }

    func skip(by seconds: Double) {
        seek(to: position + seconds)
    }

    /// 设置倍速；缓冲时仍按播放意图更新速率，中断期间不触发播放。
    func setSpeed(_ speed: Float) {
        guard Self.availableSpeeds.contains(speed) else { return }
        self.speed = speed
        reconcilePlaybackIfReady()
        updateNowPlayingInfoProgress()
    }

    /// 与倍速共用播放会话状态；只更新算法，不改变暂停、准备或恢复中的播放意图。
    func setPlaybackPitchMode(_ mode: PlaybackPitchMode) {
        playbackPitchMode = mode
        player.currentItem?.audioTimePitchAlgorithm = mode.algorithm
    }

    /// 配置仍由 Graph 保存；只有需要整轨准备的当前来源才替换播放资产。
    func setAudioEffectsEnabled(_ enabled: Bool) {
        guard audioEffects.settings.isEnabled != enabled else { return }
        audioEffects.setEnabled(enabled)
        guard canPrepareExternalAudioEffects, externalMediaResolutionTask == nil else { return }
        reloadCurrentItemForEffects()
    }

    func retryExternalAudioEffectsPreparation() {
        guard canPrepareExternalAudioEffects, audioEffects.settings.isEnabled,
              case .failed = externalEffectsPreparation else { return }
        reloadCurrentItemForEffects()
    }

    private func reloadCurrentItemForEffects() {
        guard let track = currentTrack else { return }
        preservePositionForEffectsReplacement()
        settlePlayingTail()
        removeABLoopBoundaryObserver()
        cancelPendingRecovery(.keep)
        error = nil
        _ = loadPlayerItem(for: track, generation: playbackGeneration,
                           allowsAutomaticPlayback: itemAllowsAutomaticPlayback)
        updateNowPlayingInfoProgress()
    }

    private func preservePositionForEffectsReplacement() {
        let live = player.currentTime().seconds
        // 门禁持有中，以及看门狗已释放但真实结果未到达时，`position` 是定位目标而
        // `live` 仍是定位前的旧值：必须用 `position`，否则会带着旧位置重建资产。
        let positionIsAhead = pendingPlaybackSeekRevision != nil || awaitsReleasedSeekConfirmation
        let target = pendingSeek ?? mediaResetPendingSeek?.position
            ?? (positionIsAhead ? position : (live.isFinite && live >= 0 ? live : position))
        if mediaResetPendingSeek != nil {
            mediaResetPendingSeek = (position: target, generation: playbackGeneration)
        } else {
            pendingSeek = target
        }
        updatePositionTracking(target)
    }

    /// 设置音量（0.0–1.0）。
    func setVolume(_ value: Float) {
        volume = min(max(value, 0), 1)
        updateSleepFadeout()
    }

    func setSystemVolumeEnabled(_ enabled: Bool) {
        systemVolumeEnabledOverride = nil
        updateSleepFadeout()
    }

    func setBlockSpeakerPlayback(_ enabled: Bool) {
        blockSpeakerPlaybackOverride = nil
        guard enabled, isSpeakerOutputCurrentlyBlocked else { return }
        if isPlaying || wantsToPlay {
            pauseForSpeakerGuard(triggerNotice: true)
        } else if currentTrack != nil {
            clearSystemNowPlayingForSpeakerGuard()
        }
    }

    private var isSystemVolumeEnabled: Bool {
        if let systemVolumeEnabledOverride { return systemVolumeEnabledOverride }
        guard systemIntegrationEnabled else { return false }
        return UserDefaults.standard.bool(forKey: PlayerPreferencesKeys.systemVolumeEnabled)
    }

    private var isBlockSpeakerPlaybackEnabled: Bool {
        if let blockSpeakerPlaybackOverride { return blockSpeakerPlaybackOverride }
        guard systemIntegrationEnabled else { return false }
        return UserDefaults.standard.bool(forKey: PlayerPreferencesKeys.blockSpeakerPlayback)
    }

    private var isSpeakerOutputCurrentlyBlocked: Bool {
        shouldBlockPlaybackForSpeakerGuard(outputs: audioOutputPortsProvider())
    }

    private func shouldBlockPlaybackForSpeakerGuard(outputs: [AVAudioSession.Port]) -> Bool {
        guard isBlockSpeakerPlaybackEnabled else { return false }
        return SpeakerPlaybackGuard.isBuiltInSpeakerOnly(outputs: outputs)
    }

    /// 清除锁屏/控制中心播放卡片并停用音频会话，防止禁用扬声器拦截时在锁屏残余空白占位卡片。
    private func clearSystemNowPlayingForSpeakerGuard() {
        speakerGuardNowPlayingClearCount &+= 1
        refreshRemoteCommandAvailability()
        if systemIntegrationEnabled {
            systemNowPlayingSession?.session.nowPlayingInfoCenter.nowPlayingInfo = nil
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            if !isPlaying {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    @discardableResult
    private func enforceSpeakerPlaybackGuardBeforePlay() -> Bool {
        guard isSpeakerOutputCurrentlyBlocked else {
            return false
        }
        pauseForSpeakerGuard(triggerNotice: true)
        return true
    }

    private func pauseForSpeakerGuard(triggerNotice: Bool) {
        let wasPlaying = isPlaying
        flushExternalOrFileTreePlayback(wasPlayingInterval: wasPlaying, willContinuePlaying: false)
        cancelPendingRecovery(.reset)
        player.pause()
        isPlaying = false
        wantsToPlay = false
        clearSystemNowPlayingForSpeakerGuard()
        if wasPlaying, let snap = makePersistenceSnapshot(isActuallyPlaying: true) {
            sendPersistenceEvent(.paused(snap))
        }
        if triggerNotice {
            speakerGuardNoticeMessage = NeiroLocalization.string("已禁用扬声器，请连接耳机")
            speakerGuardNoticeRevision &+= 1
        }
    }

    func handleAudioRouteDidChange(currentOutputPortTypes: [AVAudioSession.Port]) {
        guard shouldBlockPlaybackForSpeakerGuard(outputs: currentOutputPortTypes) else { return }
        if isPlaying || wantsToPlay {
            pauseForSpeakerGuard(triggerNotice: true)
        } else if currentTrack != nil {
            clearSystemNowPlayingForSpeakerGuard()
        }
    }

    func setLoopMode(_ mode: LoopMode) {
        loopMode = mode
        discardStandbyPreload()
    }

    /// 手动播放下一首；随机模式随机选曲，其余模式循环前进。
    func playNext() {
        guard !queue.isEmpty else { return }
        let next: Int
        if loopMode == .random {
            next = randomIndex(excluding: currentIndex)
        } else {
            next = (currentIndex + 1) % queue.count
        }
        loadAndPlay(at: next)
    }

    /// 播放超过起点三秒时回到起点，否则播放上一首；随机模式改为随机选曲。
    func playPrevious() {
        guard !queue.isEmpty else { return }
        let startThreshold = (abLoopActive ? abLoopSlice?.startSeconds : nil) ?? 0
        if position > startThreshold + 3 {
            seek(to: startThreshold)
            return
        }
        let prev: Int
        if loopMode == .random {
            prev = randomIndex(excluding: currentIndex)
        } else {
            prev = (currentIndex - 1 + queue.count) % queue.count
        }
        loadAndPlay(at: prev)
    }

    /// 跳转到队列中指定索引播放（队列页点击用）。
    func play(at index: Int) {
        guard queue.indices.contains(index) else { return }
        loadAndPlay(at: index)
    }

    /// 移除队列项；移除当前曲目时选择相邻有效项，空队列则停止播放。
    func removeFromQueue(at index: Int) {
        guard queue.indices.contains(index) else { return }
        discardStandbyPreload()
        queue.remove(at: index)
        if index == currentIndex {
            if queue.isEmpty {
                stop()
            } else {
                let next = min(index, queue.count - 1)
                loadAndPlay(at: next)
            }
        } else {
            if index < currentIndex {
                currentIndex -= 1
            }
            saveStandbySnapshot()
        }
    }
    /// 重排队列并保持当前曲目选中。
    func moveQueue(from source: IndexSet, to destination: Int) {
        discardStandbyPreload()
        let currentTrackId = currentTrack?.id
        queue.move(fromOffsets: source, toOffset: destination)
        if let id = currentTrackId, let newIndex = queue.firstIndex(where: { $0.id == id }) {
            currentIndex = newIndex
        }
        saveStandbySnapshot()
    }

    /// 停止播放但保留队列与当前曲目，之后可从头恢复并创建新 session。
    /// 保存断点必须早于位置归零，否则异步快照会丢失原进度。
    func stop() {
        discardStandbyPreload()
        cancelExternalMediaResolution()
        // 拆解停播前那一次定位：`cancelItemPreparation` 会同时清门禁并取消看门狗
        // （只清门禁会永久静默，只取消防守会留下持有旧 item 的迟到任务）。
        // 下面的归零定位随后会布防一套属于它自己的门禁与看门狗：那次定位是真实在途的，
        // 系统漏回调时仍由看门狗在超时后解除，因此这里不能提前撤销它。
        cancelItemPreparation()
        if itemEffectsState == .idle { audioEffects.markIdle() }
        pendingSeek = nil
        mediaResetPendingSeek = nil
        clearABLoopState()
        // stop 保留当前曲目，因此重置失败窗口，允许恢复后再次自动重建。
        cancelStallWatchdog()
        stallRebuildCount = 0
        cancelPendingRecovery(.reset)
        saveCurrentCheckpointIfAny()
        let wasPlaying = isPlaying
        flushExternalOrFileTreePlayback(wasPlayingInterval: wasPlaying, willContinuePlaying: false)
        // 在归零前捕获旧位置，结算停止前的末段时长。
        if let snap = makePersistenceSnapshot(isActuallyPlaying: wasPlaying) {
            sendPersistenceEvent(.stopped(snap))
        }
        player.pause()
        cancelSleepTimer()
        isPlaying = false
        wantsToPlay = false
        eligibilityFlushedTrackID = nil
        updatePositionTracking(0)
        // stop 保留 item 和 loader，可能继续预缓冲，因此继续保护缓存；资源释放时才解除保护。
        notifyPiPLyricPositionListeners(0)
        if itemEffectsState == .ready, player.currentItem?.status == .readyToPlay {
            // 归零定位必须有自己的修订号：`performTimelineSeek` 沿用 `seekRevision`，
            // 不递增的话上一次定位的同号 completion 会被当成这一次的，从而提前解除门禁。
            seekRevision &+= 1
            performTimelineSeek(to: .zero)
        } else {
            pendingSeek = 0
        }
        updateNowPlayingInfoProgress()
        persistenceNeedsRestartAfterStop = true
    }

    /// 完全停止播放并清空队列与当前曲目。
    /// 调用方已发送 `trackEnded` 时跳过冗余的 `stopped` 事件。
    func stopPlayback(sentTerminalPersistenceEvent: Bool = false) {
        discardStandbyPreload()
        cancelExternalMediaResolution()
        cancelItemPreparation()
        effectDiagnosticsTask?.cancel()
        effectDiagnosticsTask = nil
        audioEffects.retireAllAttachments()
        audioEffects.markIdle()
        itemEffectsState = .idle
        pendingSeek = nil
        artworkTask?.cancel()
        artworkTask = nil
        artworkGeneration &+= 1
        // 停止后没有当前曲目，花色必须一起清空；播放器与展开歌词页的进度条都还在读它。
        playedPalette = .empty
        mediaResetPendingSeek = nil
        clearABLoopState()
        // 完全停止后无曲目可恢复，因此取消自动重建；新曲加载会重置该策略。
        cancelStallWatchdog()
        stallRebuildCount = 0
        cancelPendingRecovery(.cancel)
        saveCurrentCheckpointIfAny()
        let wasPlaying = self.isPlaying
        activeDirectVideoSession = nil
        flushExternalOrFileTreePlayback(wasPlayingInterval: wasPlaying, willContinuePlaying: false)
        // 清空当前曲目之前先捕获旧轨道状态。
        if !sentTerminalPersistenceEvent, let snap = makePersistenceSnapshot(isActuallyPlaying: wasPlaying) {
            sendPersistenceEvent(.stopped(snap))
        }
        player.pause()
        cancelSleepTimer()
        isPlaying = false
        wantsToPlay = false
        queue = []
        migrateAudioCacheProtection(to: nil)
        currentTrack = nil
        eligibilityFlushedTrackID = nil
        NotificationCenter.default.post(name: Self.currentTrackChangedNotification, object: nil)
        currentIndex = 0
        duration = 0
        audioResourceLoader?.cancel()
        audioResourceLoader = nil
        cancelDurationProbeAndAuthoritativeState()
        observedPlayerItem = nil
        player.removeAllItems()
        preparedExternalAudio = nil
        updateNowPlayingInfo()
        refreshRemoteCommandAvailability()
        persistenceNeedsRestartAfterStop = true
    }

    // MARK: - 睡眠定时器

    /// 到期停止，或在到期后等待当时的曲目自然结束。
    func setSleepTimer(minutes: Int, finishCurrentTrack: Bool = false) {
        guard (1...1440).contains(minutes) else { return }
        sleepTimerState = .countdown(
            deadline: sleepNow().addingTimeInterval(TimeInterval(minutes) * 60),
            finishCurrentTrack: finishCurrentTrack)
        scheduleSleepDeadline()
        updateSleepFadeout()
    }

    /// 新指定时刻距今不足 30 秒时顺延一天，允许夏令时切换的 25 小时日。
    func setSleepTimer(date: Date, finishCurrentTrack: Bool = false) {
        guard date.timeIntervalSinceReferenceDate.isFinite else { return }
        let now = sleepNow()
        var target = date
        if target <= now.addingTimeInterval(30) {
            guard let nextDay = Calendar.current.date(byAdding: .day, value: 1, to: target) else { return }
            target = nextDay
        }
        guard target > now, target <= now.addingTimeInterval(25 * 3600 + 60) else { return }
        sleepTimerState = .countdown(deadline: target, finishCurrentTrack: finishCurrentTrack)
        scheduleSleepDeadline()
        updateSleepFadeout()
    }

    /// 在当前曲目结束后停止播放。
    func setStopAfterCurrentTrack() {
        guard let track = currentTrack else { return }
        sleepTimerState = .waitingForTrackEnd(trackID: track.id, deadlineElapsed: false)
        unqueueStandbyFromAVQueuePlayer()
        scheduleSleepDeadline()
        updateSleepFadeout()
        clearABLoopState()
    }

    /// 编辑停止方式时保留原截止时间，不重新开始倒计时。
    func setSleepTimerFinishCurrentTrack(_ finish: Bool) {
        switch sleepTimerState {
        case .inactive:
            return
        case .countdown(let deadline, _):
            sleepTimerState = .countdown(deadline: deadline, finishCurrentTrack: finish)
            checkSleepDeadline()
            scheduleSleepDeadline()
        case .waitingForTrackEnd(_, let elapsed):
            guard !finish else { return }
            if elapsed { pauseForSleepTimerExpiry() } else { cancelSleepTimer() }
        }
    }

    /// 取消所有睡眠定时器模式。
    func cancelSleepTimer() {
        sleepTimerState = .inactive
        sleepDeadlineTimer?.invalidate()
        sleepDeadlineTimer = nil
        updateSleepFadeout()
    }

    private static let sleepTimerFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    /// 界面文案：按应用内语言解析，`String` 通道不会查语言表。
    var sleepTimerDescription: String {
        switch sleepTimerState {
        case .inactive:
            return NeiroLocalization.string("未设置")
        case .countdown(let deadline, let finish):
            let suffix = NeiroLocalization.string(finish ? "到时后播完当前曲目" : "停止")
            return "\(Self.sleepTimerFormatter.string(from: deadline)) \(suffix)"
        case .waitingForTrackEnd(_, let elapsed):
            return NeiroLocalization.string(
                elapsed ? "已到时，播完当前曲目后停止" : "当前曲目结束后停止")
        }
    }

    private func scheduleSleepDeadline() {
        sleepDeadlineTimer?.invalidate()
        sleepDeadlineTimer = nil
        guard let deadline = sleepDeadline else { return }
        let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.checkSleepDeadline()
                self.scheduleSleepDeadline()
            }
        }
        timer.tolerance = 0.2
        sleepDeadlineTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    enum SleepDeadlineContext: Equatable {
        case playback
        case naturalTrackEnd
        case trackEndAlreadyRecorded
    }

    /// 进度、曲末和恢复入口补查，覆盖后台挂起后延迟送达的计时回调。
    @discardableResult
    func checkSleepDeadline(context: SleepDeadlineContext = .playback) -> Bool {
        var updated = sleepTimerState
        let action = updated.expire(at: sleepNow(), currentTrackID: currentTrack?.id)
        if updated != sleepTimerState { sleepTimerState = updated }
        switch action {
        case .none:
            updateSleepFadeout()
            return false
        case .waitForTrackEnd:
            unqueueStandbyFromAVQueuePlayer()
            updateSleepFadeout()
            scheduleSleepDeadline()
            clearABLoopState()
            return false
        case .stop:
            if context == .naturalTrackEnd, let snapshot = makePersistenceSnapshot(isActuallyPlaying: true) {
                flushExternalOrFileTreePlayback(wasPlayingInterval: true, willContinuePlaying: false, completed: true)
                sendPersistenceEvent(.trackEnded(snapshot))
                completedTrackRevision &+= 1
            }
            guard context == .playback else {
                stopPlayback(sentTerminalPersistenceEvent: context != .playback)
                return true
            }
            pauseForSleepTimerExpiry()
            return true
        }
    }

    /// 睡眠定时到点：结算当前收听并暂停，保留队列、曲目、位置与断点（不共用会清空状态的 `stopPlayback()`）。
    /// 发送 `.stopped` 关闭本次会话并置位 `persistenceNeedsRestartAfterStop`，确保下次恢复时
    /// 通过 `PersistenceResumeAction.resolve`（位于 `resumePlayback(fromInterruption:)`）重新发送 `.started`。
    private func pauseForSleepTimerExpiry() {
        flushExternalOrFileTreePlayback(wasPlayingInterval: isPlaying, willContinuePlaying: false)
        saveCurrentCheckpointIfAny()
        let wasPlaying = isPlaying
        player.pause()
        isPlaying = false
        wantsToPlay = false
        cancelSleepTimer()
        updateNowPlayingInfoProgress()
        if let snapshot = makePersistenceSnapshot(isActuallyPlaying: wasPlaying) {
            sendPersistenceEvent(.stopped(snapshot))
        }
        persistenceNeedsRestartAfterStop = true
    }

    /// 统一计算输出缩放：系统音量模式下基准取 1.0，由软件层单独承载睡眠淡出而不改系统音量键。
    private func effectiveOutputGainVolume() -> Float {
        let fadeOutEnabled = UserDefaults.standard.object(forKey: PlayerPreferencesKeys.sleepFadeOutEnabled) as? Bool ?? true
        let gain = fadeOutEnabled ? sleepTimerState.fadeGain(at: sleepNow()) : 1.0
        let baseVolume: Float = isSystemVolumeEnabled ? 1.0 : volume
        return baseVolume * Float(gain)
    }

    /// 睡眠定时器最后 60 秒人耳对数柔和淡出计算；若关闭渐弱开关则保持当前音量。
    func updateSleepFadeout() {
        let target = effectiveOutputGainVolume()
        if abs(player.volume - target) > 0.001 {
            player.volume = target
        }
    }

    // MARK: - 本地断点辅助

    /// 构造当前轨道的断点快照；缺少作品 ID、轨道 hash 或来源不支持续播时返回 nil。
    /// 外部音源只参与当前会话播放，不读写本地断点。
    private func makeCheckpointSnapshot() -> PlaybackCheckpointSnapshot? {
        guard let track = currentTrack,
              !track.mediaRoute.isExternal,
              let workID = track.workId,
              let hash = track.hash, !hash.isEmpty else { return nil }
        return PlaybackCheckpointSnapshot(
            workID: workID,
            trackHash: hash,
            trackTitle: track.title,
            position: position,
            duration: duration,
            queueIndex: currentIndex,
            revision: checkpointRevision,
            capturedAt: Date()
        )
    }

    /// 在切轨、暂停、seek、停止或场景失活时保存断点；曲末已清除的断点不会重新写入。
    /// 注入协调器后仅由其写入，避免独立 revision 序列竞争同一存储。
    func saveCurrentCheckpointIfAny() {
        guard persistenceCoordinator == nil else { return }
        guard !didClearNearEnd else { return }
        checkpointRevision += 1
        guard let snapshot = makeCheckpointSnapshot() else { return }
        let store = checkpointStore
        Task { [weak self] in
            guard self != nil else { return }
            await store?.forceSave(snapshot: snapshot)
        }
    }

    /// 场景 inactive/background 时由 RootView 调用，强制保存。
    func forceCheckpoint() {
        saveCurrentCheckpointIfAny()
        saveStandbySnapshot()
    }

    /// 每 5 秒检查一次断点，仅在位置变化至少 3 秒时写入；有协调器时由其统一保存。
    private func maybePeriodicCheckpoint() {
        guard persistenceCoordinator == nil else { return }
        guard isPlaying else { return }
        let now = Date()
        guard now.timeIntervalSince(lastCheckpointTime) >= 5 else { return }
        guard abs(position - lastCheckpointPosition) >= 3 else { return }
        lastCheckpointTime = now
        lastCheckpointPosition = position
        checkpointRevision += 1
        guard let snapshot = makeCheckpointSnapshot() else { return }
        let store = checkpointStore
        Task { [weak self] in
            guard self != nil else { return }
            await store?.periodicSave(snapshot: snapshot)
        }
    }

    /// 距结尾不足 10 秒时清除断点；revision tombstone 会阻止迟到写入使其复活。
    /// 注入协调器后由曲末事件统一清除。
    private func maybeClearNearEndCheckpoint() {
        guard persistenceCoordinator == nil else { return }
        guard !didClearNearEnd else { return }
        guard duration > 0, duration - position < 10, duration - position >= 0 else { return }
        guard let track = currentTrack,
              !track.mediaRoute.isExternal,
              let workID = track.workId,
              let hash = track.hash, !hash.isEmpty else { return }
        didClearNearEnd = true
        checkpointRevision += 1
        let revision = checkpointRevision
        let store = checkpointStore
        Task { [weak self] in
            guard self != nil else { return }
            await store?.clearIfCompleted(workID: workID, trackHash: hash, revision: revision)
        }
    }

    // MARK: - 播放持久化事件

    private func resolvedSelfHostedServerID(for track: AudioTrack) -> UUID? {
        guard track.mediaRoute.isSelfHosted else { return nil }
        if let explicitID = track.selfHostedServerID {
            return explicitID
        }
        if let matched = track.streamUrl.flatMap(URL.init(string:)).flatMap({
            SelfHostedServerStore.shared.routeOverride(forURL: $0)?.serverID
        }) {
            return matched
        }
        if let matchedArt = track.artworkUrl.flatMap(URL.init(string:)).flatMap({
            SelfHostedServerStore.shared.routeOverride(forURL: $0)?.serverID
        }) {
            return matchedArt
        }
        if let cat = track.subtitleContext?.catalogueID,
           cat.hasPrefix("selfhosted_"),
           let uuid = UUID(uuidString: String(cat.dropFirst("selfhosted_".count))) {
            return uuid
        }
        return SelfHostedServerStore.shared.activeServer?.id
    }

    private func resolvedSelfHostedDirectoryIdentity(for track: AudioTrack) -> (serverID: UUID, rawWorkKey: String, identityKey: String, groupWorkID: Int)? {
        guard track.mediaRoute.isSelfHosted else { return nil }
        guard let serverID = resolvedSelfHostedServerID(for: track) else { return nil }
        let scope: ExternalLibraryScope = .selfHosted(serverID)
        let rawWorkKey = track.selfHostedDirectoryKey
            ?? track.workId.flatMap { $0 > 0 ? String($0) : nil }
            ?? track.album.flatMap {
                let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            ?? "root"
        let rawTrackKey = track.sourceTrackRef?.rawTrackKey ?? track.hash ?? track.streamUrl ?? track.id
        let identityKey = ExternalPersonalLibraryStore.shared.trackIdentityKey(
            scope: scope,
            providerID: "selfhosted",
            instanceID: scope.scopeKey,
            rawWorkKey: rawWorkKey,
            rawTrackKey: rawTrackKey
        )
        let groupKey = "\(scope.scopeKey)|dirgroup|\(rawWorkKey)"
        let groupWorkID = LocalExternalWebWorkRecord.virtualWorkID(for: groupKey)
        return (serverID, rawWorkKey, identityKey, groupWorkID)
    }

    /// 在事件发生时构造不可变快照；单调时间用于计算播放时长，日历时间仅用于统计日期。
    /// Flush 事件传入事件前的播放状态，以便结算末段时长。
    private func makePersistenceSnapshot(
        isActuallyPlaying: Bool,
        for explicitTrack: AudioTrack? = nil,
        generationOverride: Int? = nil,
        positionOverride: Double? = nil,
        durationOverride: Double? = nil,
        queueIndexOverride: Int? = nil,
        queueCountOverride: Int? = nil
    ) -> PlaybackPlayerSnapshot? {
        guard let track = explicitTrack ?? currentTrack else { return nil }
        let effectiveGeneration = generationOverride ?? persistenceGeneration
        let effectivePosition = positionOverride ?? position
        let effectiveDuration = durationOverride ?? duration
        let effectiveQueueIndex = queueIndexOverride ?? currentIndex
        let effectiveQueueCount = queueCountOverride ?? queue.count
        let trimmedArtist = track.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let selfHostedCircleFallback: String = {
            if !trimmedArtist.isEmpty { return trimmedArtist }
            guard track.mediaRoute.isSelfHosted, track.supportsResumeHistoryPersistence else { return "" }
            let joinedVAs = (track.voiceActors ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " / ")
            return joinedVAs
        }()
        if track.supportsResumeHistoryPersistence, let workID = track.workId {
            return PlaybackPlayerSnapshot(
                generation: effectiveGeneration,
                workID: workID,
                trackID: track.id,
                trackHash: track.hash,
                trackTitle: track.title,
                workTitle: track.album ?? "",
                circleName: selfHostedCircleFallback,
                sourceID: track.sourceId ?? "",
                artworkURL: track.artworkUrl ?? "",
                isActuallyPlaying: isActuallyPlaying,
                position: effectivePosition,
                duration: effectiveDuration,
                monotonicUptimeMs: Self.continuousUptimeMs(),
                wallDate: Date(),
                queueIndex: effectiveQueueIndex,
                queueCount: effectiveQueueCount,
                speed: speed,
                persistsSession: track.mediaRoute.persistsListeningHistory,
                persistsHistory: true
            )
        }
        if track.mediaRoute.isSelfHosted,
           track.mediaRoute.persistsListeningHistory,
           let dirIdentity = resolvedSelfHostedDirectoryIdentity(for: track) {
            // 自建目录单曲与无正式番号条目按所属目录共享虚拟作品 ID 写入收听会话，音轨级身份仍以 `trackHash` 区分。
            return PlaybackPlayerSnapshot(
                generation: effectiveGeneration,
                workID: dirIdentity.groupWorkID,
                trackID: track.id,
                trackHash: dirIdentity.identityKey,
                trackTitle: track.title,
                workTitle: track.album.flatMap {
                    let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    return t.isEmpty ? nil : t
                } ?? track.title,
                circleName: trimmedArtist,
                sourceID: "",
                artworkURL: track.artworkUrl ?? "",
                isActuallyPlaying: isActuallyPlaying,
                position: effectivePosition,
                duration: effectiveDuration,
                monotonicUptimeMs: Self.continuousUptimeMs(),
                wallDate: Date(),
                queueIndex: effectiveQueueIndex,
                queueCount: effectiveQueueCount,
                speed: speed,
                persistsSession: true,
                persistsHistory: false
            )
        }
        return nil
    }

    // MARK: - 直接视频播放收听统计同步

    @MainActor
    func beginDirectVideoPersistence(for track: AudioTrack, position: Double, duration: Double) {
        let handedOffFromSameAudioTrack = (currentTrack?.id == track.id)
        if currentTrack != nil {
            // 直接视频接管并结束时会使协调器回到 idle，后续恢复已暂停音频需重建 session。
            persistenceNeedsRestartAfterStop = true
        }
        persistenceGeneration += 1
        let gen = persistenceGeneration
        activeDirectVideoSession = (generation: gen, track: track, position: position, duration: duration, isPlaying: true)
        flushExternalOrFileTreePlayback(
            for: track,
            wasPlayingInterval: false,
            willContinuePlaying: true,
            startedNow: true,
            positionOverride: position,
            durationOverride: duration
        )
        if let prepSnap = makePersistenceSnapshot(
            isActuallyPlaying: false,
            for: track,
            generationOverride: gen,
            positionOverride: position,
            durationOverride: duration,
            queueIndexOverride: 0,
            queueCountOverride: 1
        ) {
            sendPersistenceEvent(.prepared(prepSnap), for: track)
        }
        if let startSnap = makePersistenceSnapshot(
            isActuallyPlaying: true,
            for: track,
            generationOverride: gen,
            positionOverride: position,
            durationOverride: duration,
            queueIndexOverride: 0,
            queueCountOverride: 1
        ) {
            sendPersistenceEvent(.started(startSnap), for: track)
            if handedOffFromSameAudioTrack {
                // 只听音频转回视频若复用同一会话，需推进基准跳过缓冲空档。
                sendPersistenceEvent(.seekCommitted(startSnap), for: track)
            }
        }
    }

    @MainActor
    func resumeDirectVideoPersistence(for track: AudioTrack, position: Double, duration: Double) {
        guard var session = activeDirectVideoSession, session.track.id == track.id else { return }
        session.position = position
        session.duration = duration
        session.isPlaying = true
        activeDirectVideoSession = session
        flushExternalOrFileTreePlayback(
            for: track,
            wasPlayingInterval: false,
            willContinuePlaying: true,
            startedNow: true,
            positionOverride: position,
            durationOverride: duration
        )
        if let snap = makePersistenceSnapshot(
            isActuallyPlaying: false,
            for: track,
            generationOverride: session.generation,
            positionOverride: position,
            durationOverride: duration,
            queueIndexOverride: 0,
            queueCountOverride: 1
        ) {
            sendPersistenceEvent(.seekCommitted(snap), for: track)
        }
    }

    @MainActor
    func tickDirectVideoPersistence(for track: AudioTrack, position: Double, duration: Double) {
        guard var session = activeDirectVideoSession, session.track.id == track.id else { return }
        session.position = position
        session.duration = duration
        session.isPlaying = true
        activeDirectVideoSession = session
        flushExternalOrFileTreePlayback(
            for: track,
            wasPlayingInterval: true,
            willContinuePlaying: true,
            positionOverride: position,
            durationOverride: duration
        )
        if let snap = makePersistenceSnapshot(
            isActuallyPlaying: true,
            for: track,
            generationOverride: session.generation,
            positionOverride: position,
            durationOverride: duration,
            queueIndexOverride: 0,
            queueCountOverride: 1
        ) {
            sendPersistenceEvent(.tick(snap), for: track)
        }
    }

    @MainActor
    func pauseDirectVideoPersistence(for track: AudioTrack, wasPlaying: Bool, position: Double, duration: Double) {
        guard var session = activeDirectVideoSession, session.track.id == track.id else { return }
        session.position = position
        session.duration = duration
        session.isPlaying = false
        activeDirectVideoSession = session
        flushExternalOrFileTreePlayback(
            for: track,
            wasPlayingInterval: wasPlaying,
            willContinuePlaying: false,
            positionOverride: position,
            durationOverride: duration
        )
        if let snap = makePersistenceSnapshot(
            isActuallyPlaying: wasPlaying,
            for: track,
            generationOverride: session.generation,
            positionOverride: position,
            durationOverride: duration,
            queueIndexOverride: 0,
            queueCountOverride: 1
        ) {
            sendPersistenceEvent(.paused(snap), for: track)
        }
    }

    @MainActor
    func endDirectVideoPersistence(for track: AudioTrack, wasPlaying: Bool, completed: Bool, position: Double, duration: Double) {
        guard let session = activeDirectVideoSession, session.track.id == track.id else { return }
        activeDirectVideoSession = nil
        if currentTrack != nil {
            persistenceNeedsRestartAfterStop = true
        }
        flushExternalOrFileTreePlayback(
            for: track,
            wasPlayingInterval: wasPlaying,
            willContinuePlaying: false,
            completed: completed,
            resetTrackedTrack: true,
            positionOverride: position,
            durationOverride: duration
        )
        if let snap = makePersistenceSnapshot(
            isActuallyPlaying: wasPlaying,
            for: track,
            generationOverride: session.generation,
            positionOverride: position,
            durationOverride: duration,
            queueIndexOverride: 0,
            queueCountOverride: 1
        ) {
            sendPersistenceEvent(completed ? .trackEnded(snap) : .stopped(snap), for: track)
        }
    }

    @MainActor
    private func handleDirectVideoSystemEvent(
        continuesPlaying: Bool,
        buildEvent: (PlaybackPlayerSnapshot) -> PlaybackCoordinatorEvent
    ) -> Bool {
        guard var session = activeDirectVideoSession else { return false }
        let wasPlaying = session.isPlaying
        if !continuesPlaying {
            session.isPlaying = false
            activeDirectVideoSession = session
        }
        flushExternalOrFileTreePlayback(
            for: session.track,
            wasPlayingInterval: wasPlaying,
            willContinuePlaying: continuesPlaying,
            positionOverride: session.position,
            durationOverride: session.duration
        )
        if let snap = makePersistenceSnapshot(
            isActuallyPlaying: wasPlaying,
            for: session.track,
            generationOverride: session.generation,
            positionOverride: session.position,
            durationOverride: session.duration,
            queueIndexOverride: 0,
            queueCountOverride: 1
        ) {
            sendPersistenceEvent(buildEvent(snap), for: session.track)
        }
        return true
    }

    var hasBoundMountedStorageScope: Bool { didBindMountedStorageScope }
    var hasActiveDirectVideoSession: Bool { activeDirectVideoSession != nil }
    var mountedStorageScopeToken: String { Self.normalizedScopeToken(mountedStorageScopeKey) }
    var mountedOfficialAccountKeyForPersistence: String? { mountedOfficialAccountKey }

    static func normalizedScopeToken(_ scopeKey: String?) -> String {
        if let scopeKey, !scopeKey.isEmpty {
            return scopeKey
        }
        return AccountStorageScope.guestFolderName
    }

    func updateMountedStorageScope(
        _ scopeKey: String?,
        officialAccountKey: String?,
        persistenceStore: PlaybackPersistenceStore? = nil,
        checkpointStore: PlaybackCheckpointStore? = nil,
        keepsSwitchSuspensionUntilSeed: Bool = false
    ) {
        didBindMountedStorageScope = true
        mountedStorageScopeKey = scopeKey
        mountedOfficialAccountKey = officialAccountKey
        if let persistenceStore {
            mountedPersistenceStore = persistenceStore
        }
        if let checkpointStore {
            mountedCheckpointStore = checkpointStore
        }
        if !keepsSwitchSuspensionUntilSeed {
            isSuspendingPersistenceForScopeSwitch = false
            replaySuspendedScopeSwitchEventsIfNeeded()
        }
    }

    func resumePersistenceAfterScopeSwitchIfNeeded() {
        isSuspendingPersistenceForScopeSwitch = false
        replaySuspendedScopeSwitchEventsIfNeeded()
    }

    @discardableResult
    func advancePersistenceGenerationForStorageSwitch() -> Int {
        persistenceGeneration += 1
        if var directSession = activeDirectVideoSession, directSession.generation < persistenceGeneration {
            directSession.generation = persistenceGeneration
            activeDirectVideoSession = directSession
        }
        return persistenceGeneration
    }

    func alignPersistenceGeneration(atLeast minimumGeneration: Int) {
        if persistenceGeneration < minimumGeneration {
            persistenceGeneration = minimumGeneration
        }
        if var directSession = activeDirectVideoSession, directSession.generation < persistenceGeneration {
            directSession.generation = persistenceGeneration
            activeDirectVideoSession = directSession
        }
    }

    /// 备份覆盖/合并恢复完成后同步主协调器与后台作用域的会话修订号和活跃代次，防止后续打点被视作陈旧事件丢弃。
    func resyncPersistenceAfterBackupRestore(maxSessionRevision: Int, didOverwrite: Bool) async {
        await waitForPendingPersistence()
        if didOverwrite {
            pendingScopeSwitchHandoff = nil
            suspendedScopeSwitchEvents.removeAll()
            let syncGeneration = advancePersistenceGenerationForStorageSwitch()
            if let coordinator = persistenceCoordinator {
                let actualGeneration = await coordinator.resetForAccountSwitch(
                    initialSessionRevision: maxSessionRevision,
                    minimumGeneration: syncGeneration
                )
                alignPersistenceGeneration(atLeast: actualGeneration)
            }
            for entry in auxiliaryPersistenceEntries.values {
                await entry.pendingTask?.value
                let auxMaxRev = await entry.store.maxKnownSessionRevision()
                let auxGen = await entry.coordinator.resetForAccountSwitch(
                    initialSessionRevision: auxMaxRev,
                    minimumGeneration: persistenceGeneration
                )
                alignPersistenceGeneration(atLeast: auxGen)
            }
            seedPersistenceFromCurrentState()
            if systemIntegrationEnabled && currentTrack == nil && activeDirectVideoSession == nil {
                standbyQueueNeedsHydration = false
                restoreStandbyTrackIfNeeded()
            }
        } else {
            if let coordinator = persistenceCoordinator {
                await coordinator.syncInitialSessionRevision(maxSessionRevision)
            }
            for entry in auxiliaryPersistenceEntries.values {
                await entry.pendingTask?.value
                let auxMaxRev = await entry.store.maxKnownSessionRevision()
                await entry.coordinator.syncInitialSessionRevision(auxMaxRev)
            }
        }
    }

    private func replaySuspendedScopeSwitchEventsIfNeeded() {
        guard !isSuspendingPersistenceForScopeSwitch, !suspendedScopeSwitchEvents.isEmpty else { return }
        let pending = suspendedScopeSwitchEvents
        suspendedScopeSwitchEvents.removeAll()
        let floorGen = persistenceGeneration
        for item in pending {
            let aligned = item.event.snapshot.generation < floorGen
                ? item.event.withGeneration(floorGen)
                : item.event
            sendPersistenceEvent(aligned, for: item.track)
        }
    }

    func hasOpenAuxiliaryPersistenceScope(_ scopeKey: String?) -> Bool {
        auxiliaryPersistenceEntries[Self.normalizedScopeToken(scopeKey)] != nil
    }

    func releaseAuxiliaryPersistenceScope(_ scopeKey: String?, refreshTotals: Bool = true) async {
        let token = Self.normalizedScopeToken(scopeKey)
        guard let entry = auxiliaryPersistenceEntries.removeValue(forKey: token) else { return }
        await entry.pendingTask?.value
        if refreshTotals, let serverID = entry.selfHostedServerID {
            let seconds = await entry.store.totalListeningSeconds()
            SelfHostedServerStore.shared.updateListeningSeconds(seconds, forServerID: serverID)
        }
        await entry.store.switchContainer(nil, failureReason: nil)
        await entry.checkpointStore.switchContainer(nil)
    }

    func releaseAllAuxiliaryPersistenceScopes(refreshTotals: Bool = true) async {
        for key in Array(auxiliaryPersistenceEntries.keys) {
            await releaseAuxiliaryPersistenceScope(key, refreshTotals: refreshTotals)
        }
    }

    private func resolvedPersistenceOriginScope(for track: AudioTrack?) -> (rawKey: String?, serverID: UUID?)? {
        guard didBindMountedStorageScope else {
            return (mountedStorageScopeKey, nil)
        }
        guard let track else {
            return (mountedStorageScopeKey, nil)
        }
        if track.mediaRoute.isExternal || track.mediaRoute.isLocal {
            return (mountedStorageScopeKey, nil)
        }
        if track.mediaRoute.isSelfHosted {
            guard let serverID = resolvedSelfHostedServerID(for: track),
                  let server = SelfHostedServerStore.shared.server(forID: serverID) else {
                return nil
            }
            return (server.storageAccountKey, serverID)
        }
        return (mountedOfficialAccountKey, nil)
    }

    private func obtainAuxiliaryPersistenceEntry(
        rawAccountKey: String?,
        selfHostedServerID: UUID?,
        excludingSessionIDs: Set<String> = []
    ) -> AuxiliaryPersistenceEntry? {
        let token = Self.normalizedScopeToken(rawAccountKey)
        if let existing = auxiliaryPersistenceEntries[token] {
            return existing
        }
        guard let storeURL = scopeStoreURLProvider(rawAccountKey) else { return nil }
        let bootstrap = PlaybackContainerBootstrap.make(url: storeURL)
        let store = PlaybackPersistenceStore(container: bootstrap.container)
        let failureDiagnostic = bootstrap.failureDiagnostic
        let cpStore = PlaybackCheckpointStore(container: bootstrap.container, writer: store)
        let allocator = persistenceRevisionAllocator ?? PersistentRevisionAllocator(suiteName: "neiro.p4b0.revision")
        let coordinator = PlaybackPersistenceCoordinator(
            store: store,
            checkpointStore: cpStore,
            revisionAllocator: allocator,
            initialSessionRevision: 0
        )
        let entry = AuxiliaryPersistenceEntry(
            scopeToken: token,
            rawAccountKey: rawAccountKey,
            selfHostedServerID: selfHostedServerID,
            store: store,
            checkpointStore: cpStore,
            coordinator: coordinator
        )
        let protectedSessionIDs = excludingSessionIDs
        entry.pendingTask = Task {
            await store.reportContainerFailure(failureDiagnostic)
            let maxRev = await store.maxKnownSessionRevision()
            await coordinator.syncInitialSessionRevision(maxRev)
            _ = await coordinator.recoverActiveSessions(now: Date(), excludingSessionIDs: protectedSessionIDs)
        }
        auxiliaryPersistenceEntries[token] = entry
        return entry
    }

    private func enqueueImportActiveSessionHandoff(
        _ handoff: PlaybackPersistenceCoordinator.ActiveSessionHandoff,
        generation: Int,
        for explicitTrack: AudioTrack,
        excludingSessionIDs: Set<String>
    ) -> Bool {
        if didBindMountedStorageScope, let resolvedScope = resolvedPersistenceOriginScope(for: explicitTrack) {
            let targetToken = Self.normalizedScopeToken(resolvedScope.rawKey)
            let mountedToken = Self.normalizedScopeToken(mountedStorageScopeKey)
            if targetToken != mountedToken {
                guard let entry = obtainAuxiliaryPersistenceEntry(
                    rawAccountKey: resolvedScope.rawKey,
                    selfHostedServerID: resolvedScope.serverID,
                    excludingSessionIDs: excludingSessionIDs
                ) else { return false }
                let prev = entry.pendingTask
                let task = Task { [weak entry] in
                    if let prev { _ = await prev.value }
                    guard let entry else { return }
                    await entry.coordinator.importActiveSessionHandoff(handoff, minimumGeneration: generation)
                }
                entry.pendingTask = task
                return true
            }
        } else if didBindMountedStorageScope, explicitTrack.mediaRoute.isSelfHosted {
            return false
        }

        guard let coordinator = persistenceCoordinator else { return false }
        let prev = pendingPersistenceTask
        let task = Task {
            if let prev { _ = await prev.value }
            await coordinator.importActiveSessionHandoff(handoff, minimumGeneration: generation)
        }
        pendingPersistenceTask = task
        return true
    }

    private func shouldRefreshSelfHostedTotalSeconds(for event: PlaybackCoordinatorEvent) -> Bool {
        switch event {
        case .tick, .paused, .stopped, .trackWillChange, .trackEnded, .background, .interruption, .routeChange:
            return true
        case .prepared, .started, .seekCommitted:
            return false
        }
    }

    /// 按提交顺序串行发送事件，并按音轨所属来源自动路由至对应的持久化协调器，
    /// 确保跨站浏览期间收听记录与完播标记仍准确落盘到作品原属网站的数据空间。
    private func sendPersistenceEvent(_ event: PlaybackCoordinatorEvent, for explicitTrack: AudioTrack? = nil) {
        if isSuspendingPersistenceForScopeSwitch {
            suspendedScopeSwitchEvents.append((event: event, track: explicitTrack ?? currentTrack))
            return
        }
        let targetTrack = explicitTrack ?? currentTrack
        if didBindMountedStorageScope, let resolvedScope = resolvedPersistenceOriginScope(for: targetTrack) {
            let targetToken = Self.normalizedScopeToken(resolvedScope.rawKey)
            let mountedToken = Self.normalizedScopeToken(mountedStorageScopeKey)
            if targetToken != mountedToken {
                guard let entry = obtainAuxiliaryPersistenceEntry(
                    rawAccountKey: resolvedScope.rawKey,
                    selfHostedServerID: resolvedScope.serverID
                ) else { return }
#if DEBUG
                persistenceEventObserver?(event)
#endif
                let refreshTotals = resolvedScope.serverID != nil && shouldRefreshSelfHostedTotalSeconds(for: event)
                let prev = entry.pendingTask
                let task = Task { [weak self, weak entry] in
                    if let prev { _ = await prev.value }
                    guard let entry else { return }
                    let outcome = await entry.coordinator.apply(event)
                    if refreshTotals, let serverID = entry.selfHostedServerID {
                        let seconds = await entry.store.totalListeningSeconds()
                        SelfHostedServerStore.shared.updateListeningSeconds(seconds, forServerID: serverID)
                    }
                    guard !outcome.dropped, !outcome.isAllStoresSuccessful else { return }
                    self?.lastPersistenceFailure = outcome
                    self?.persistenceFailureCount &+= 1
                }
                entry.pendingTask = task
                return
            }
        } else if didBindMountedStorageScope, targetTrack?.mediaRoute.isSelfHosted == true {
            return
        }

        guard let coordinator = persistenceCoordinator else { return }
#if DEBUG
        persistenceEventObserver?(event)
#endif
        let prev = pendingPersistenceTask
        let task = Task { [weak self] in
            if let prev { _ = await prev.value }
            let outcome = await coordinator.apply(event)
            guard !outcome.dropped, !outcome.isAllStoresSuccessful else { return }
            self?.lastPersistenceFailure = outcome
            self?.persistenceFailureCount &+= 1
        }
        pendingPersistenceTask = task
    }

    /// 等待已提交的持久化事件，供应用生命周期收尾与集成验证使用。
    func waitForPendingPersistence() async {
        await pendingPersistenceTask?.value
        for entry in auxiliaryPersistenceEntries.values {
            await entry.pendingTask?.value
        }
    }

    /// 查询指定隔离作用域中指定作品的「已听完」音轨集合（用于跨站回看作品详情）。
    func fetchListenedTrackHashes(workID: Int, forScopeKey scopeKey: String?) async -> Set<String> {
        let token = Self.normalizedScopeToken(scopeKey)
        if didBindMountedStorageScope, token == mountedStorageScopeToken {
            await pendingPersistenceTask?.value
            if let mountedPersistenceStore {
                return await mountedPersistenceStore.fetchListenedTrackHashes(workID: workID)
            }
            return []
        }
        if let entry = auxiliaryPersistenceEntries[token] {
            await entry.pendingTask?.value
            return await entry.store.fetchListenedTrackHashes(workID: workID)
        }
        guard let url = scopeStoreURLProvider(scopeKey) else { return [] }
        let bootstrap = PlaybackContainerBootstrap.make(url: url)
        let store = PlaybackPersistenceStore(container: bootstrap.container)
        let result = await store.fetchListenedTrackHashes(workID: workID)
        await store.switchContainer(nil, failureReason: nil)
        return result
    }

    /// 查询指定隔离作用域中指定作品的最新断点（用于跨站回看作品详情的续播提示）。
    func fetchLatestCheckpoint(workID: Int, forScopeKey scopeKey: String?) async -> PlaybackCheckpointRecord? {
        let token = Self.normalizedScopeToken(scopeKey)
        if didBindMountedStorageScope, token == mountedStorageScopeToken {
            await pendingPersistenceTask?.value
            let targetCP = mountedCheckpointStore ?? checkpointStore
            return await targetCP?.fetchLatest(workID: workID)
        }
        if let entry = auxiliaryPersistenceEntries[token] {
            await entry.pendingTask?.value
            return await entry.checkpointStore.fetchLatest(workID: workID)
        }
        guard let url = scopeStoreURLProvider(scopeKey) else { return nil }
        let bootstrap = PlaybackContainerBootstrap.make(url: url)
        let store = PlaybackPersistenceStore(container: bootstrap.container)
        let cpStore = PlaybackCheckpointStore(container: bootstrap.container, writer: store)
        let result = await cpStore.fetchLatest(workID: workID)
        await cpStore.switchContainer(nil)
        await store.switchContainer(nil, failureReason: nil)
        return result
    }

    /// 将外源与自建文件树单首曲目的播放位置、时长与完播标记落入各自独立的本地账本。
    @MainActor
    private func flushExternalOrFileTreePlayback(
        for explicitTrack: AudioTrack? = nil,
        wasPlayingInterval: Bool,
        willContinuePlaying: Bool,
        completed: Bool = false,
        startedNow: Bool = false,
        resetTrackedTrack: Bool = false,
        positionOverride: Double? = nil,
        durationOverride: Double? = nil
    ) {
        guard let track = explicitTrack ?? currentTrack else {
            externalTrackingLastUptimeMs = 0
            externalTrackedTrackID = nil
            return
        }
        let nowMs = Self.continuousUptimeMs()
        let isNewTrack = externalTrackedTrackID != track.id
        // 新曲目尚未开始出声前的缓冲或暂停切换，不应提前建账或覆写既有断点。
        guard !isNewTrack || startedNow || willContinuePlaying else {
            externalTrackingLastUptimeMs = 0
            return
        }
        var deltaSeconds = 0.0
        if wasPlayingInterval && !isNewTrack && externalTrackingLastUptimeMs > 0 && nowMs > externalTrackingLastUptimeMs {
            // 后台息屏连续播放期间主线程周期回调可能被系统节流，不再用 60 秒强截断，只约束合理上限。
            deltaSeconds = min(43_200.0, Double(nowMs - externalTrackingLastUptimeMs) / 1000.0)
        }
        // 仅在后续仍在出声播放时维持/重设基准时钟；暂停、停止、中断、缓冲或完播时立即归零。
        externalTrackingLastUptimeMs = (willContinuePlaying && !completed && !resetTrackedTrack) ? nowMs : 0
        externalTrackedTrackID = (completed || resetTrackedTrack) ? nil : track.id

        let effectivePosition = positionOverride ?? position
        let effectiveDuration = durationOverride ?? duration
        let store = ExternalPersonalLibraryStore.shared
        // 待完成续播 seek 期间暂不落盘未定位完成的 0 秒位置，避免冲掉原有断点。
        let shouldPersistCheckpoint = completed || positionOverride != nil || pendingSeek == nil
        if track.mediaRoute.isExternal {
            if deltaSeconds > 0 || (isNewTrack && (startedNow || willContinuePlaying)) {
                store.recordExternalListeningDelta(
                    seconds: deltaSeconds,
                    track: track,
                    isNewTrackPlay: isNewTrack
                )
            }
            if shouldPersistCheckpoint {
                if let mount = track.sourceMount, ExternalSourceID.isDirectoryProvider(providerID: mount.providerID) {
                    store.recordFileTreeTrackPlayback(
                        scope: .external,
                        track: track,
                        directoryPath: mount.rawWorkKey,
                        position: effectivePosition,
                        duration: effectiveDuration,
                        completed: completed
                    )
                } else if let work = resolveExternalWorkForTracking(track: track) {
                    store.recordExternalWebPlayback(
                        work: work,
                        trackKey: track.sourceTrackRef?.rawTrackKey ?? track.hash,
                        trackTitle: track.title,
                        position: effectivePosition,
                        duration: effectiveDuration,
                        completed: completed
                    )
                }
            }
        } else if track.mediaRoute.isSelfHosted && !track.canOpenWorkDetail, shouldPersistCheckpoint {
            if let dirIdentity = resolvedSelfHostedDirectoryIdentity(for: track) {
                let dirPath = track.album ?? ""
                store.recordFileTreeTrackPlayback(
                    scope: .selfHosted(dirIdentity.serverID),
                    track: track,
                    directoryPath: dirPath,
                    rawWorkKey: dirIdentity.rawWorkKey,
                    position: effectivePosition,
                    duration: effectiveDuration,
                    completed: completed
                )
            }
        }
    }

    private func resolveExternalWorkForTracking(track: AudioTrack) -> Work? {
        guard let mount = track.sourceMount else { return nil }
        if let wid = track.workId,
           let cached = workMetadataCache[wid],
           cached.sourceMount?.identityKey == mount.identityKey {
            return cached
        }
        let title = (track.album?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? mount.presentedTitle
        return try? Work(
            id: track.workId ?? LocalExternalWebWorkRecord.virtualWorkID(for: mount.identityKey),
            title: title,
            sourceId: mount.catalogRJ ?? track.sourceId,
            sourceUrl: mount.sourcePageURL?.absoluteString,
            circleName: track.artist,
            sourceMount: mount
        )
    }

    /// 清空外源收听统计时重置外源增量基线，避免清除瞬间后残留间隔倒灌进新账本。
    func resetExternalListeningTracking() {
        if currentTrack?.mediaRoute.isExternal == true {
            externalTrackingLastUptimeMs = 0
            externalTrackedTrackID = nil
            eligibilityFlushedTrackID = nil
        }
        if let standby = standbyStore, let snap = try? standby.load() {
            if snap.tracks.indices.contains(snap.currentIndex),
               snap.tracks[snap.currentIndex].isExternal == true,
               currentTrack?.mediaRoute.isExternal != true {
                try? standby.clear()
            }
        }
    }
    private func maybePeriodicPersistenceTick(allowsEligibilityFlush: Bool = true) {
        guard isPlaying, let track = currentTrack else { return }
        let nowMs = Self.continuousUptimeMs()
        let crossedEligibilityThreshold = allowsEligibilityFlush
            && position >= ResumeEligibilityPolicy.minPosition
            && eligibilityFlushedTrackID != track.id
        guard crossedEligibilityThreshold || (nowMs - lastPersistenceTickTimeMs >= 15_000) else { return }
        if allowsEligibilityFlush && position >= ResumeEligibilityPolicy.minPosition {
            eligibilityFlushedTrackID = track.id
        }
        lastPersistenceTickTimeMs = nowMs
        flushExternalOrFileTreePlayback(wasPlayingInterval: true, willContinuePlaying: true)
        guard let snap = makePersistenceSnapshot(isActuallyPlaying: true) else { return }
        sendPersistenceEvent(.tick(snap))
    }

    /// 场景进入非活动或后台时提交快照，以结算末段时长并重置基准。
    func sendBackgroundPersistenceEvent() {
        saveStandbySnapshot()
        if handleDirectVideoSystemEvent(continuesPlaying: activeDirectVideoSession?.isPlaying ?? false,
                                        buildEvent: { .background($0) }) {
            return
        }
        flushExternalOrFileTreePlayback(wasPlayingInterval: isPlaying, willContinuePlaying: isPlaying)
        guard let snap = makePersistenceSnapshot(isActuallyPlaying: isPlaying) else { return }
        sendPersistenceEvent(.background(snap))
    }

    // MARK: - Session 删除

    /// 构造 session 删除操作与串行链尾，不在此处等待。
    /// 调用方须在首个 `await` 前保存链尾，使旧事件、删除和新事件严格按序执行；
    /// 活跃 session 是否可删除由协调器校验。
    @MainActor
    static func makeDeleteSessionBarrier(
        coordinator: PlaybackPersistenceCoordinator,
        pendingTask: Task<Void, Never>?,
        sessionID: String
    ) -> (operation: Task<SessionDeletionOutcome, Never>, tail: Task<Void, Never>) {
        makeDeleteSessionsBarrier(
            coordinator: coordinator,
            pendingTask: pendingTask,
            sessionIDs: [sessionID])
    }

    @MainActor
    static func makeDeleteSessionsBarrier(
        coordinator: PlaybackPersistenceCoordinator,
        pendingTask: Task<Void, Never>?,
        sessionIDs: [String]
    ) -> (operation: Task<SessionDeletionOutcome, Never>, tail: Task<Void, Never>) {
        let capturedPrev = pendingTask
        let operation = Task<SessionDeletionOutcome, Never> {
            if let capturedPrev { _ = await capturedPrev.value }
            return await coordinator.deleteListeningSessions(sessionIDs: sessionIDs)
        }
        let tail = Task<Void, Never> { _ = await operation.value }
        return (operation, tail)
    }

    /// 串行删除单个 session；不删除断点或同作品的其他 session，tombstone 会拒绝迟到写入。
    @MainActor
    func deleteListeningSession(sessionID: String) async -> SessionDeletionOutcome? {
        await deleteListeningSessions(sessionIDs: [sessionID])
    }

    /// 整批进入同一串行屏障；含当前活跃会话或任一失败时不删除其中任何记录。
    @MainActor
    func deleteListeningSessions(sessionIDs: [String]) async -> SessionDeletionOutcome? {
        guard let coordinator = persistenceCoordinator else { return nil }
        let pair = Self.makeDeleteSessionsBarrier(
            coordinator: coordinator,
            pendingTask: pendingPersistenceTask,
            sessionIDs: sessionIDs)
        pendingPersistenceTask = pair.tail
        return await pair.operation.value
    }

    // MARK: - 隐私清理

    /// 构造隐私清理操作与串行链尾，不在此处等待。
    /// 调用方须在首个 `await` 前保存链尾，使旧事件、清理和新事件按序执行，并保留清理结果。
    @MainActor
    static func makePrivacyClearBarrier(
        coordinator: PlaybackPersistenceCoordinator,
        pendingTask: Task<Void, Never>?,
        generation: inout Int,
        activeWorkID: Int?,
        clear: @escaping @Sendable (PlaybackPersistenceCoordinator, PrivacyClearBarrierContext) async -> ClearOutcome
    ) -> (operation: Task<ClearOutcome, Never>, tail: Task<Void, Never>) {
        let capturedPrev = pendingTask
        generation += 1
        let context = PrivacyClearBarrierContext(
            generation: generation,
            monotonicUptimeMs: Self.continuousUptimeMs(),
            activeWorkID: activeWorkID)
        let operation = Task<ClearOutcome, Never> {
            if let capturedPrev { _ = await capturedPrev.value }
            return await clear(coordinator, context)
        }
        let tail = Task<Void, Never> { _ = await operation.value }
        return (operation, tail)
    }

    /// 清理单作品的本机播放数据；可在无轨、暂停或播放状态下调用。
    @MainActor
    func privacyClearWork(workID: Int) async -> ClearOutcome {
        guard let coordinator = persistenceCoordinator else {
            return ClearOutcome(historyStatus: .failed,
                                 sessionStatus: .failed,
                                 checkpointStatus: .failed,
                                 diagnostics: "清理失败：持久化协调器未注入")
        }
        // 先清除恢复入口，再提交数据库屏障，避免进程中断后旧快照复活。
        do { try clearStandbyForPrivacy(workID: workID, scopeKey: mountedStorageScopeKey) }
        catch {
            return ClearOutcome(historyStatus: .failed, sessionStatus: .failed, checkpointStatus: .failed,
                                diagnostics: "待命快照清理失败：\(error.localizedDescription)")
        }
        standbyPrivacyClearRequests += 1
        defer { standbyPrivacyClearRequests -= 1 }
        let pair = Self.makePrivacyClearBarrier(
            coordinator: coordinator,
            pendingTask: pendingPersistenceTask,
            generation: &persistenceGeneration,
            activeWorkID: currentTrack?.workId,
            clear: { coord, ctx in
                await coord.clearWorkAllData(workID: workID, barrierContext: ctx)
            })
        if var direct = activeDirectVideoSession, direct.track.workId != workID {
            direct.generation = max(direct.generation, persistenceGeneration)
            activeDirectVideoSession = direct
        }
        pendingPersistenceTask = pair.tail
        return await pair.operation.value
    }

    /// 仅从「继续收听」移除指定作品的历史记录与断点，不影响热力图与收听统计。
    @MainActor
    @discardableResult
    func clearContinueListeningRecord(workID: Int) async -> ClearOutcome {
        guard let coordinator = persistenceCoordinator else {
            return ClearOutcome(historyStatus: .failed,
                                 sessionStatus: .noop,
                                 checkpointStatus: .failed,
                                 diagnostics: "清理失败：持久化协调器未注入")
        }
        try? clearStandbyForPrivacy(workID: workID, scopeKey: mountedStorageScopeKey)
        standbyPrivacyClearRequests += 1
        defer { standbyPrivacyClearRequests -= 1 }
        let pair = Self.makePrivacyClearBarrier(
            coordinator: coordinator,
            pendingTask: pendingPersistenceTask,
            generation: &persistenceGeneration,
            activeWorkID: currentTrack?.workId,
            clear: { coord, ctx in
                await coord.clearContinueListeningWork(workID: workID, barrierContext: ctx)
            })
        if var direct = activeDirectVideoSession, direct.track.workId != workID {
            direct.generation = max(direct.generation, persistenceGeneration)
            activeDirectVideoSession = direct
        }
        pendingPersistenceTask = pair.tail
        return await pair.operation.value
    }

    /// 仅清理指定正数 ID 的 `local/` 前缀历史快照与本地断点，不删除同 RJ 的主站收听会话与统计。
    @MainActor
    func clearStaleLocalPlaybackHistoryIfMatchesLocalTrack(workID: Int) async {
        guard workID > 0, let coordinator = persistenceCoordinator else { return }
        guard let existing = await coordinator.fetchHistory(workID: workID),
              (existing.lastTrackHash ?? "").hasPrefix("local/") else {
            return
        }
        try? standbyStore?.clear(workID: workID)
        let pair = Self.makePrivacyClearBarrier(
            coordinator: coordinator,
            pendingTask: pendingPersistenceTask,
            generation: &persistenceGeneration,
            activeWorkID: currentTrack?.workId,
            clear: { coord, ctx in
                await coord.clearLegacyLocalArtifacts(workID: workID, barrierContext: ctx)
            })
        pendingPersistenceTask = pair.tail
        _ = await pair.operation.value
    }

    /// 当服务端明确返回 HTTP 404/410 时，安全清理已删除作品的续听历史、断点、画像快照与封面磁盘缓存。
    /// 远端返回 404/410 时仅使本地目录与封面缓存失效；严禁自动删除用户的收听历史、会话统计与断点记录。
    @MainActor
    func purgeDeletedServerWork(workID: Int, api: AsmrAPI?, originRoute: APIOriginRoute? = nil) async {
        guard workID > 0 else { return }
        guard let api else { return }
        CatalogSnapshotStore.shared.removeWorkSnapshots(
            workID: workID,
            scopeKey: CatalogSnapshotStore.scopeKey(for: api.client, originRoute: originRoute)
        )
        let imageContext = originRoute?.sourceRequestContext ?? SelfHostedServerStore.shared.activeImageRequestContext
        await ImageDiskCache.shared.remove(
            api.coverURL(workId: workID, type: "main", originRoute: originRoute),
            sourceContext: imageContext
        )
        await ImageDiskCache.shared.remove(
            api.coverURL(workId: workID, type: "sam", originRoute: originRoute),
            sourceContext: imageContext
        )
        await ImageDiskCache.shared.remove(
            api.coverURL(workId: workID, type: "240x240", originRoute: originRoute),
            sourceContext: imageContext
        )
    }

    /// 清理所有本机播放历史、session 和断点数据。
    @MainActor
    func privacyClearAll() async -> ClearOutcome {
        guard let coordinator = persistenceCoordinator else {
            return ClearOutcome(historyStatus: .failed,
                                 sessionStatus: .failed,
                                 checkpointStatus: .failed,
                                 diagnostics: "清理失败：持久化协调器未注入")
        }
        // 先清除恢复入口，再提交数据库屏障，避免进程中断后旧快照复活。
        do { try clearStandbyForPrivacy(workID: nil) }
        catch {
            return ClearOutcome(historyStatus: .failed, sessionStatus: .failed, checkpointStatus: .failed,
                                diagnostics: "待命快照清理失败：\(error.localizedDescription)")
        }
        standbyPrivacyClearRequests += 1
        defer { standbyPrivacyClearRequests -= 1 }
        let pair = Self.makePrivacyClearBarrier(
            coordinator: coordinator,
            pendingTask: pendingPersistenceTask,
            generation: &persistenceGeneration,
            activeWorkID: currentTrack?.workId,
            clear: { coord, ctx in
                await coord.clearAll(barrierContext: ctx)
            })
        pendingPersistenceTask = pair.tail
        return await pair.operation.value
    }

    /// 将当前播放状态（含直接视频画中画会话）无缝接力或重新播种到目标协调器，并在切站结束后按原序重放切换窗口期暂存事件。
    func seedPersistenceFromCurrentState() {
        isSuspendingPersistenceForScopeSwitch = false
        let consumedHandoff = pendingScopeSwitchHandoff
        pendingScopeSwitchHandoff = nil
        let bufferedEvents = suspendedScopeSwitchEvents
        suspendedScopeSwitchEvents.removeAll()

        var importedTrackID: String?
        if let handoffEntry = consumedHandoff {
            let handoffScopeKey = didBindMountedStorageScope
                ? resolvedPersistenceOriginScope(for: handoffEntry.subjectTrack)?.rawKey
                : mountedStorageScopeKey
            let handoffTargetToken = Self.normalizedScopeToken(handoffScopeKey)
            if handoffEntry.originScopeToken == handoffTargetToken {
                var protectedIDs: Set<String> = []
                if let sid = handoffEntry.handoff.sessionID {
                    protectedIDs.insert(sid)
                }
                if enqueueImportActiveSessionHandoff(
                    handoffEntry.handoff,
                    generation: persistenceGeneration,
                    for: handoffEntry.subjectTrack,
                    excludingSessionIDs: protectedIDs
                ) {
                    importedTrackID = handoffEntry.trackID
                }
            }
        }

        let floorGen = persistenceGeneration
        for item in bufferedEvents {
            let aligned = item.event.snapshot.generation < floorGen
                ? item.event.withGeneration(floorGen)
                : item.event
            sendPersistenceEvent(aligned, for: item.track)
        }

        let directSession = activeDirectVideoSession
        guard let subjectTrack = directSession?.track ?? currentTrack else { return }
        let isDirectVideo = directSession != nil
        let isSubjectPlaying = directSession?.isPlaying ?? isPlaying
        let shouldBeActive = isSubjectPlaying || (!isDirectVideo && wantsToPlay)
        let effectiveGen = directSession?.generation ?? persistenceGeneration
        let effectivePos = directSession?.position ?? position
        let effectiveDur = directSession?.duration ?? duration
        let effectiveIndex = isDirectVideo ? 0 : currentIndex
        let effectiveCount = isDirectVideo ? 1 : queue.count

            if importedTrackID == subjectTrack.id
                || bufferedEvents.contains(where: { $0.event.snapshot.trackID == subjectTrack.id }) {
                if isDirectVideo {
                    if currentTrack != nil {
                        persistenceNeedsRestartAfterStop = true
                    }
                } else {
                    persistenceNeedsRestartAfterStop = !shouldBeActive
                }
                if shouldBeActive {
                    lastPersistenceTickTimeMs = Self.continuousUptimeMs()
                }
                return
            }

            let resolvedScopeKey = didBindMountedStorageScope
                ? resolvedPersistenceOriginScope(for: subjectTrack)?.rawKey
                : mountedStorageScopeKey
            let targetToken = Self.normalizedScopeToken(resolvedScopeKey)
            if didBindMountedStorageScope,
               targetToken != mountedStorageScopeToken,
               auxiliaryPersistenceEntries[targetToken] != nil,
               !shouldBeActive {
                persistenceNeedsRestartAfterStop = true
                return
            }

            if let prepSnap = makePersistenceSnapshot(
                isActuallyPlaying: false,
                for: subjectTrack,
                generationOverride: effectiveGen,
                positionOverride: effectivePos,
                durationOverride: effectiveDur,
                queueIndexOverride: effectiveIndex,
                queueCountOverride: effectiveCount
            ) {
                sendPersistenceEvent(.prepared(prepSnap), for: subjectTrack)
            }
            if shouldBeActive,
               let startSnap = makePersistenceSnapshot(
                   isActuallyPlaying: isSubjectPlaying,
                   for: subjectTrack,
                   generationOverride: effectiveGen,
                   positionOverride: effectivePos,
                   durationOverride: effectiveDur,
                   queueIndexOverride: effectiveIndex,
                   queueCountOverride: effectiveCount
               ) {
                sendPersistenceEvent(.started(startSnap), for: subjectTrack)
                if isDirectVideo && currentTrack != nil {
                    persistenceNeedsRestartAfterStop = true
                } else {
                    persistenceNeedsRestartAfterStop = false
                }
                lastPersistenceTickTimeMs = Self.continuousUptimeMs()
            } else {
                persistenceNeedsRestartAfterStop = true
            }
    }

    // MARK: - 播放结束处理

    /// 一曲播放结束，根据循环模式决定下一步。
    func handleTrackEnd() {
        guard let currentTrack, wantsToPlay, !isInterrupted else { return }
        guard !isHandlingCompletion else { return }
        isHandlingCompletion = true
        defer { isHandlingCompletion = false }
        guard !checkSleepDeadline(context: .naturalTrackEnd) else { return }
        triggerAudioCacheMaintenance(.playbackEnd)
        // 曲末停止优先于 A-B 和普通循环；先发送终止事件，避免重复结算。
        switch PersistenceTrackEndAction.resolve(
            stopAfterCurrentTrack: sleepTimerState.shouldStopAtTrackEnd(trackID: currentTrack.id)) {
        case .stopAfterTerminal:
            flushExternalOrFileTreePlayback(wasPlayingInterval: true, willContinuePlaying: false, completed: true)
            if let endSnap = makePersistenceSnapshot(isActuallyPlaying: isPlaying) {
                sendPersistenceEvent(.trackEnded(endSnap))
            }
            completedTrackRevision &+= 1
            stopPlayback(sentTerminalPersistenceEvent: true)
            return
        case .continueLoop:
            break
        }
        if ABLoopTrackEndPolicy.shouldRestart(abLoopActive: abLoopActive, slice: abLoopSlice),
           let slice = abLoopSlice {
            seek(to: slice.startSeconds, source: .loop, shouldCalibrateABLoop: false)
            return
        }
        guard !queue.isEmpty else { return }
        // 先结束已完成的 session 并清除断点，再按循环模式继续或停止。
        flushExternalOrFileTreePlayback(wasPlayingInterval: true, willContinuePlaying: false, completed: true)
        if let endSnap = makePersistenceSnapshot(isActuallyPlaying: true) {
            sendPersistenceEvent(.trackEnded(endSnap))
        }
        completedTrackRevision &+= 1
        switch loopMode {
        case .single:
            if currentTrack.needsExternalMediaResolution(at: externalMediaNow(), startingPlayback: true) {
                if let standby = standbyItem, standby.isReady,
                   standby.targetIndex == currentIndex,
                   standby.track.id == queue[currentIndex].id {
                    playStandbyItem(standby, at: currentIndex)
                    return
                }
                loadAndPlay(at: currentIndex, preservingSleepTimer: true)
                return
            }
            seekRevision &+= 1
            performTimelineSeek(to: .zero)
            updatePositionTracking(0)
            notifyPiPLyricPositionListeners(0)
            wantsToPlay = true
            didClearNearEnd = false
            didTriggerGaplessPreload = false
            lastCheckpointPosition = 0
            lastCheckpointTime = Date()
            eligibilityFlushedTrackID = nil
            lastPersistenceTickTimeMs = Self.continuousUptimeMs()
            updateNowPlayingInfoProgress()
            // 每轮单曲循环创建新 session，并清除 stop 后重播标志。
            persistenceNeedsRestartAfterStop = false
            if isPlaying {
                flushExternalOrFileTreePlayback(wasPlayingInterval: false, willContinuePlaying: true, startedNow: true)
            }
            if let snap = makePersistenceSnapshot(isActuallyPlaying: true) {
                sendPersistenceEvent(.started(snap))
            }
        case .list:
            let next = currentIndex + 1
            if next >= queue.count {
                stop()
            } else if let standby = standbyItem, standby.isReady,
                      standby.generation == playbackGeneration + 1,
                      standby.targetIndex == next, standby.track.id == queue[next].id {
                playStandbyItem(standby, at: next)
            } else {
                loadAndPlay(at: next, preservingSleepTimer: true)
            }
        case .random:
            let next = (standbyItem?.isReady == true && standbyItem?.targetIndex != currentIndex && queue.indices.contains(standbyItem!.targetIndex))
                ? standbyItem!.targetIndex
                : randomIndex(excluding: currentIndex)
            if let standby = standbyItem, standby.isReady,
               standby.generation == playbackGeneration + 1,
               standby.targetIndex == next, standby.track.id == queue[next].id {
                playStandbyItem(standby, at: next)
            } else {
                loadAndPlay(at: next, preservingSleepTimer: true)
            }
        }
    }

    // MARK: - 跨音轨无缝连播预缓冲 (True Gapless Preload)

    /// 计算下一首曲目索引；队列为空或列表模式已至末尾时返回 nil。
    private func calculateNextTrackIndex() -> Int? {
        guard !queue.isEmpty else { return nil }
        switch loopMode {
        case .single:
            return currentIndex
        case .list:
            let next = currentIndex + 1
            return next < queue.count ? next : nil
        case .random:
            guard queue.count > 1 else { return currentIndex }
            return randomIndex(excluding: currentIndex)
        }
    }

    /// 在周期观察器中按自适应提前窗口触发下一轨后台预构建，就绪后视条件插入 AVQueuePlayer 实现无缝连播。
    private func maybeTriggerGaplessPreload() {
        let leadWindow = duration > 0 ? min(25, max(12, duration * 0.45)) : 0
        guard duration > 0, duration - position < leadWindow, duration - position >= 0 else { return }
        if let standby = standbyItem {
            enqueueStandbyIfEligible(standby)
            return
        }
        guard !didTriggerGaplessPreload, standbyPreloadTask == nil else { return }
        if let lastFailure = lastGaplessPreloadFailureUptime,
           ProcessInfo.processInfo.systemUptime - lastFailure < 4 {
            return
        }
        guard wantsToPlay, isPlaying, !isInterrupted else { return }
        if let currentTrack, sleepTimerState.shouldStopAtTrackEnd(trackID: currentTrack.id) {
            return
        }
        if sleepTimerState.isWaitingForTrackEnd || sleepDeadline.map({ $0 <= sleepNow() }) == true {
            return
        }
        guard let nextIndex = calculateNextTrackIndex() else { return }
        guard queue.indices.contains(nextIndex) else { return }

        let targetTrack = queue[nextIndex]
        // 外部 HLS 启用音效时必须走 prepareExternalAudioEffects，不能用裸预建 item 绕过音效管线。
        if audioEffects.settings.isEnabled && canPrepareExternalAudioEffects(for: targetTrack) {
            return
        }

        // 单曲循环无需刷新外部媒体时，handleTrackEnd 原位 Seek 即可，不进行新 item 构建
        if loopMode == .single && !targetTrack.needsExternalMediaResolution(at: externalMediaNow(), startingPlayback: true) {
            return
        }

        didTriggerGaplessPreload = true
        lastGaplessPreloadFailureUptime = nil
        let currentGen = playbackGeneration
        let targetGen = playbackGeneration + 1
        audioResourceGenerationGate.setStandby(targetGen)

        standbyPreloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let standby = try await self.preloadStandbyTrack(targetTrack, at: nextIndex, generation: targetGen)
                guard !Task.isCancelled, self.playbackGeneration == currentGen else {
                    standby.resourceLoader?.cancel()
                    self.audioEffects.retireAttachment(for: standby.playerItem)
                    return
                }
                self.standbyItem = standby
                self.standbyPreloadTask = nil
                self.enqueueStandbyIfEligible(standby)
            } catch {
                guard !Task.isCancelled, self.playbackGeneration == currentGen else { return }
                self.standbyPreloadTask = nil
                self.audioResourceGenerationGate.setStandby(nil)
                // 失败后允许冷却重试，避免瞬时网络抖动导致本轨余下时间彻底放弃预载。
                self.didTriggerGaplessPreload = false
                self.lastGaplessPreloadFailureUptime = ProcessInfo.processInfo.systemUptime
            }
        }
    }

    /// 后台预拉取音频数据、完成音轨头解析并提前装配音效 Tap，构建待机槽 item。
    private func preloadStandbyTrack(_ rawTrack: AudioTrack, at index: Int, generation: Int) async throws -> StandbyItem {
        var track = rawTrack
        if audioEffects.settings.isEnabled && canPrepareExternalAudioEffects(for: track) {
            throw CancellationError()
        }
        if track.needsExternalMediaResolution(at: externalMediaNow(), startingPlayback: true) {
            if let resolver = externalMediaResolver, let ref = track.validatedSourceTrackRef {
                let media = try await resolver(ref)
                track = try track.resolvingExternalMedia(media)
                if queue.indices.contains(index), queue[index].id == rawTrack.id {
                    queue[index] = track
                }
            }
        }
        if audioEffects.settings.isEnabled && canPrepareExternalAudioEffects(for: track) {
            throw CancellationError()
        }

        let builtItem: AVPlayerItem
        let builtLoader: AudioCacheResourceLoader?

        if let sourcePath = track.sourcePath,
           let resolvedPath = LocalAudioPathResolver.resolveExistingPath(sourcePath) {
            let asset = AVURLAsset(url: URL(fileURLWithPath: resolvedPath))
            await withCheckedContinuation { continuation in
                asset.loadValuesAsynchronously(forKeys: ["tracks", "duration"]) {
                    continuation.resume()
                }
            }
            try Task.checkCancellation()
            try validatePreloadedAsset(asset)
            builtItem = AVPlayerItem(asset: asset)
            builtLoader = nil
        } else {
            guard let rawURL = track.streamUrl, let url = URL(string: rawURL) else {
                throw AudioCacheResourceLoaderError.invalidSourceURL
            }

            let cacheKey = AudioCacheKey(track: track)
            let route = AudioPlaybackRouting.route(
                forStreamURL: url,
                cacheKey: cacheKey,
                cachingEnabled: isAudioCachingEnabled && !track.isVideoAudioTrack,
                mediaRoute: track.mediaRoute)

            if route == .customLoader, let cacheKey {
                // 自建/TG 后端跳过播前 6MB 阻塞预拉取，改由播放器按需分块边播边存以保障秒起播。
                if !track.mediaRoute.isSelfHosted {
                    await prefetchAudioData(for: track, url: url, key: cacheKey, targetBytes: 6 * 1024 * 1024)
                    try Task.checkCancellation()
                }

                guard let customURL = AudioCacheResourceLoader.assetURL(for: url, key: cacheKey, generation: generation) else {
                    throw AudioCacheResourceLoaderError.invalidSourceURL
                }
                let loader = makeAudioCacheResourceLoader(
                    for: track,
                    sourceURL: url,
                    cacheKey: cacheKey,
                    generation: generation,
                    onNativeFallback: { fallbackGeneration, fallbackURL in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            if (self.player.currentItem?.asset as? AVURLAsset)?.url == customURL {
                                self.replaceCurrentItemWithNativeStream(
                                    fallbackURL,
                                    generation: fallbackGeneration)
                            } else if (self.standbyItem?.playerItem.asset as? AVURLAsset)?.url == customURL {
                                self.discardStandbyPreload()
                            }
                        }
                    }
                )

                let asset = AVURLAsset(url: customURL)
                asset.resourceLoader.setDelegate(loader, queue: loader.delegateQueue)

                await withCheckedContinuation { continuation in
                    asset.loadValuesAsynchronously(forKeys: ["tracks", "duration"]) {
                        continuation.resume()
                    }
                }
                do {
                    try Task.checkCancellation()
                    try validatePreloadedAsset(asset)
                } catch {
                    loader.cancel()
                    throw error
                }

                builtItem = AVPlayerItem(asset: asset)
                builtLoader = loader
            } else {
                let resolvedContext = Self.resolvedPlaybackRequestContext(for: track)
                let item = makeNativePlayerItem(for: url,
                                                headers: resolvedContext.headers,
                                                userAgent: resolvedContext.userAgent)
                if let asset = item.asset as? AVURLAsset {
                    await withCheckedContinuation { continuation in
                        asset.loadValuesAsynchronously(forKeys: ["tracks", "duration"]) {
                            continuation.resume()
                        }
                    }
                }
                try Task.checkCancellation()
                try validatePreloadedAsset(item.asset)
                builtItem = item
                builtLoader = nil
            }
        }

        builtItem.audioTimePitchAlgorithm = playbackPitchMode.algorithm
        var effectsPrepared = false
        var effectsUnsupportedReason: String? = nil
        if track.supportsAudioEffectsPlayback {
            do {
                let loadResult = try await effectTrackLoader(builtItem)
                try Task.checkCancellation()
                switch loadResult {
                case .track(let assetTrack):
                    try audioEffects.prepareStandbyAttachment(for: builtItem, track: assetTrack)
                    effectsPrepared = true
                case .unsupported(let reason):
                    effectsUnsupportedReason = reason
                }
            } catch {
                builtLoader?.cancel()
                audioEffects.retireAttachment(for: builtItem)
                throw error
            }
        } else {
            effectsUnsupportedReason = "外部音源暂不支持音效，继续播放原声"
        }

        return StandbyItem(
            targetIndex: index,
            track: track,
            playerItem: builtItem,
            resourceLoader: builtLoader,
            preparedAudio: nil,
            generation: generation,
            isReady: true,
            effectsPrepared: effectsPrepared,
            effectsUnsupportedReason: effectsUnsupportedReason
        )
    }

    private func canEnqueueGaplessAdvance(for standby: StandbyItem) -> Bool {
        guard itemFactory == nil else { return false }
        guard standby.isReady,
              standby.generation == playbackGeneration + 1,
              standby.playerItem.status == .readyToPlay,
              !abLoopActive,
              pendingABLoopSlice == nil,
              loopMode == .list || loopMode == .random else {
            return false
        }
        guard !sleepTimerState.isWaitingForTrackEnd,
              let currentTrack,
              !sleepTimerState.shouldStopAtTrackEnd(trackID: currentTrack.id) else {
            return false
        }
        if let deadline = sleepDeadline, deadline <= sleepNow().addingTimeInterval(2) {
            return false
        }
        guard queue.indices.contains(standby.targetIndex),
              queue[standby.targetIndex].id == standby.track.id else {
            return false
        }
        return standby.effectsPrepared || standby.effectsUnsupportedReason != nil
    }

    private func enqueueStandbyIfEligible(_ standby: StandbyItem) {
        guard canEnqueueGaplessAdvance(for: standby),
              let current = player.currentItem,
              player.items().count == 1,
              !player.items().contains(standby.playerItem) else { return }
        player.insert(standby.playerItem, after: current)
        player.actionAtItemEnd = .advance
    }

    /// 撤回已预排进 AVQueuePlayer 的下一轨（不影响当前正在播放的 item）。
    private func unqueueStandbyFromAVQueuePlayer() {
        player.actionAtItemEnd = .none
        let queued = player.items()
        guard queued.count > 1 else { return }
        for extra in queued.dropFirst() {
            player.remove(extra)
        }
    }

    /// AVQueuePlayer 自动推进到已预排待机项时，零暂停完成状态切换与旧资源退役。
    private func commitGaplessAdvance(from oldItem: AVPlayerItem, to standby: StandbyItem) {
        guard !isCommittingGaplessAdvance else { return }
        isCommittingGaplessAdvance = true
        defer { isCommittingGaplessAdvance = false }

        player.actionAtItemEnd = .none
        guard standby.generation == playbackGeneration + 1,
              queue.indices.contains(standby.targetIndex),
              queue[standby.targetIndex].id == standby.track.id else {
            audioEffects.retireAttachment(for: oldItem)
            discardStandbyPreload()
            loadAndPlay(at: currentIndex, preservingSleepTimer: true)
            return
        }

        if checkSleepDeadline(context: .naturalTrackEnd) {
            audioEffects.retireAttachment(for: oldItem)
            return
        }
        if sleepTimerState.isWaitingForTrackEnd {
            flushExternalOrFileTreePlayback(wasPlayingInterval: true, willContinuePlaying: false, completed: true)
            if let endSnap = makePersistenceSnapshot(isActuallyPlaying: true) {
                sendPersistenceEvent(.trackEnded(endSnap))
            }
            completedTrackRevision &+= 1
            audioEffects.retireAttachment(for: oldItem)
            stopPlayback(sentTerminalPersistenceEvent: true)
            return
        }

        triggerAudioCacheMaintenance(.playbackEnd)
        flushExternalOrFileTreePlayback(wasPlayingInterval: true, willContinuePlaying: false, completed: true)
        if let endSnap = makePersistenceSnapshot(isActuallyPlaying: true) {
            sendPersistenceEvent(.trackEnded(endSnap))
        }
        completedTrackRevision &+= 1

        error = nil
        mediaResetPendingSeek = nil
        clearABLoopState()
        if !isRecoveryRebuild {
            cancelPendingRecovery(.reset)
        }
        if !isStallRebuild {
            stallRebuildCount = 0
        }
        cancelStallWatchdog()
        saveCurrentCheckpointIfAny()

        audioResourceLoader?.cancel()
        audioResourceLoader = standby.resourceLoader

        playbackGeneration += 1
        persistenceGeneration += 1
        activeDirectVideoSession = nil
        audioResourceGenerationGate.advance(to: playbackGeneration)
        artworkGeneration += 1
        artworkTask?.cancel()
        artworkTask = nil
        let gen = playbackGeneration

        statusObservation?.invalidate()
        timeControlObservation?.invalidate()
        observedPlayerItem = nil

        didClearNearEnd = false
        didTriggerGaplessPreload = false
        lastGaplessPreloadFailureUptime = nil
        standbyItem = nil
        standbyPreloadTask?.cancel()
        standbyPreloadTask = nil
        pendingSeek = nil
        pendingABLoopSlice = nil
        cancelDurationProbeAndAuthoritativeState()

        currentIndex = standby.targetIndex
        let track = standby.track
        currentTrack = track
        eligibilityFlushedTrackID = nil
        standbyQueueNeedsHydration = false
        standbySuppressed = false
        if let workID = track.workId { standbySuppressedWorks.remove(workID) }
        NotificationCenter.default.post(name: Self.currentTrackChangedNotification, object: nil)
        syncABLoopMediaId(track.id)
        updatePositionTracking(0)
        notifyPiPLyricPositionListeners(0)
        duration = PlaybackDurationPolicy.resolvedDuration(
            for: track,
            authoritativeDuration: track.duration,
            observedItemDuration: standby.playerItem.duration.seconds
        )
        saveStandbySnapshot()
        probeDurationIfMissing(for: track, generation: gen)

        player.volume = effectiveOutputGainVolume()
        let speakerBlocked = enforceSpeakerPlaybackGuardBeforePlay()
        wantsToPlay = !speakerBlocked
        isPlaying = !speakerBlocked
        if isPlaying {
            flushExternalOrFileTreePlayback(wasPlayingInterval: false, willContinuePlaying: true, startedNow: true)
        }
        migrateAudioCacheProtection(to: audioResourceLoader == nil ? nil : AudioCacheKey(track: track))

        audioEffects.retireAttachment(for: oldItem)
        preparedExternalAudio = standby.preparedAudio
        if standby.effectsPrepared, audioEffects.promoteAttachment(for: standby.playerItem) {
            itemEffectsState = .ready
        } else if let reason = standby.effectsUnsupportedReason {
            audioEffects.markUnsupported(reason)
            itemEffectsState = .ready
        } else {
            itemEffectsState = .preparing
            audioEffects.markPreparing()
            prepareItemEffects(standby.playerItem, mediaRoute: track.mediaRoute, generation: gen,
                               revision: itemPreparationRevision, requiresPreparedEffects: false)
        }

        observeStatus(of: standby.playerItem, generation: gen)
        observeTimeControl(generation: gen)
        startEffectDiagnostics()

        if let prepSnap = makePersistenceSnapshot(isActuallyPlaying: false) {
            sendPersistenceEvent(.prepared(prepSnap))
        }
        if !speakerBlocked, let startSnap = makePersistenceSnapshot(isActuallyPlaying: true) {
            sendPersistenceEvent(.started(startSnap))
        }
        persistenceNeedsRestartAfterStop = speakerBlocked
        lastPersistenceTickTimeMs = Self.continuousUptimeMs()

        if speakerBlocked {
            clearSystemNowPlayingForSpeakerGuard()
        } else {
            setupRemoteCommandsIfNeeded()
            systemNowPlayingSession?.session.nowPlayingInfoCenter.nowPlayingInfo = nil
            updateNowPlayingInfo()
        }
        loadArtwork(for: track)
        reconcilePlaybackIfReady()
    }

    private func validatePreloadedAsset(_ asset: AVAsset) throws {
        for key in ["tracks", "duration"] {
            var loadError: NSError?
            let status = asset.statusOfValue(forKey: key, error: &loadError)
            guard status == .loaded else {
                throw loadError ?? AudioCacheResourceLoaderError.invalidSourceURL
            }
        }
    }

    /// 预拉取指定字节数的数据并写入 Range 缓存（走有界传输，防止非 206 大包撑爆内存）。
    private func prefetchAudioData(for track: AudioTrack, url: URL, key: AudioCacheKey, targetBytes: Int64) async {
        guard isAudioCachingEnabled, targetBytes > 0 else { return }
        guard let checkRange = ByteRange(lower: 0, upper: targetBytes - 1) else { return }
        if let existing = try? await audioRangeCacheStore.read(key: key, range: checkRange), !existing.isEmpty {
            return
        }

        let candidates = audioStreamResolver.candidates(for: url)
        guard !candidates.isEmpty else { return }
        let session = AppNetworkSessions.defaultSession

        for candidate in candidates {
            if Task.isCancelled { return }
            var request = URLRequest(url: candidate)
            request.httpMethod = "GET"
            request.setValue("bytes=0-\(targetBytes - 1)", forHTTPHeaderField: "Range")
            AudioCacheHTTPHeaders.apply(to: &request)
            request.setValue("*/*", forHTTPHeaderField: "Accept")
            request.timeoutInterval = 10

            let transfer = AudioBoundedHTTPTransfer(maximumBytes: targetBytes, allowsBounded200: true)
            do {
                let response = try await withTaskCancellationHandler(operation: {
                    try await withCheckedThrowingContinuation { continuation in
                        transfer.start(session: session, request: request, continuation: continuation)
                    }
                }, onCancel: {
                    transfer.cancel()
                })
                guard (response.statusCode == 206 || response.statusCode == 200), !response.data.isEmpty else {
                    continue
                }
                var parsedLength: Int64 = Int64(response.data.count)
                if let contentRangeHeader = response.contentRange,
                   let parsed = AudioResourceHTTPPolicy.parseContentRange(contentRangeHeader) {
                    parsedLength = parsed.contentLength
                }
                if let writtenRange = ByteRange(lower: 0, upper: Int64(response.data.count) - 1) {
                    let epoch = await audioRangeCacheStore.currentWriteEpoch()
                    _ = try? await audioRangeCacheStore.write(
                        key: key,
                        range: writtenRange,
                        data: response.data,
                        contentLength: parsedLength,
                        expectedEpoch: epoch
                    )
                }
                break
            } catch {
                continue
            }
        }
    }

    /// 待机槽就绪时执行原子接驳切轨，消除 1~3 秒停顿。
    private func playStandbyItem(_ standby: StandbyItem, at index: Int) {
        guard queue.indices.contains(index) else { return }
        if standby.track.needsExternalMediaResolution(at: externalMediaNow(), startingPlayback: false)
            || (standby.preparedAudio == nil && audioEffects.settings.isEnabled && canPrepareExternalAudioEffects(for: standby.track)) {
            discardStandbyPreload()
            loadAndPlay(at: index, preservingSleepTimer: true)
            return
        }
        let context: SleepDeadlineContext = .trackEndAlreadyRecorded
        guard !checkSleepDeadline(context: context) else { return }
        if sleepTimerState.isWaitingForTrackEnd {
            stopPlayback(sentTerminalPersistenceEvent: true)
            return
        }
        error = nil
        mediaResetPendingSeek = nil
        clearABLoopState()
        if !isRecoveryRebuild {
            cancelPendingRecovery(.reset)
        }
        if !isStallRebuild {
            stallRebuildCount = 0
        }
        cancelStallWatchdog()
        saveCurrentCheckpointIfAny()

        audioResourceLoader?.cancel()
        audioResourceLoader = standby.resourceLoader

        playbackGeneration += 1
        persistenceGeneration += 1
        activeDirectVideoSession = nil
        audioResourceGenerationGate.advance(to: playbackGeneration)
        artworkGeneration += 1
        artworkTask?.cancel()
        artworkTask = nil
        let gen = playbackGeneration

        unqueueStandbyFromAVQueuePlayer()
        didClearNearEnd = false
        didTriggerGaplessPreload = false
        lastGaplessPreloadFailureUptime = nil
        standbyItem = nil
        standbyPreloadTask?.cancel()
        standbyPreloadTask = nil
        pendingSeek = nil
        pendingABLoopSlice = nil
        cancelDurationProbeAndAuthoritativeState()
        setupAudioSession()

        currentIndex = index
        let track = standby.track
        currentTrack = track
        eligibilityFlushedTrackID = nil
        standbyQueueNeedsHydration = false
        standbySuppressed = false
        if let workID = track.workId { standbySuppressedWorks.remove(workID) }
        NotificationCenter.default.post(name: Self.currentTrackChangedNotification, object: nil)
        syncABLoopMediaId(track.id)
        updatePositionTracking(0)
        notifyPiPLyricPositionListeners(0)
        duration = track.duration ?? 0
        saveStandbySnapshot()
        probeDurationIfMissing(for: track, generation: gen)

        // 切轨保持当前睡眠淡出增益，避免最后 60 秒无缝接驳突然回弹
        player.volume = effectiveOutputGainVolume()

        let speakerBlocked = enforceSpeakerPlaybackGuardBeforePlay()
        if systemIntegrationEnabled && !isInterrupted && !speakerBlocked {
            try? AVAudioSession.sharedInstance().setActive(true)
        }
        wantsToPlay = !speakerBlocked
        migrateAudioCacheProtection(to: audioResourceLoader == nil ? nil : AudioCacheKey(track: track))
        installPlayerItem(standby.playerItem, mediaRoute: track.mediaRoute, generation: gen,
                          allowsAutomaticPlayback: !speakerBlocked, preparedAudio: standby.preparedAudio,
                          standbyEffectsPrepared: standby.effectsPrepared,
                          standbyEffectsUnsupportedReason: standby.effectsUnsupportedReason)

        if let prepSnap = makePersistenceSnapshot(isActuallyPlaying: false) {
            sendPersistenceEvent(.prepared(prepSnap))
        }
        if !speakerBlocked, let startSnap = makePersistenceSnapshot(isActuallyPlaying: true) {
            sendPersistenceEvent(.started(startSnap))
        }
        persistenceNeedsRestartAfterStop = speakerBlocked
        lastPersistenceTickTimeMs = Self.continuousUptimeMs()

        if speakerBlocked {
            clearSystemNowPlayingForSpeakerGuard()
        } else {
            setupRemoteCommandsIfNeeded()
            systemNowPlayingSession?.session.nowPlayingInfoCenter.nowPlayingInfo = nil
            updateNowPlayingInfo()
        }
        loadArtwork(for: track)
    }

    /// 废除当前待机槽与进行中的预缓冲任务。
    private func discardStandbyPreload() {
        unqueueStandbyFromAVQueuePlayer()
        standbyPreloadTask?.cancel()
        standbyPreloadTask = nil
        audioResourceGenerationGate.setStandby(nil)
        if let standby = standbyItem {
            standby.resourceLoader?.cancel()
            audioEffects.retireAttachment(for: standby.playerItem)
            standbyItem = nil
        }
        didTriggerGaplessPreload = false
        lastGaplessPreloadFailureUptime = nil
    }

    // MARK: - 内部：加载并播放

    /// 加载并播放指定索引的曲目；可绑定恢复位置与冷启动 A-B 循环区间，仅由本次 item 消费。
    private func loadAndPlay(at index: Int, seekTo: Double? = nil, abLoopSlice: Slice? = nil, preservingSleepTimer: Bool = false) {
        guard queue.indices.contains(index) else { return }
        discardStandbyPreload()
        if preservingSleepTimer {
            let context: SleepDeadlineContext = isHandlingCompletion ? .trackEndAlreadyRecorded : .playback
            guard !checkSleepDeadline(context: context) else { return }
            if isHandlingCompletion && sleepTimerState.isWaitingForTrackEnd {
                stopPlayback(sentTerminalPersistenceEvent: true)
                return
            }
        } else {
            // 手动换轨不把已到期、针对旧曲目的停止计划带给新曲目。
            sleepTimerState.trackWillChange(at: sleepNow())
            scheduleSleepDeadline()
        }
        player.volume = effectiveOutputGainVolume()
        error = nil
        // 自动重建须保留当前恢复任务及已消耗的失败预算。
        mediaResetPendingSeek = nil
        clearABLoopState()
        if !isRecoveryRebuild {
            cancelPendingRecovery(.reset)
        }
        if !isStallRebuild {
            stallRebuildCount = 0
        }
        cancelStallWatchdog()
        saveCurrentCheckpointIfAny()
        // 替换 currentTrack 前结算旧轨或重连前的已播片段；同曲断流重建保持原收听会话不断段。
        if currentTrack != nil {
            if isStallRebuild {
                flushExternalOrFileTreePlayback(wasPlayingInterval: isPlaying, willContinuePlaying: true, resetTrackedTrack: false)
                if isPlaying, let tickSnap = makePersistenceSnapshot(isActuallyPlaying: true) {
                    sendPersistenceEvent(.tick(tickSnap))
                }
            } else {
                flushExternalOrFileTreePlayback(wasPlayingInterval: isPlaying, willContinuePlaying: false, resetTrackedTrack: true)
                if let oldSnap = makePersistenceSnapshot(isActuallyPlaying: isPlaying) {
                    sendPersistenceEvent(.trackWillChange(oldSnap))
                }
            }
        }
        // 先取消旧资源 loader，再推进代次；旧请求即使迟到也不能响应新 asset。
        audioResourceLoader?.cancel()
        audioResourceLoader = nil
        // 构造新 item 后一次提交保护迁移，避免分步释放遗漏旧 key 的 unmark。
        playbackGeneration += 1
        if !isStallRebuild {
            persistenceGeneration += 1
            activeDirectVideoSession = nil
        }
        audioResourceGenerationGate.advance(to: playbackGeneration)
        artworkGeneration += 1
        artworkTask?.cancel()
        artworkTask = nil
        cancelDurationProbeAndAuthoritativeState()
        let gen = playbackGeneration
        didClearNearEnd = false
        pendingSeek = seekTo.flatMap { $0.isFinite ? max(0, $0) : nil }
        pendingABLoopSlice = abLoopSlice
        setupAudioSession()

        let previousTrackID = currentTrack?.id
        let previousDuration = duration
        currentIndex = index
        let track = queue[index]
        currentTrack = track
        eligibilityFlushedTrackID = nil
        NotificationCenter.default.post(name: Self.currentTrackChangedNotification, object: nil)
        syncABLoopMediaId(track.id)
        let resolvedTrackDuration = track.duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let fallbackDuration = (previousTrackID == track.id && previousDuration.isFinite && previousDuration > 0)
            ? previousDuration : 0
        duration = resolvedTrackDuration ?? fallbackDuration
        let initialPosition: Double
        if let target = pendingSeek {
            initialPosition = (duration.isFinite && duration > 0) ? min(target, duration) : target
        } else if let slice = abLoopSlice {
            initialPosition = (duration.isFinite && duration > 0) ? min(slice.startSeconds, duration) : slice.startSeconds
        } else {
            initialPosition = 0
        }
        updatePositionTracking(initialPosition)
        notifyPiPLyricPositionListeners(initialPosition)
        saveStandbySnapshot()

        let speakerBlocked = enforceSpeakerPlaybackGuardBeforePlay()
        if systemIntegrationEnabled && !isInterrupted && !speakerBlocked {
            try? AVAudioSession.sharedInstance().setActive(true)
        }
        wantsToPlay = !speakerBlocked
        isPlaying = false
        guard loadPlayerItem(for: track, generation: gen, allowsAutomaticPlayback: !speakerBlocked) else {
            if let center = systemNowPlayingSession?.session.nowPlayingInfoCenter {
                center.nowPlayingInfo = nil
                MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            }
            return
        }
        // 持久化事件反映播放意图，不依赖 item 是否已开始出声；断流重建沿用原会话，待出声时重置基准。
        if !isStallRebuild {
            if let prepSnap = makePersistenceSnapshot(isActuallyPlaying: false) {
                sendPersistenceEvent(.prepared(prepSnap))
            }
            if !speakerBlocked, let startSnap = makePersistenceSnapshot(isActuallyPlaying: true) {
                sendPersistenceEvent(.started(startSnap))
            }
        }
        persistenceNeedsRestartAfterStop = speakerBlocked
        lastPersistenceTickTimeMs = Self.continuousUptimeMs()

        if speakerBlocked {
            clearSystemNowPlayingForSpeakerGuard()
        } else {
            setupRemoteCommandsIfNeeded()
            // 清除旧曲封面，避免合并 NowPlaying 信息时与新曲错配。
            systemNowPlayingSession?.session.nowPlayingInfoCenter.nowPlayingInfo = nil
            updateNowPlayingInfo()
        }
        loadArtwork(for: track)
    }

    /// 只有当前安装的轨道解析媒体，稳定引用支持签名刷新和过期地址重取。
    private func loadPlayerItem(for track: AudioTrack, generation: Int,
                                allowsAutomaticPlayback: Bool = true,
                                failureMessage: String = "无效的播放地址") -> Bool {
        cancelExternalMediaResolution()
        cancelExternalAudioEffectsPreparation()
        guard track.needsExternalMediaResolution(at: externalMediaNow(), startingPlayback: true) else {
            return installResolvedPlayerItem(for: track, generation: generation,
                                             allowsAutomaticPlayback: allowsAutomaticPlayback,
                                             failureMessage: failureMessage)
        }
        preparePlayerItemReplacement(allowsAutomaticPlayback: allowsAutomaticPlayback)
        migrateAudioCacheProtection(to: nil)
        guard let reference = track.validatedSourceTrackRef else {
            recordPlayerItemLoadFailure("外部音源的轨道身份不匹配")
            return false
        }
        guard let resolver = externalMediaResolver else {
            recordPlayerItemLoadFailure(
                NetworkErrorText.message(for: ExternalSourceError.providerUnavailable, fallback: "音频或视频播放失败，请重试")
            )
            return false
        }
        externalMediaResolutionTask = Task { @MainActor [weak self] in
            do {
                try Task.checkCancellation()
                let media = try await resolver(reference)
                try Task.checkCancellation()
                guard let self, self.externalMediaRequestIsCurrent(track, generation: generation) else { return }
                let resolved = try track.resolvingExternalMedia(media)
                guard !resolved.needsExternalMediaResolution(at: self.externalMediaNow(),
                                                             startingPlayback: false) else {
                    throw ExternalSourceError.signedURLExpired
                }
                self.externalMediaResolutionTask = nil
                self.currentTrack = resolved
                NotificationCenter.default.post(name: Self.currentTrackChangedNotification, object: nil)
                if self.queue.indices.contains(self.currentIndex),
                   self.queue[self.currentIndex].id == track.id,
                   self.queue[self.currentIndex].sourceTrackRef == reference {
                    self.queue[self.currentIndex] = resolved
                }
                // 解析期间的暂停、手动恢复和媒体重置许可必须在安装时再次读取。
                _ = self.installResolvedPlayerItem(for: resolved, generation: generation,
                                                   allowsAutomaticPlayback: self.itemAllowsAutomaticPlayback,
                                                   failureMessage: failureMessage)
            } catch {
                guard !Task.isCancelled, let self,
                      self.externalMediaRequestIsCurrent(track, generation: generation) else { return }
                self.externalMediaResolutionTask = nil
                self.recordPlayerItemLoadFailure(
                    "解析外部音源失败：\(NetworkErrorText.message(for: error, fallback: "音频或视频播放失败，请重试"))"
                )
            }
        }
        return true
    }

    private func externalMediaRequestIsCurrent(_ track: AudioTrack, generation: Int) -> Bool {
        generation == playbackGeneration && currentTrack?.id == track.id
            && currentTrack?.sourceTrackRef == track.sourceTrackRef
    }

    private func cancelExternalMediaResolution() {
        externalMediaResolutionTask?.cancel()
        externalMediaResolutionTask = nil
    }

    private func installResolvedPlayerItem(for track: AudioTrack, generation: Int,
                                            allowsAutomaticPlayback: Bool,
                                            failureMessage: String) -> Bool {
        if audioEffects.settings.isEnabled, canPrepareExternalAudioEffects,
           case .external(let route) = track.mediaRoute, route.kind == .hls {
            return prepareExternalAudioEffects(for: track, generation: generation,
                                               allowsAutomaticPlayback: allowsAutomaticPlayback)
        }
        guard let item = makePlayerItem(for: track, generation: generation) else {
            recordPlayerItemLoadFailure(failureMessage)
            return false
        }
        migrateAudioCacheProtection(to: audioResourceLoader == nil ? nil : AudioCacheKey(track: track))
        installPlayerItem(item, mediaRoute: track.mediaRoute, generation: generation,
                          allowsAutomaticPlayback: allowsAutomaticPlayback)
        probeDurationIfMissing(for: track, generation: generation)
        return true
    }

    private func prepareExternalAudioEffects(for track: AudioTrack, generation: Int,
                                              allowsAutomaticPlayback: Bool) -> Bool {
        guard let reference = track.validatedSourceTrackRef,
              let raw = track.streamUrl, let url = URL(string: raw) else {
            recordPlayerItemLoadFailure("外部音源的轨道身份或地址无效")
            return false
        }
        preparePlayerItemReplacement(allowsAutomaticPlayback: allowsAutomaticPlayback)
        migrateAudioCacheProtection(to: nil)
        externalEffectsPreparation = .preparing(.init(completedSegments: 0, totalSegments: 0, downloadedBytes: 0))
        let revision = itemPreparationRevision
        let trackID = track.id
        let identity = reference.identityKey
        let context = SourceRequestContext(userAgent: track.mediaRoute.userAgent, referer: nil,
                                           additionalHeaders: track.mediaRoute.headers)
        let prepare = externalAudioEffectsPreparer
        externalAudioEffectsPreparationTask = Task { @MainActor [weak self] in
            do {
                let prepared = try await prepare(url, context, identity) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.externalEffectsPreparationIsCurrent(
                            trackID: trackID, identity: identity, generation: generation, revision: revision) else { return }
                        self.externalEffectsPreparation = .preparing(progress)
                    }
                }
                try Task.checkCancellation()
                guard let self else { return }
                guard self.externalEffectsPreparationIsCurrent(
                    trackID: trackID, identity: identity, generation: generation, revision: revision) else {
                    self.repairStrandedExternalEffectsPreparation(generation: generation, revision: revision)
                    return
                }
                guard prepared.sourceIdentity == identity, prepared.url.isFileURL,
                      prepared.duration.isFinite, prepared.duration > 0 else {
                    throw ExternalSourceError.invalidResponse
                }
                self.externalAudioEffectsPreparationTask = nil
                self.duration = prepared.duration
                let asset = AVURLAsset(url: prepared.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                let item = AVPlayerItem(asset: asset)
                self.installPlayerItem(item, mediaRoute: track.mediaRoute, generation: generation,
                                       allowsAutomaticPlayback: self.itemAllowsAutomaticPlayback, preparedAudio: prepared)
            } catch {
                guard !Task.isCancelled, let self else { return }
                guard self.externalEffectsPreparationIsCurrent(
                    trackID: trackID, identity: identity, generation: generation, revision: revision) else {
                    self.repairStrandedExternalEffectsPreparation(generation: generation, revision: revision)
                    return
                }
                self.externalAudioEffectsPreparationTask = nil
                self.failExternalAudioEffectsPreparation(
                    NetworkErrorText.message(for: error, fallback: "音频或视频播放失败，请重试")
                )
            }
        }
        return true
    }

    /// 准备任务因守卫失败退出时的收尾，避免 `externalEffectsPreparation` 滞留 `.preparing`。
    ///
    /// 滞留的后果不只是不下载：`isPreparingExternalAudioEffects` 为真时，周期时间观察器
    /// 会**持续跳过**位置跟踪、缓冲进度、锁屏进度、睡眠到期检查与断点写入。
    ///
    /// 只清理**确实属于本次准备**的残留：若守卫是因为 generation/revision 已推进而失败，
    /// 说明新一轮准备已经接管，这里必须什么都不做。
    private func repairStrandedExternalEffectsPreparation(generation: Int, revision: UInt64) {
        guard generation == playbackGeneration, revision == itemPreparationRevision else { return }
        guard isPreparingExternalAudioEffects else { return }
        externalAudioEffectsPreparationTask = nil
        externalEffectsPreparation = .idle
    }

    private func externalEffectsPreparationIsCurrent(trackID: String, identity: String,
                                                      generation: Int, revision: UInt64) -> Bool {
        externalAudioEffectsPreparationTask != nil
            && generation == playbackGeneration && revision == itemPreparationRevision
            && currentTrack?.id == trackID && currentTrack?.validatedSourceTrackRef?.identityKey == identity
            && audioEffects.settings.isEnabled
    }

    private func cancelExternalAudioEffectsPreparation() {
        externalAudioEffectsPreparationTask?.cancel()
        externalAudioEffectsPreparationTask = nil
        externalEffectsPreparation = .idle
    }

    private func failExternalAudioEffectsPreparation(_ reason: String) {
        preservePositionForEffectsReplacement()
        let message = "准备音效失败：\(reason)"
        itemEffectsState = .failed
        // 这条路径不会再 reconcile；门禁与看门狗必须一起释放，否则 `play()`
        // 会被 `reconcilePlaybackIfReady` 静默拒绝。
        releasePlaybackSeekGate()
        externalEffectsPreparation = .failed(message)
        audioEffects.markFailed(message)
        player.pause()
        isPlaying = false
        error = message
        // 下载失败不改用户最后的播放/暂停意图；明确重试或关闭音效后才继续。
        updateNowPlayingInfoProgress()
    }

    /// 解析失败保留当前引用和待处理位置，用户重试时仍从同一轨道和位置继续。
    private func recordPlayerItemLoadFailure(_ message: String) {
        itemEffectsState = .failed
        audioEffects.markFailed(message)
        migrateAudioCacheProtection(to: nil)
        pauseAfterPlaybackFailure(message)
    }

    func configureExternalMediaResolver(_ resolver: @escaping ExternalMediaResolver) {
        externalMediaResolver = resolver
    }

    func resolveExternalMedia(for reference: SourceTrackRef) async throws -> ResolvedExternalMedia {
        guard let resolver = externalMediaResolver else {
            throw ExternalSourceError.providerUnavailable
        }
        return try await resolver(reference)
    }

    /// 构造本地或网络播放项；可缓存 HTTP 音频使用加载器，其他资源使用原生资产。
    /// 外部音源在 `itemFactory` 之后立即分流，既不进入离线文件分支，也不构造缓存身份。
    private func makePlayerItem(for track: AudioTrack, generation: Int) -> AVPlayerItem? {
        guard track.pendingSourceTrackRef == nil else { return nil }
        if let itemFactory { return itemFactory(track) }
        if case .external(let route) = track.mediaRoute {
            // 待解析轨道在统一安装入口处理；缺少地址时明确失败，不回退 asmr.one。
            guard let rawURL = track.streamUrl, let url = URL(string: rawURL) else {
                error = "无效的播放地址"
                return nil
            }
            return makeNativePlayerItem(for: url,
                                        headers: route.headers,
                                        userAgent: route.userAgent)
        }
        if let sourcePath = track.sourcePath,
           let resolvedPath = LocalAudioPathResolver.resolveExistingPath(sourcePath) {
            let url = URL(fileURLWithPath: resolvedPath)
            // 本地 .opus/.ogg 通过头尾 granule 读取即可精确计时，跳过整轨帧表预扫描以避免起播卡顿。
            let isOggLocal = ["opus", "ogg"].contains(url.pathExtension.lowercased())
            return AVPlayerItem(asset: AVURLAsset(
                url: url,
                options: [AVURLAssetPreferPreciseDurationAndTimingKey: !isOggLocal]
            ))
        }

        guard let rawURL = track.streamUrl, let url = URL(string: rawURL) else { return nil }
        let cacheKey = AudioCacheKey(track: track)
        guard AudioPlaybackRouting.route(
            forStreamURL: url,
            cacheKey: cacheKey,
            cachingEnabled: isAudioCachingEnabled && !track.isVideoAudioTrack,
            mediaRoute: track.mediaRoute) == .customLoader,
            let customURL = AudioCacheResourceLoader.assetURL(
                for: url,
                key: cacheKey,
                generation: generation) else {
            let resolvedContext = Self.resolvedPlaybackRequestContext(for: track)
            return makeNativePlayerItem(for: url,
                                        headers: resolvedContext.headers,
                                        userAgent: resolvedContext.userAgent)
        }

        let loader = makeAudioCacheResourceLoader(
            for: track,
            sourceURL: url,
            cacheKey: cacheKey,
            generation: generation,
            onNativeFallback: { fallbackGeneration, fallbackURL in
                Task { @MainActor [weak self] in
                    guard let self,
                          (self.player.currentItem?.asset as? AVURLAsset)?.url == customURL else { return }
                    self.replaceCurrentItemWithNativeStream(
                        fallbackURL,
                        generation: fallbackGeneration)
                }
            }
        )
        let asset = AVURLAsset(url: customURL)
        asset.resourceLoader.setDelegate(loader, queue: loader.delegateQueue)
        audioResourceLoader = loader
        return AVPlayerItem(asset: asset)
    }

    private func makeAudioCacheResourceLoader(
        for track: AudioTrack,
        sourceURL: URL,
        cacheKey: AudioCacheKey?,
        generation: Int,
        onNativeFallback: @escaping @Sendable (Int, URL) -> Void
    ) -> AudioCacheResourceLoader {
        let resolvedResolver: AudioStreamEndpointResolver
        let requestContext: AudioResourceRequestContext
        if track.mediaRoute.isSelfHosted {
            let resolved = Self.resolvedPlaybackRequestContext(for: track)
            resolvedResolver = .passthrough
            requestContext = AudioResourceRequestContext(
                headers: resolved.headers,
                userAgent: resolved.userAgent,
                bypassProxy: true,
                stripsAuthHeadersOnCrossHostRedirect: true
            )
        } else {
            resolvedResolver = audioStreamResolver
            requestContext = .asmrOne
        }
        // 缓存命中或服务端返回通用二进制 MIME 时，优先由节点格式提示补全类型，避免回落 public.audio。
        let fallbackTitleExtension = (track.title as NSString).pathExtension
        let contentTypeHint = (track.formatHint?.isEmpty == false ? track.formatHint : nil)
            ?? (fallbackTitleExtension.isEmpty ? nil : fallbackTitleExtension)
        return AudioCacheResourceLoader(
            sourceURL: sourceURL,
            cacheKey: cacheKey,
            generation: generation,
            generationGate: audioResourceGenerationGate,
            cacheStore: audioRangeCacheStore,
            resolver: resolvedResolver,
            requestContext: requestContext,
            onNativeFallback: onNativeFallback,
            contentTypeHint: contentTypeHint
        )
    }

    // MARK: - 每个 item 的音效准备与播放门禁

    private enum ItemEffectsState { case idle, preparing, ready, failed }

    /// 同代次回退也会生成新修订号，旧音轨读取不能替换新 item 的图。
    private func installPlayerItem(_ item: AVPlayerItem, mediaRoute: AudioMediaRoute, generation: Int,
                                   allowsAutomaticPlayback: Bool = true,
                                   preparedAudio: HLSAudioPreparation.PreparedAudio? = nil,
                                   standbyEffectsPrepared: Bool = false,
                                   standbyEffectsUnsupportedReason: String? = nil) {
        preparePlayerItemReplacement(allowsAutomaticPlayback: allowsAutomaticPlayback)
        preparedExternalAudio = preparedAudio
        if preparedAudio != nil {
            externalEffectsPreparation = .installing
        }
        item.audioTimePitchAlgorithm = playbackPitchMode.algorithm
        player.insert(item, after: nil)
        observeStatus(of: item, generation: generation)
        observeTimeControl(generation: generation)
        if standbyEffectsPrepared, audioEffects.promoteAttachment(for: item) {
            if preparedAudio != nil { externalEffectsPreparation = .idle }
            itemEffectsState = .ready
            reconcilePlaybackIfReady()
        } else if let reason = standbyEffectsUnsupportedReason {
            audioEffects.markUnsupported(reason)
            itemEffectsState = .ready
            reconcilePlaybackIfReady()
        } else {
            prepareItemEffects(item, mediaRoute: mediaRoute, generation: generation, revision: itemPreparationRevision,
                               requiresPreparedEffects: preparedAudio != nil)
        }
        startEffectDiagnostics()
    }

    /// 解析媒体时也要退役旧 item，避免界面已切轨而上一曲继续发声或回写状态。
    private func preparePlayerItemReplacement(allowsAutomaticPlayback: Bool) {
        unqueueStandbyFromAVQueuePlayer()
        cancelStallWatchdog()
        cancelItemPreparation()
        effectDiagnosticsTask?.cancel()
        effectDiagnosticsTask = nil
        player.pause()
        isPlaying = false
        if let previous = player.currentItem { audioEffects.retireAttachment(for: previous) }
        statusObservation?.invalidate()
        timeControlObservation?.invalidate()
        observedPlayerItem = nil
        itemAllowsAutomaticPlayback = allowsAutomaticPlayback
        reportedSourceFailureItem = nil
        tapSourceFailureWantsToPlay = false
        itemEffectsState = .preparing
        audioEffects.markPreparing()
        player.removeAllItems()
        preparedExternalAudio = nil
        // 缓冲进度来自上一首的 loadedTimeRanges：若不在此归零，换歌后到首次周期观察器
        // 落地前（或准备外源音效跳过周期观察时），进度条会残留上一首的缓冲量。
        bufferedProgress = 0
    }

    private func cancelItemPreparation() {
        itemPreparationRevision &+= 1
        itemPreparationTask?.cancel()
        itemPreparationTask = nil
        cancelExternalAudioEffectsPreparation()
        // 门禁与看门狗一起释放：旧 item 的定位已经无关紧要（修订号也已被推进），
        // 留下看门狗会多持有一个已退役 item，留下门禁会永久拒绝播放。
        releasePlaybackSeekGate()
        if itemEffectsState == .preparing {
            player.currentItem?.asset.cancelLoading()
            itemEffectsState = .idle
        }
    }

    private func preparationIsCurrent(_ item: AVPlayerItem, generation: Int, revision: UInt64) -> Bool {
        generation == playbackGeneration && revision == itemPreparationRevision
            && item === player.currentItem && currentTrack != nil
    }

    /// 不捕获 self 跨越网络 await；取消后 AVFoundation 的迟到结果仍须核对身份。
    private func prepareItemEffects(_ item: AVPlayerItem, mediaRoute: AudioMediaRoute,
                                    generation: Int, revision: UInt64, requiresPreparedEffects: Bool = false) {
        let loadTrack = effectTrackLoader
        let allowsDSP = currentTrack?.supportsAudioEffectsPlayback ?? mediaRoute.supportsAudioEffects
        itemPreparationTask = Task { @MainActor [weak self] in
            let result: AudioEffectTrackLoadResult
            do {
                // 能力属于当前 item 的轨道；缓存自定义 URL 和本地文件不能靠 host 判源。
                if requiresPreparedEffects || allowsDSP {
                    result = try await loadTrack(item)
                } else {
                    result = .unsupported("外部音源暂不支持音效，继续播放原声")
                }
                try Task.checkCancellation()
            } catch {
                guard !Task.isCancelled, let self,
                      self.preparationIsCurrent(item, generation: generation, revision: revision) else { return }
                self.itemPreparationTask = nil
                if requiresPreparedEffects {
                    self.failExternalAudioEffectsPreparation(
                        NetworkErrorText.message(for: error, fallback: "音频或视频播放失败，请重试")
                    )
                    return
                }
                // 音源读取失败继续使用现有网络错误分类，不新增 DSP 重试预算。
                self.playerItemFailed(item, generation: generation, error: error)
                return
            }
            guard let self,
                  self.preparationIsCurrent(item, generation: generation, revision: revision) else { return }
            self.itemPreparationTask = nil
            switch result {
            case .unsupported(let reason):
                if requiresPreparedEffects {
                    self.failExternalAudioEffectsPreparation(reason)
                    return
                }
                self.audioEffects.markUnsupported(reason)
            case .track(let track):
                do {
                    try self.audioEffects.attach(to: item, track: track)
                } catch {
                    self.audioEffectsFailed(
                        item,
                        message: NetworkErrorText.message(for: error, fallback: "音频或视频播放失败，请重试")
                    )
                    return
                }
            }
            if requiresPreparedEffects { self.externalEffectsPreparation = .idle }
            self.itemEffectsState = .ready
            self.reconcilePlaybackIfReady()
        }
    }

    private static func loadEffectTrack(_ item: AVPlayerItem) async throws -> AudioEffectTrackLoadResult {
        if let url = (item.asset as? AVURLAsset)?.url,
           AudioResourceHTTPPolicy.isHLS(contentType: nil, url: url) {
            return .unsupported("HLS 流无法直接应用音效")
        }
        // 用 AVFoundation 的资产能力判断无扩展名或重定向后的流，不额外发网络探测。
        guard try await item.asset.load(.isComposable) else {
            return .unsupported("当前音源不支持音频混音")
        }
        let tracks = try await item.asset.loadTracks(withMediaType: .audio)
        guard tracks.count == 1, let track = tracks.first else {
            return .unsupported(tracks.isEmpty ? "未找到可处理的音轨" : "多音轨音源暂不支持音效")
        }
        return .track(track)
    }

    /// 装配完成即可启动；不能等待 processCount>0，否则 play 与 Tap 互相等待。
    private func reconcilePlaybackIfReady() {
        guard !checkSleepDeadline() else { return }
        guard let item = player.currentItem, item.status == .readyToPlay,
              itemEffectsState == .ready else { return }
        if pendingSeek != nil || mediaResetPendingSeek != nil || pendingABLoopSlice != nil {
            let hadPendingSeek = pendingSeek != nil || mediaResetPendingSeek != nil
            applyPendingSeek(for: item, generation: playbackGeneration)
            if hadPendingSeek { return }
        }
        guard pendingPlaybackSeekRevision == nil else { return }
        guard wantsToPlay, !isInterrupted, itemAllowsAutomaticPlayback else {
            player.pause()
            return
        }
        if enforceSpeakerPlaybackGuardBeforePlay() {
            return
        }
        setupRemoteCommandsIfNeeded()
        player.play()
        player.rate = speed
        systemNowPlayingSession?.activateIfPossible()
    }

    private func startEffectDiagnostics() {
        effectDiagnosticsTask?.cancel()
        effectDiagnosticsTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 250_000_000) }
                catch { return }
                guard let self, let item = self.player.currentItem else { return }
                guard self.itemEffectsState == .ready else { continue }
                self.audioEffects.refreshDiagnostics(for: item)
                if case .failed(let message) = self.audioEffects.availability {
                    self.audioEffectsFailed(item, sourceError: self.audioEffects.diagnostics.sourceError,
                                            message: message)
                }
            }
        }
    }

    func audioEffectsFailed(_ item: AVPlayerItem, sourceError: Int32 = 0, message: String) {
        guard item === player.currentItem, itemEffectsState != .failed else { return }
        if preparedExternalAudio != nil {
            failExternalAudioEffectsPreparation(message)
            return
        }
        var failureMessage = message
        if sourceError != 0 {
            let underlying = item.error ?? item.errorLog()?.events.last.flatMap { event -> Error? in
                guard !event.errorDomain.isEmpty else { return nil }
                return NSError(domain: event.errorDomain, code: event.errorStatusCode,
                               userInfo: [NSLocalizedDescriptionKey: message])
            }
            if let underlying, PlaybackRecoveryPolicy.classify(error: underlying) != .unknown {
                // 取源错误已有可靠 domain 时立即走同一恢复入口，不等待可能永不到达的 KVO。
                playerItemFailed(item, generation: playbackGeneration, error: underlying)
                return
            }
            if let underlying {
                failureMessage = NetworkErrorText.message(for: underlying, fallback: "音频或视频播放失败，请重试")
            }
            // 裸 OSStatus 不等于 URLError；保留意图供稍后带具体原因的 item 失败复用。
            tapSourceFailureWantsToPlay = wantsToPlay
        }
        itemEffectsState = .failed
        // 失败路径不再 reconcile，门禁必须连看门狗一起释放（见 releasePlaybackSeekGate）。
        releasePlaybackSeekGate()
        pauseAfterPlaybackFailure("音效处理失败：\(failureMessage)")
        audioEffects.markFailed(failureMessage)
    }

    private func settlePlayingTail() {
        guard isPlaying, let snapshot = makePersistenceSnapshot(isActuallyPlaying: true) else { return }
        sendPersistenceEvent(.tick(snapshot))
    }

    private func pauseAfterPlaybackFailure(_ message: String) {
        settlePlayingTail()
        player.pause()
        isPlaying = false
        wantsToPlay = false
        error = message
        updateNowPlayingInfoProgress()
    }

    /// 启用 Range 缓存并注入存储、流端点解析器和可选的维护协调器。
    /// 未提供维护协调器时缓存仍可读写，但不会触发清理或保护当前缓存 key。
    @MainActor
    func configureAudioCache(store: any AudioRangeCacheStore,
                            resolver: AudioStreamEndpointResolver = .default,
                            maintenance: AudioCacheMaintenance? = nil) {
        // 先释放旧缓存保护；已提交的迁移会持有维护器直至完成。
        protectionCoordinator?.migrate(to: nil)
        audioRangeCacheStore = store
        audioStreamResolver = resolver
        audioCacheMaintenance = maintenance
        protectionCoordinator = maintenance.map { AudioCacheProtectionCoordinator(maintenance: $0) }
        isAudioCachingEnabled = true
    }

    // MARK: - 缓存维护与运行时保护

    private func migrateAudioCacheProtection(to newKey: AudioCacheKey?) {
        protectionCoordinator?.migrate(to: newKey)
    }

    private func triggerAudioCacheMaintenance(_ trigger: AudioCacheMaintenanceTrigger) {
        let maintenance = audioCacheMaintenance
        guard maintenance != nil else { return }
        Task { @MainActor in
            maintenance?.trigger(trigger)
        }
    }

    /// 返回原生播放项所需请求头与 User-Agent；对自建流及旧待命快照统一按 URL 匹配实时鉴权头，
    /// 即使处于冷启动恢复或已切回主站/外源浏览状态，也能保证常驻播放与切曲不报 401。
    private static func resolvedPlaybackRequestContext(for track: AudioTrack) -> (headers: [String: String], userAgent: String) {
        var headers = track.mediaRoute.headers
        var userAgent = track.mediaRoute.userAgent
        if !track.mediaRoute.isLocal && !track.mediaRoute.isExternal {
            if track.mediaRoute.isSelfHosted, let serverID = track.selfHostedServerID {
                if let matched = SelfHostedServerStore.shared.routeOverride(forServerID: serverID) {
                    headers = matched.additionalHeaders
                }
                userAgent = "Neiro"
            } else {
                let candidateURL = track.streamUrl.flatMap(URL.init(string:)) ?? track.artworkUrl.flatMap(URL.init(string:))
                if let matched = SelfHostedServerStore.shared.routeOverride(forURL: candidateURL) {
                    let matchedHeaders = matched.additionalHeaders
                    if !matchedHeaders.isEmpty || headers.isEmpty || !track.mediaRoute.isSelfHosted {
                        headers = matchedHeaders
                    }
                    userAgent = "Neiro"
                } else if track.mediaRoute.isSelfHosted,
                          headers.isEmpty,
                          let liveHeaders = SelfHostedServerStore.shared.currentRouteOverride?.additionalHeaders {
                    headers = liveHeaders
                }
            }
        }
        return (headers, userAgent)
    }

    /// 构造附带服务端所需请求头的原生 HTTP/HLS 播放项。
    /// 请求头必填：asmr.one 与外部音源各自提供自己的来源信息，不互相借用。
    private func makeNativePlayerItem(for url: URL,
                                      headers: [String: String],
                                      userAgent: String) -> AVPlayerItem {
        let customHeaders = headers.filter { $0.key.caseInsensitiveCompare("User-Agent") != .orderedSame }
        var options: [String: Any] = [AVURLAssetHTTPUserAgentKey: userAgent]
        if !customHeaders.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = customHeaders
        }
        let asset = AVURLAsset(url: url, options: options)
        return AVPlayerItem(asset: asset)
    }

    private func cancelDurationProbeAndAuthoritativeState() {
        durationProbeTask?.cancel()
        durationProbeTask = nil
        authoritativeDurationState = nil
    }

    private func authoritativeDuration(for track: AudioTrack, generation: Int) -> TimeInterval? {
        if let state = authoritativeDurationState,
           state.generation == generation,
           state.trackID == track.id,
           state.duration.isFinite, state.duration > 0 {
            return state.duration
        }
        return track.duration.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
    }

    private func recordAuthoritativeDuration(_ seconds: TimeInterval, for track: AudioTrack, generation: Int) {
        guard seconds.isFinite, seconds > 0 else { return }
        authoritativeDurationState = (generation: generation, trackID: track.id, duration: seconds)
    }

    /// 当 Ogg/Opus 音轨缺乏预置时长时，仅拉取头尾字节补充精确时长，不阻塞首帧出声。
    private func probeDurationIfMissing(for track: AudioTrack, generation: Int) {
        guard generation == playbackGeneration, currentTrack?.id == track.id else { return }
        guard (track.duration ?? 0) <= 0, PlaybackDurationPolicy.isOggAudioTrack(track) else { return }

        if let sourcePath = track.sourcePath,
           let resolvedPath = LocalAudioPathResolver.resolveExistingPath(sourcePath) {
            if let localDuration = ExternalAudioDurationParser.probeLocalFileDuration(at: URL(fileURLWithPath: resolvedPath)),
               localDuration.isFinite, localDuration > 0 {
                recordAuthoritativeDuration(localDuration, for: track, generation: generation)
                duration = localDuration
            }
            return
        }

        guard let rawURL = track.streamUrl,
              let url = URL(string: rawURL),
              url.scheme?.lowercased() == "https" else {
            return
        }
        guard streamingDurationProber != nil || itemFactory == nil else { return }

        let ext = PlaybackDurationPolicy.inferredAudioExtension(for: track)
        let resolvedContext = Self.resolvedPlaybackRequestContext(for: track)
        var headers = resolvedContext.headers
        if !headers.keys.contains(where: { $0.caseInsensitiveCompare("User-Agent") == .orderedSame }) {
            headers["User-Agent"] = resolvedContext.userAgent
        }
        let isSelfHosted = track.mediaRoute.isSelfHosted
        let prober = streamingDurationProber
        let trackID = track.id

        durationProbeTask?.cancel()
        durationProbeTask = Task { @MainActor [weak self] in
            let probed: Double?
            if let prober {
                probed = await prober(url, ext, headers, isSelfHosted)
            } else {
                let session = (try? AppNetworkSessions.shared.current(
                    AppNetworkSessions.defaultSession,
                    bypassProxy: isSelfHosted
                )) ?? AppNetworkSessions.defaultSession
                probed = await ExternalAudioDurationParser.probeDuration(
                    for: url,
                    fileExtension: ext,
                    fileSize: nil,
                    headers: headers,
                    session: session
                )
            }
            guard !Task.isCancelled,
                  let self,
                  generation == self.playbackGeneration,
                  self.currentTrack?.id == trackID,
                  let currentTrack = self.currentTrack else {
                return
            }
            self.durationProbeTask = nil
            guard let probed, probed.isFinite, probed > 0 else { return }
            self.recordAuthoritativeDuration(probed, for: currentTrack, generation: generation)
            if abs(self.duration - probed) > 0.001 {
                self.duration = probed
                self.updateNowPlayingInfo()
            }
        }
    }

    /// 观察 item 就绪与失败状态，包括降级后的原生资产；代次和 item identity 守卫会丢弃迟到回调。
    private func observeStatus(of item: AVPlayerItem, generation: Int) {
        observedPlayerItem = item
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            // KVO 可能在后台线程触发，切回主线程更新状态。
            DispatchQueue.main.async {
                guard let self else { return }
                guard generation == self.playbackGeneration else { return }
                guard observed === self.player.currentItem else { return }
                switch observed.status {
                case .readyToPlay:
                    let d = observed.duration.seconds
                    if let track = self.currentTrack {
                        let resolved = PlaybackDurationPolicy.resolvedDuration(
                            for: track,
                            authoritativeDuration: self.authoritativeDuration(for: track, generation: generation),
                            observedItemDuration: d
                        )
                        if resolved.isFinite, resolved > 0, abs(self.duration - resolved) > 0.001 {
                            self.duration = resolved
                            self.updateNowPlayingInfo()
                        }
                    } else if d.isFinite, d > 0 {
                        self.duration = d
                        self.updateNowPlayingInfo()
                    }
                    self.reconcilePlaybackIfReady()
                case .failed:
                    // 失败不按自然结束处理；先保存原播放意图，供恢复策略判断。
                    self.playerItemFailed(observed, generation: generation, error: observed.error)
                default:
                    break
                }
            }
        }
    }

    /// ready 回调的唯一延迟定位入口；内部恢复不得重新打开失败重试窗口。
    func applyPendingSeek(for item: AVPlayerItem, generation: Int) {
        guard generation == playbackGeneration, item === player.currentItem,
              item.status == .readyToPlay, itemEffectsState == .ready else { return }
        if let resetSeek = mediaResetPendingSeek {
            mediaResetPendingSeek = nil
            if MediaResetSeekGate.shouldConsume(seekGeneration: resetSeek.generation, currentGeneration: generation) {
                applyMediaResetSeek(to: resetSeek.position)
            }
        } else if let pending = pendingSeek {
            pendingSeek = nil
            seek(to: pending, source: .restoration, shouldCalibrateABLoop: true)
            if let slice = pendingABLoopSlice {
                pendingABLoopSlice = nil
                setABLoop(slice: slice, restartAtStart: false)
            }
        } else if let slice = pendingABLoopSlice {
            pendingABLoopSlice = nil
            setABLoop(slice: slice, restartAtStart: false)
        }
    }

    /// 处理 item 失败事件，并以相同的 item identity 与播放代次守卫拒绝过期回调。
    func playerItemFailed(_ item: AVPlayerItem, generation: Int, error underlyingError: Error?) {
        guard generation == playbackGeneration, item === player.currentItem else { return }
        // 音轨读取和 item KVO 可能同时报告同一次源失败，只消耗一次恢复预算。
        guard item !== reportedSourceFailureItem else { return }
        reportedSourceFailureItem = item
        if preparedExternalAudio != nil {
            // 取消会清除进行中的 seek 标记，先固定用户最新目标。
            preservePositionForEffectsReplacement()
            cancelItemPreparation()
            let failureText = underlyingError.map {
                NetworkErrorText.message(for: $0, fallback: "音频或视频播放失败，请重试")
            } ?? "音频缓存无法播放"
            failExternalAudioEffectsPreparation(failureText)
            return
        }
        let failedWantsToPlay = wantsToPlay || tapSourceFailureWantsToPlay
        tapSourceFailureWantsToPlay = false
        cancelItemPreparation()
        itemEffectsState = .failed
        pendingSeek = nil
        mediaResetPendingSeek = nil
        let failureText = underlyingError.map {
            NetworkErrorText.message(for: $0, fallback: "音频或视频播放失败，请重试")
        } ?? "播放失败"
        pauseAfterPlaybackFailure(failureText)
        audioEffects.markFailed(error ?? "音源读取失败")
        handlePlaybackFailure(underlyingError: underlyingError,
                              failedGeneration: generation,
                              failedWantsToPlay: failedWantsToPlay)
    }

    /// 以 AVPlayer 的时间控制状态同步实际播放状态，并拒绝已替换 item 的迟到回调。
    private func observeTimeControl(generation: Int) {
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                guard generation == self.playbackGeneration else { return }
                guard self.player.currentItem != nil else { return }
                let decision = PlaybackStateDecision.resolve(timeControlStatus: self.player.timeControlStatus)
                let wasPlaying = self.isPlaying
                if wasPlaying && !decision.isActuallyPlaying {
                    self.flushExternalOrFileTreePlayback(wasPlayingInterval: true, willContinuePlaying: false)
                    if let snap = self.makePersistenceSnapshot(isActuallyPlaying: true) {
                        self.sendPersistenceEvent(.tick(snap))
                    }
                }
                if !wasPlaying && decision.isActuallyPlaying {
                    self.flushExternalOrFileTreePlayback(wasPlayingInterval: false, willContinuePlaying: true, startedNow: true)
                    if let snap = self.makePersistenceSnapshot(isActuallyPlaying: false) {
                        self.sendPersistenceEvent(.seekCommitted(snap))
                    }
                    self.lastPersistenceTickTimeMs = Self.continuousUptimeMs()
                }
                switch decision {
                case .playing:
                    self.cancelStallWatchdog()
                    self.stallRebuildCount = 0
                    self.isPlaying = true
                    self.error = nil
                case .paused:
                    self.cancelStallWatchdog()
                    self.isPlaying = false
                case .waiting:
                    // 缓冲期间未实际出声，但仍保留播放意图，不发送暂停事件或自动切歌。
                    self.isPlaying = false
                    if let currentItem = self.player.currentItem {
                        self.scheduleStallWatchdogIfNeeded(for: currentItem, generation: generation)
                    }
                }
                self.updateNowPlayingInfoProgress()
            }
        }
    }

    private func cancelStallWatchdog() {
        stallWatchdogTask?.cancel()
        stallWatchdogTask = nil
    }

    private func scheduleStallWatchdogIfNeeded(for item: AVPlayerItem, generation: Int) {
        guard wantsToPlay, !isInterrupted, itemEffectsState == .ready,
              let track = currentTrack, !track.mediaRoute.isLocal, track.sourcePath == nil,
              stallRebuildCount < Self.maxStallRebuilds else { return }
        stallWatchdogTask?.cancel()
        let delay = track.mediaRoute.isSelfHosted
            ? max(stallWatchdogDelayNanoseconds, 12_000_000_000)
            : stallWatchdogDelayNanoseconds
        let sleep = recoverySleep
        stallWatchdogTask = Task { [weak self] in
            do {
                try await sleep(delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                self?.handleRemoteStallRebuild(expectedItem: item, generation: generation, requireNotPlaying: true)
            }
        }
    }

    /// 长时间暂停或来电后底层 HTTP 连接可能静默断开；在有限次预算内按原位置重建流连接。
    private func handleRemoteStallRebuild(expectedItem: AVPlayerItem, generation: Int, requireNotPlaying: Bool) {
        cancelStallWatchdog()
        guard playbackGeneration == generation,
              player.currentItem === expectedItem,
              wantsToPlay, !isInterrupted,
              (!requireNotPlaying || !isPlaying),
              itemEffectsState == .ready,
              pendingSeek == nil, mediaResetPendingSeek == nil,
              pendingPlaybackSeekRevision == nil,
              let track = currentTrack,
              !track.mediaRoute.isLocal, track.sourcePath == nil,
              queue.indices.contains(currentIndex),
              stallRebuildCount < Self.maxStallRebuilds else {
            return
        }
        stallRebuildCount += 1
        let liveSeconds = authoritativePlaybackTime
        let resumePos = liveSeconds > 0 ? liveSeconds : position
        isStallRebuild = true
        defer { isStallRebuild = false }
        loadAndPlay(at: currentIndex, seekTo: resumePos, preservingSleepTimer: true)
    }

    /// 不支持 Range 或 HLS 时切换为原生资产，保留曲目与 session。
    /// 恢复位置优先使用待处理 seek，否则取当前播放时间，交由新 item 就绪后消费。
    func replaceCurrentItemWithNativeStream(_ url: URL, generation: Int) {
        guard generation == playbackGeneration, let track = currentTrack else { return }
        settlePlayingTail()
        // 原生降级替换 item 后，旧时间线的 A-B 观察器已失效，需清除区间。
        clearABLoopState()
        // item 切换时 timeControl 可能短暂非 playing；按用户意图决定是否续播。
        // 刚从 0 秒起播就因 200 OK 不支持 Range 降级为原生流时，不得注入 0 秒待定位寻址，否则不支持 seek 的流会卡在定位门禁而跳过周期持久化。
        let liveSeconds = player.currentTime().seconds
        let explicitPending = pendingSeek ?? mediaResetPendingSeek?.position
        let resumePosition = explicitPending ?? ((liveSeconds.isFinite && liveSeconds > 0.5) ? liveSeconds : nil)
        if let resumePosition {
            if mediaResetPendingSeek != nil {
                mediaResetPendingSeek = (position: resumePosition, generation: generation)
                pendingSeek = nil
            } else {
                pendingSeek = resumePosition
            }
        } else {
            pendingSeek = nil
            mediaResetPendingSeek = nil
        }
        audioResourceLoader?.cancel()
        audioResourceLoader = nil
        // 降级不是播放失败，保留失败预算；递增 token 使旧重建请求失效。
        cancelPendingRecovery(.keep)
        // 原生资产不读取缓存，释放当前 key 的运行时保护。
        migrateAudioCacheProtection(to: nil)

        let resolvedContext = Self.resolvedPlaybackRequestContext(for: track)
        let item = makeNativePlayerItem(for: url,
                                        headers: resolvedContext.headers,
                                        userAgent: resolvedContext.userAgent)
        error = nil
        installPlayerItem(item, mediaRoute: track.mediaRoute, generation: generation,
                          allowsAutomaticPlayback: itemAllowsAutomaticPlayback)
        updateNowPlayingInfoProgress()
    }

    // MARK: - 网络恢复

    /// 仅在失败前仍有播放意图且具备缓存身份时评估自动恢复；否则保留可重试错误。
    /// 符合策略预算时安排延迟重建，执行前再次核对播放代次和曲目身份。
    private func handlePlaybackFailure(underlyingError: Error?,
                                       failedGeneration: Int,
                                       failedWantsToPlay: Bool) {
        guard failedWantsToPlay, !isInterrupted, failedGeneration == playbackGeneration else { return }
        guard let underlyingError,
              let track = currentTrack,
              let trackKey = AudioCacheKey(track: track) else { return }

        let request = PlaybackRecoveryRequest(
            trackKey: trackKey,
            trackID: track.id,
            position: position,
            wantsToPlay: failedWantsToPlay,
            generationSnapshot: failedGeneration)

        let decision = recoveryPolicy.evaluate(
            request: request, error: underlyingError, clock: recoveryClock)

        switch decision {
        case .giveUp:
            return
        case .scheduleRebuild(_, let delaySeconds):
            scheduleRecoveryRebuild(request: request, delaySeconds: delaySeconds)
        }
    }

    /// 安排一次可取消的延迟重建；执行前核对请求 token、播放代次和曲目身份。
    private func scheduleRecoveryRebuild(request: PlaybackRecoveryRequest, delaySeconds: TimeInterval) {
        recoveryTask?.cancel()
        recoveryToken &+= 1
        let myToken = recoveryToken
        let safeNanos = Self.recoveryDelayNanoseconds(delaySeconds)
        let sleep = recoverySleep
        recoveryTask = Task { [weak self] in
            do {
                try await sleep(safeNanos)
            } catch {
                return
            }
            if Task.isCancelled { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.performRecoveryRebuildIfStillValid(request: request, token: myToken)
            }
        }
    }

    /// 将正延迟转换为纳秒；非有限值返回零，可表示但超过 UInt64 范围时饱和。
    nonisolated static func recoveryDelayNanoseconds(_ delaySeconds: TimeInterval) -> UInt64 {
        guard delaySeconds.isFinite, delaySeconds > 0 else { return 0 }
        let nanosDouble = delaySeconds * 1_000_000_000
        guard nanosDouble.isFinite, nanosDouble > 0 else { return 0 }
        if nanosDouble >= Double(UInt64.max) { return UInt64.max }
        return UInt64(nanosDouble.rounded())
    }

    /// 仅当 token、播放代次、曲目 ID、缓存键和队列索引仍匹配时执行重建。
    /// 播放意图不作守卫：失败处理会清除它，用户操作则通过 token 使请求失效。
    private func performRecoveryRebuildIfStillValid(request: PlaybackRecoveryRequest, token: UInt64) {
        guard !isInterrupted else { return }
        let currentTrack = self.currentTrack
        let input = RecoveryRebuildGuard.Input(
            scheduledToken: token,
            currentToken: recoveryToken,
            generationSnapshot: request.generationSnapshot,
            currentGeneration: playbackGeneration,
            trackID: request.trackID,
            currentTrackID: currentTrack?.id,
            trackKey: request.trackKey,
            currentTrackKey: currentTrack.flatMap { AudioCacheKey(track: $0) },
            queueIndexValid: queue.indices.contains(currentIndex))
        guard RecoveryRebuildGuard.shouldRebuild(input) else {
            // 仅清理仍属于本次请求的任务，避免误清新调度的任务。
            if token == recoveryToken { recoveryTask = nil }
            return
        }
        rebuildForRecovery(request: request)
    }

    /// 复用 loadAndPlay 重建当前 item，保留恢复位置、播放意图与失败预算。
    /// 重建会推进播放代次；同一失败窗口内再次失败时不安排第二次重建。
    private func rebuildForRecovery(request: PlaybackRecoveryRequest) {
        isRecoveryRebuild = true
        defer { isRecoveryRebuild = false }
        recoveryTask = nil
        loadAndPlay(at: currentIndex, seekTo: request.position, preservingSleepTimer: true)
    }

    /// 用户操作后的恢复策略处理方式。
    enum RecoveryPolicyAction {
        /// 仅取消任务，保留失败窗口状态。
        case keep
        /// 取消任务并重置失败窗口，供新的用户意图重试。
        case reset
        /// 取消任务并抑制自动重建，直到策略显式重置。
        case cancel
    }

    /// 取消待执行的自动重建，并按指定动作保留、重置或抑制失败策略。
    private func cancelPendingRecovery(_ policyAction: RecoveryPolicyAction) {
        recoveryToken &+= 1
        recoveryTask?.cancel()
        recoveryTask = nil
        switch policyAction {
        case .keep:
            break
        case .reset:
            tapSourceFailureWantsToPlay = false
            recoveryPolicy.reset()
        case .cancel:
            tapSourceFailureWantsToPlay = false
            recoveryPolicy.cancel()
        }
    }

    // MARK: - 随机索引

    /// 返回一个不等于 `excluding` 的随机索引；队列只有一首时返回 0。
    private func randomIndex(excluding excluded: Int) -> Int {
        guard queue.count > 1 else { return 0 }
        let candidates = (0..<queue.count).filter { $0 != excluded }
        return candidates.randomElement() ?? excluded
    }

    private func clampIndex(_ index: Int, in collection: [AudioTrack]) -> Int {
        guard !collection.isEmpty else { return 0 }
        return min(max(0, index), collection.count - 1)
    }

    // MARK: - 锁屏遥控

    /// 注册锁屏遥控命令，并保存 target 以供释放时移除。
    private func setupRemoteCommandsIfNeeded() {
        guard let center = systemNowPlayingSession?.session.remoteCommandCenter else { return }
        refreshRemoteCommandAvailability()
        guard !didSetupRemoteCommands else { return }
        didSetupRemoteCommands = true
        registerRemoteCommand(center.playCommand, action: .play)
        registerRemoteCommand(center.pauseCommand, action: .pause)
        registerRemoteCommand(center.nextTrackCommand, action: .nextTrack)
        registerRemoteCommand(center.previousTrackCommand, action: .previousTrack)
        registerRemoteCommand(center.skipForwardCommand, action: .skipForward)
        registerRemoteCommand(center.skipBackwardCommand, action: .skipBackward)
        remoteCommandTargets.append((center.changePlaybackPositionCommand, center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self,
                  let posEvent = event as? MPChangePlaybackPositionCommandEvent,
                  posEvent.positionTime.isFinite, posEvent.positionTime >= 0
            else { return .commandFailed }
            let position = posEvent.positionTime
            Task { @MainActor in self.dispatchSystemRemoteCommand(.changePosition(position)) }
            return .success
        }))
    }

    private func registerRemoteCommand(_ command: MPRemoteCommand, action: SystemRemotePlaybackCommand) {
        remoteCommandTargets.append((command, command.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor in self.dispatchSystemRemoteCommand(action) }
            return .success
        }))
    }

    private func refreshRemoteCommandAvailability() {
        guard let center = systemNowPlayingSession?.session.remoteCommandCenter else { return }
        let enabled = currentTrack != nil && !isSpeakerOutputCurrentlyBlocked
        let commands: [MPRemoteCommand] = [center.playCommand, center.pauseCommand, center.nextTrackCommand,
            center.previousTrackCommand, center.skipForwardCommand, center.skipBackwardCommand,
            center.changePlaybackPositionCommand]
        commands.forEach { $0.isEnabled = enabled }
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.preferredIntervals = [15]
    }

    /// 原生远控与界面操作共用播放、暂停和定位入口，不按来源建立另一套状态。
    @discardableResult
    func dispatchSystemRemoteCommand(_ command: SystemRemotePlaybackCommand) -> MPRemoteCommandHandlerStatus {
        guard currentTrack != nil else { return .noSuchContent }
        switch command {
        case .play: play()
        case .pause: pause()
        case .nextTrack: playNext()
        case .previousTrack: playPrevious()
        case .skipForward: skip(by: 15)
        case .skipBackward: skip(by: -15)
        case .changePosition(let seconds):
            guard seconds.isFinite, seconds >= 0 else { return .commandFailed }
            seek(to: seconds)
        }
        return .success
    }

    // MARK: - NowPlayingInfo 与锁屏伪装
    static let lockScreenDisguiseStorageKey = "neiro.privacy.disguiseLockScreen"
    private(set) var isLockScreenDisguised: Bool = UserDefaults.standard.bool(forKey: "neiro.privacy.disguiseLockScreen")
    @ObservationIgnored private var currentDecodedArtworkImage: (trackID: String, image: UIImage)?
    @ObservationIgnored private var cachedDisguiseCustomCover: UIImage?
    @ObservationIgnored private var didLoadDisguiseCustomCover = false

    func setLockScreenDisguised(_ enabled: Bool) {
        guard isLockScreenDisguised != enabled else { return }
        isLockScreenDisguised = enabled
        UserDefaults.standard.set(enabled, forKey: Self.lockScreenDisguiseStorageKey)
        refreshNowPlayingDisguiseState()
    }

    func triggerDisguiseRefresh() {
        isLockScreenDisguised = UserDefaults.standard.bool(forKey: Self.lockScreenDisguiseStorageKey)
        cachedDisguiseCustomCover = DisguiseCoverStore.loadCustomCover()
        didLoadDisguiseCustomCover = true
        refreshNowPlayingDisguiseState()
    }

    static let currentTrackChangedNotification = Notification.Name("neiro.player.currentTrackChanged")

    private var effectiveDisguiseArtwork: UIImage {
        if !didLoadDisguiseCustomCover {
            didLoadDisguiseCustomCover = true
            cachedDisguiseCustomCover = DisguiseCoverStore.loadCustomCover()
        }
        return cachedDisguiseCustomCover ?? NowPlayingCoordinator.defaultDisguisedLockScreenArtwork
    }

    static var disguisedLockScreenArtwork: UIImage {
        NowPlayingCoordinator.disguisedLockScreenArtwork
    }

    private func shouldDisguiseNowPlaying(for _: AudioTrack) -> Bool {
        isLockScreenDisguised
    }

    private func refreshNowPlayingDisguiseState() {
        guard let track = currentTrack else { return }
        if isSpeakerOutputCurrentlyBlocked {
            clearSystemNowPlayingForSpeakerGuard()
            return
        }
        updateNowPlayingInfo()
        if shouldDisguiseNowPlaying(for: track) {
            NowPlayingCoordinator.shared.publishArtwork(image: effectiveDisguiseArtwork, session: systemNowPlayingSession)
        } else if let fallback = nonDisguisedTrackArtwork(for: track) {
            NowPlayingCoordinator.shared.publishArtwork(image: fallback, session: systemNowPlayingSession)
        }
    }

    private func nonDisguisedTrackArtwork(for track: AudioTrack) -> UIImage? {
        if let cached = currentDecodedArtworkImage, cached.trackID == track.id {
            return cached.image
        }
        guard (track.artworkUrl?.isEmpty ?? true),
              track.mediaRoute.isExternal || track.mediaRoute.isSelfHosted || track.sourceMount != nil else {
            return nil
        }
        return ExternalFallbackArtwork.image(for: track)
    }

    /// 更新锁屏播放信息；合并现有封面，避免 item 就绪时丢失 artwork。
    private func updateNowPlayingInfo() {
        guard let track = currentTrack else {
            NowPlayingCoordinator.shared.publish(
                track: nil,
                duration: 0,
                isPlaying: false,
                speed: speed,
                elapsedTime: 0,
                isDisguised: false,
                artworkImage: nil,
                session: systemNowPlayingSession
            )
            return
        }
        if isSpeakerOutputCurrentlyBlocked {
            clearSystemNowPlayingForSpeakerGuard()
            return
        }

        let isDisguised = shouldDisguiseNowPlaying(for: track)
        let artwork: UIImage? = isDisguised
            ? effectiveDisguiseArtwork
            : nonDisguisedTrackArtwork(for: track)

        NowPlayingCoordinator.shared.publish(
            track: track,
            duration: duration,
            isPlaying: isPlaying,
            speed: speed,
            elapsedTime: nowPlayingElapsedTime,
            isDisguised: isDisguised,
            artworkImage: artwork,
            session: systemNowPlayingSession
        )
    }

    /// 仅更新进度与倍速，不覆盖已加载的封面。
    private func updateNowPlayingInfoProgress() {
        guard currentTrack != nil else { return }
        if isSpeakerOutputCurrentlyBlocked {
            clearSystemNowPlayingForSpeakerGuard()
            return
        }
        NowPlayingCoordinator.shared.publishProgress(
            elapsedTime: nowPlayingElapsedTime,
            isPlaying: isPlaying,
            speed: speed,
            session: systemNowPlayingSession
        )
    }

    private var nowPlayingElapsedTime: Double {
        // 定位门禁持有中、或看门狗已释放但真实结果未到达时，实时时间尚未跳到目标，
        // 用它会让锁屏进度短暂回跳；此时 `position` 就是定位目标。
        guard pendingSeek == nil, pendingPlaybackSeekRevision == nil,
              !awaitsReleasedSeekConfirmation,
              player.currentItem?.status == .readyToPlay else { return position }
        return authoritativePlaybackTime
    }

    /// 通过共享图片会话加载锁屏封面；失败不影响播放，迟到结果须匹配曲目与加载代次。
    private func loadArtwork(for track: AudioTrack) {
        // 没有封面地址就没有花色可取：先清空，避免进度条继续用上一首封面的颜色。
        // 这一句留在 `systemIntegrationEnabled` 之前，取色与锁屏集成无关。
        if track.artworkUrl?.isEmpty ?? true { playedPalette = .empty }
        guard systemIntegrationEnabled else { return }
        guard let artworkUrlString = track.artworkUrl,
              let url = URL(string: artworkUrlString)
        else { return }
        let artGen = artworkGeneration
        let trackID = track.id
        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            do {
                let context = track.liveImageRequestContext
                let data: Data
                if let cached = await ImageDiskCache.shared.read(url, sourceContext: context) {
                    data = cached
                } else {
                    let writeEpoch = await ImageDiskCache.shared.currentWriteEpoch()
                    let req = ImageLoader.makeImageRequest(url, sourceContext: context)
                    let fetched = try await ImageLoader.imageData(for: req, session: ImageLoader.imageSession)
                    try Task.checkCancellation()
                    await ImageDiskCache.shared.write(url, data: fetched, expectedEpoch: writeEpoch,
                                                      sourceContext: context)
                    data = fetched
                }
                try Task.checkCancellation()
                let decodeRequest = ImageDecodeRequest(url: url, pointSize: CGSize(width: 600, height: 600),
                                                       scale: 2, mode: .fit, sourceContext: context)
                guard let image = await ImageDecoder.shared.decode(data, request: decodeRequest) else { return }
                try Task.checkCancellation()
                await MainActor.run { [weak self] in
                    guard let self,
                          self.artworkGeneration == artGen,
                          self.currentTrack?.id == trackID
                    else { return }
                    // 已播放段花色与锁屏封面共用这次加载：不新增下载，也不新增第二份缓存。
                    self.loadPlayedPalette(from: image, request: decodeRequest, trackID: trackID)
                    self.currentDecodedArtworkImage = (trackID, image)
                    if !self.isSpeakerOutputCurrentlyBlocked {
                        let shouldDisguise = self.shouldDisguiseNowPlaying(for: track)
                        let displayImage = shouldDisguise ? self.effectiveDisguiseArtwork : image
                        NowPlayingCoordinator.shared.publishArtwork(image: displayImage, session: self.systemNowPlayingSession)
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                // 封面加载失败不影响播放；同时清空花色，避免进度条继续显示上一首的颜色。
                await MainActor.run { [weak self] in
                    guard let self,
                          self.artworkGeneration == artGen,
                          !Task.isCancelled,
                          self.currentTrack?.id == trackID
                    else { return }
                    self.playedPalette = .empty
                }
            }
        }
    }

    /// 用已解码封面刷新已播放段花色；取色在 actor 上执行，主线程只接收结果。
    ///
    /// 结果落地前核对 `currentTrack?.id`，防止慢速取色在切曲后覆盖新曲花色；
    /// `decodeRequest.cacheKey` 已包含 URL 与来源上下文，actor 侧按它缓存避免重复扫像素。
    private func loadPlayedPalette(from image: UIImage, request: ImageDecodeRequest, trackID: String) {
        let key = request.cacheKey as String
        Task { [weak self] in
            let palette = await ArtworkColorExtractor.shared.playedPalette(from: image, key: key)
            guard let self, self.currentTrack?.id == trackID else { return }
            self.playedPalette = palette ?? .empty
        }
    }
}

// MARK: - 系统媒体事件适配
// 系统事件由协调器统一提交持久化记录，适配方法避免重复结算。

extension AudioPlayerService: SystemMediaPlayerAdapter {

    // MARK: - 状态读取

    var isActuallyPlaying: Bool { isPlaying }

    var currentTrackID: String? { currentTrack?.id }

    // MARK: - 中断处理

    /// 中断开始时暂停播放器但保留播放意图；协调器已在物理暂停前发送持久化事件。
    func suspendForInterruption() {
        isInterrupted = true
        cancelStallWatchdog()
        cancelPendingRecovery(.keep)
        player.pause()
        isPlaying = false
        updateNowPlayingInfoProgress()
    }

    /// 中断结束后恢复当前曲目；会话激活失败时不播放并返回 `false`。
    @discardableResult
    func resumeFromInterruption() -> Bool {
        isInterrupted = false
        itemAllowsAutomaticPlayback = true
        return resumePlayback(fromInterruption: true)
    }

    /// 恢复未成功时清除残留播放意图，使用户可手动再次播放；可重复调用。
    func clearInterruptionContext() {
        isInterrupted = false
        cancelPendingRecovery(.keep)
        if !isPlaying {
            wantsToPlay = false
            tapSourceFailureWantsToPlay = false
        }
        updateNowPlayingInfoProgress()
    }

    // MARK: - 路由变化

    /// 路由变化时物理暂停，不发送持久化事件；协调器须先提交路由事件以结算末段时长。
    func pauseForRouteChange() {
        cancelStallWatchdog()
        cancelPendingRecovery(.reset)
        player.pause()
        isPlaying = false
        wantsToPlay = false
        updateNowPlayingInfoProgress()
    }

    // MARK: - 媒体服务重置

    /// 在新 item 就绪后恢复重置前的位置，不发送普通 seek 或 tick 事件。
    private func applyMediaResetSeek(to target: Double) {
        guard target.isFinite else { return }
        let clamped = max(0, min(target, duration.isFinite && duration > 0 ? duration : target))
        updatePositionTracking(clamped)
        notifyPiPLyricPositionListeners(clamped)
        let time = CMTime(seconds: clamped, preferredTimescale: 600)
        seekRevision &+= 1
        performTimelineSeek(to: time)
        if duration <= 0 || (duration - clamped >= 10 && duration - clamped >= 0) {
            didClearNearEnd = false
            lastCheckpointPosition = clamped
            lastCheckpointTime = Date()
        }
        updateNowPlayingInfoProgress()
    }

    /// 媒体服务重置后仅重建当前 item，保留曲目、队列、位置和播放意图。
    /// 不复用 `loadAndPlay`，避免误记切轨或新 session；协调器须在重建前 flush 旧状态。
    func rebuildCurrentItemAfterMediaReset(allowResume: Bool) {
        guard !checkSleepDeadline(), let track = currentTrack,
              queue.indices.contains(currentIndex) else { return }
        let savedPosition = pendingSeek ?? mediaResetPendingSeek?.position ?? position
        let savedWants = wantsToPlay
        discardStandbyPreload()
        // 重建 item 会使旧边界观察器失效，因此清除 A-B 区间，需由用户重新设置。
        clearABLoopState()

        // 媒体服务重置可能清除音频类别；直接重配，避免重复启动协调器。
        let session = AVAudioSession.sharedInstance()
        if systemIntegrationEnabled { try? session.setCategory(.playback, mode: .default, options: []) }

        audioResourceLoader?.cancel()
        audioResourceLoader = nil
        // 保留失败预算；播放代次推进会使旧恢复请求失效。
        cancelPendingRecovery(.keep)
        playbackGeneration += 1
        persistenceGeneration += 1
        audioResourceGenerationGate.advance(to: playbackGeneration)
        let gen = playbackGeneration

        mediaResetPendingSeek = (position: savedPosition, generation: gen)
        pendingSeek = nil
        didClearNearEnd = false
        isPlaying = false

        guard loadPlayerItem(for: track, generation: gen, allowsAutomaticPlayback: allowResume,
                             failureMessage: "媒体服务重置后重建播放失败") else { return }

        // 恢复受用户意图、中断状态和 allowResume 共同约束；激活会话失败时保持可重试的暂停。
        if savedWants && allowResume && !isInterrupted {
            do {
                if systemIntegrationEnabled { try AVAudioSession.sharedInstance().setActive(true) }
            } catch {
                self.error = "媒体服务重置后激活会话失败：\(NetworkErrorText.message(for: error, fallback: "音频会话配置失败，请重试"))"
                isPlaying = false
                wantsToPlay = false
                updateNowPlayingInfoProgress()
                return
            }
            reconcilePlaybackIfReady()
            lastPersistenceTickTimeMs = Self.continuousUptimeMs()
        } else if savedWants {
            player.pause()
            isPlaying = false
        } else {
            player.pause()
            isPlaying = false
        }
        updateNowPlayingInfoProgress()
    }

    // MARK: - 系统事件的持久化快照

    /// 发送中断事件；暂停前传入真实播放状态，恢复结束时以 `false` 重置基准。
    func sendInterruptionEvent(actual: Bool) {
        if handleDirectVideoSystemEvent(continuesPlaying: false, buildEvent: { .interruption($0) }) {
            return
        }
        flushExternalOrFileTreePlayback(wasPlayingInterval: actual, willContinuePlaying: false)
        guard let snap = makePersistenceSnapshot(isActuallyPlaying: actual) else { return }
        sendPersistenceEvent(.interruption(snap))
    }

    /// 发送路由变化事件，记录物理暂停前的实际播放状态。
    func sendRouteChangeEvent(actual: Bool) {
        if handleDirectVideoSystemEvent(continuesPlaying: false, buildEvent: { .routeChange($0) }) {
            return
        }
        flushExternalOrFileTreePlayback(wasPlayingInterval: actual, willContinuePlaying: false)
        guard let snap = makePersistenceSnapshot(isActuallyPlaying: actual) else { return }
        sendPersistenceEvent(.routeChange(snap))
    }

    /// 在重建前用旧播放快照结算末段时长并重置基准；重建后不重复 flush。
    func sendMediaServicesResetFlushEvent(actual: Bool) {
        if handleDirectVideoSystemEvent(continuesPlaying: false, buildEvent: { .background($0) }) {
            return
        }
        flushExternalOrFileTreePlayback(wasPlayingInterval: actual, willContinuePlaying: false)
        guard let snap = makePersistenceSnapshot(isActuallyPlaying: actual) else { return }
        sendPersistenceEvent(.background(snap))
    }

    // MARK: - 待命快照与迷你播放器常驻

    /// 保存一个一致的队列、当前身份与目标位置；合法单曲与多曲同等对待。
    func saveStandbySnapshot() {
        guard let standbyStore, !standbySuppressed, standbyPrivacyClearRequests == 0,
              let track = currentTrack, queue.indices.contains(currentIndex),
              queue[currentIndex].id == track.id,
              track.workId.map({ !standbySuppressedWorks.contains($0) }) ?? true else { return }
        let retained = queue.enumerated().filter {
            $0.element.workId.map { !standbySuppressedWorks.contains($0) } ?? true
        }
        guard let index = retained.firstIndex(where: { $0.offset == currentIndex }) else { return }
        let target = pendingSeek ?? mediaResetPendingSeek?.position ?? position
        let currentPosition = target.isFinite && target >= 0 ? target : 0
        let fallbackDuration = duration.isFinite && duration > 0 ? duration : nil
        let snapshot = StandbyQueueSnapshot(
            tracks: retained.map { item in
                let isActive = item.offset == currentIndex
                let itemDuration = item.element.duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
                    ?? (isActive ? fallbackDuration : nil)
                return StandbyTrackSnapshot(
                    id: item.element.id,
                    title: item.element.title,
                    streamUrl: item.element.mediaRoute.isExternal ? nil : item.element.streamUrl,
                    artist: item.element.artist,
                    album: item.element.album,
                    artworkUrl: item.element.artworkUrl,
                    duration: itemDuration,
                    workId: item.element.workId,
                    sourceId: item.element.sourceId,
                    hash: item.element.hash,
                    position: isActive ? currentPosition : 0,
                    lyricUrl: item.element.lyricUrl,
                    sourcePath: item.element.sourcePath,
                    sourceMount: item.element.sourceMount,
                    isExternal: item.element.mediaRoute.isExternal,
                    sourceTrackRef: item.element.sourceTrackRef,
                    subtitleContext: item.element.subtitleContext,
                    voiceActors: item.element.voiceActors,
                    isLocal: item.element.mediaRoute.isLocal,
                    isSelfHosted: item.element.mediaRoute.isSelfHosted,
                    isVideoAudioTrack: item.element.isVideoAudioTrack,
                    isFromDirectoryTree: item.element.isFromDirectoryTree,
                    formatHint: item.element.formatHint,
                    hasFormalCatalogMetadata: item.element.hasFormalCatalogMetadata,
                    selfHostedDirectoryKey: item.element.selfHostedDirectoryKey,
                    selfHostedServerID: resolvedSelfHostedServerID(for: item.element) ?? item.element.selfHostedServerID
                )
            },
            currentIndex: index, position: currentPosition, queueIsComplete: !standbyQueueNeedsHydration)
        do { try standbyStore.save(snapshot) }
        catch { self.error = "保存待命队列失败：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))" }
    }

    func restoreStandbyTrackIfNeeded() {
        guard currentTrack == nil, let standbyStore else { return }
        do {
            guard let snapshot = try standbyStore.load() else { return }
            let tracks = snapshot.tracks.map { $0.toAudioTrack() }
            queue = tracks
            currentIndex = snapshot.currentIndex
            currentTrack = tracks[currentIndex]
            duration = currentTrack?.duration ?? 0
            updatePositionTracking(snapshot.position)
            pendingSeek = snapshot.position > 0 ? snapshot.position : nil
            standbyQueueNeedsHydration = snapshot.queueIsComplete == false
            itemEffectsState = .idle
            NotificationCenter.default.post(name: Self.currentTrackChangedNotification, object: nil)
        } catch {
            self.error = "恢复待命队列失败：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))"
        }
    }

    var currentPlaybackGeneration: Int { playbackGeneration }

    /// 在目录单曲从单轨起播或恢复后，原位补全同目录其余音频曲目，不打断当前正在播放的节点与已解析地址。
    func applyHydratedDirectoryQueue(
        _ hydratedTracks: [AudioTrack],
        currentIndex matchIndex: Int,
        expectedTrackID: String,
        expectedGeneration: Int
    ) {
        guard !hydratedTracks.isEmpty,
              hydratedTracks.indices.contains(matchIndex),
              expectedGeneration == playbackGeneration,
              let liveTrack = currentTrack,
              liveTrack.id == expectedTrackID,
              queue.count <= 1 else {
            return
        }
        var updated = hydratedTracks
        updated[matchIndex] = liveTrack
        queue = updated
        currentIndex = matchIndex
        standbyQueueNeedsHydration = false
        saveStandbySnapshot()
        NotificationCenter.default.post(name: Self.currentTrackChangedNotification, object: nil)
    }

    /// 仅补齐旧版单轨快照；用户显式建立的单曲队列不会被后台扩张。
    func hydrateQueueUsingTrackSelectionPolicy(api: AsmrAPI?) async {
        guard standbyQueueNeedsHydration, let api, let track = currentTrack,
              !track.mediaRoute.isExternal, !track.mediaRoute.isSelfHosted,
              track.sourceMount == nil, track.sourcePath == nil,
              abLoopSlice == nil, let workID = track.workId, workID > 0, queue.count == 1 else { return }
        let generation = playbackGeneration
        do {
            let placeholder = try Work(id: workID, title: track.album ?? "", sourceId: track.sourceId)
            let model = WorkDetailViewModel(work: placeholder, api: api)
            await model.load()
            guard !Task.isCancelled, generation == playbackGeneration,
                  standbyQueueNeedsHydration, currentTrack == track, queue.count == 1 else { return }
            if let failure = model.error {
                self.error = "补全待命队列失败：\(failure)"
                return
            }
            let defaults = UserDefaults.standard
            let order = TrackSelectionPolicy.effectiveAudioFormatOrder(
                storedValue: defaults.string(forKey: TrackSelectionPolicy.audioFormatOrderStorageKey),
                preferLossyFormats: defaults.bool(forKey: TrackSelectionPolicy.preferLossyFormatsStorageKey))
            guard let restored = model.resumePlaybackQueue(track: track, formatOrder: order) else {
                self.error = "无法唯一确认待命曲目所在目录，已保留原队列。"
                return
            }
            if let loadedWork = model.work {
                cacheWork(loadedWork)
            }
            queue = restored.tracks
            currentIndex = restored.startIndex
            currentTrack = restored.tracks[restored.startIndex]
            standbyQueueNeedsHydration = false
            saveStandbySnapshot()
            NotificationCenter.default.post(name: Self.currentTrackChangedNotification, object: nil)
        } catch {
            self.error = "补全待命队列失败：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))"
        }
    }

    /// 停止生命周期由统一入口负责；关闭额外忘记待命快照。
    func clearCurrentTrack() {
        stopPlayback()
        standbyQueueNeedsHydration = false
        do { try standbyStore?.clear() }
        catch { self.error = "清除待命队列失败：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))" }
    }

    /// 关闭外部音源开关时立即停播并清理当前外源轨道及待命快照；主站、自建与本地轨道不受影响。
    func clearExternalTrackIfActive() {
        guard let track = currentTrack,
              track.mediaRoute.isExternal || track.sourceMount != nil else {
            return
        }
        clearCurrentTrack()
    }

    private func clearStandbyForPrivacy(workID: Int?, scopeKey: String? = nil) throws {
        if let workID, let scopeKey, didBindMountedStorageScope,
           let snap = try standbyStore?.load(),
           snap.tracks.indices.contains(snap.currentIndex) {
            let standbyTrack = snap.tracks[snap.currentIndex].toAudioTrack()
            if let originKey = resolvedPersistenceOriginScope(for: standbyTrack)?.rawKey,
               Self.normalizedScopeToken(originKey) != Self.normalizedScopeToken(scopeKey) {
                return
            }
        }
        try standbyStore?.clear(workID: workID)
        if let workID {
            standbySuppressedWorks.insert(workID)
            workMetadataCache.removeValue(forKey: workID)
            workMetadataCacheOrder.removeAll { $0 == workID }
        } else {
            standbySuppressed = true
            workMetadataCache.removeAll()
            workMetadataCacheOrder.removeAll()
        }
    }

    // MARK: - 多账号存储隔离切换

    /// 启动初始化阶段绑定首屏隔离目录，仅在未开播时重读对应账号的待命快照。
    func configureInitialStandbyDirectory(_ directory: URL?) {
        guard systemIntegrationEnabled else { return }
        standbyStore = directory.map {
            StandbyQueueStore.production(directory: $0, enableLegacyFallback: false)
        } ?? StandbyQueueStore.production()
        guard !isPlaying else { return }
        let hadTrack = currentTrack != nil
        queue = []
        currentIndex = 0
        currentTrack = nil
        duration = 0
        updatePositionTracking(0)
        pendingSeek = nil
        standbyQueueNeedsHydration = false
        if hadTrack {
            NotificationCenter.default.post(name: Self.currentTrackChangedNotification, object: nil)
        }
        restoreStandbyTrackIfNeeded()
    }

    /// 存储作用域切换前结算待写入持久化：云端换号时同时停播并清出队列；同账号切站浏览时保持当前曲目与迷你播放器不断播，并释放即将挂载目标库的后台句柄。
    func prepareForStorageScopeSwitch(
        preservingActivePlayback: Bool,
        releasingTarget: StorageSwitchReleaseTarget = .none
    ) async {
        guard preservingActivePlayback else {
            await prepareForAccountSwitch()
            return
        }
        if let directSession = activeDirectVideoSession {
            flushExternalOrFileTreePlayback(
                for: directSession.track,
                wasPlayingInterval: directSession.isPlaying,
                willContinuePlaying: directSession.isPlaying,
                positionOverride: directSession.position,
                durationOverride: directSession.duration
            )
            if let snap = makePersistenceSnapshot(
                isActuallyPlaying: directSession.isPlaying,
                for: directSession.track,
                generationOverride: directSession.generation,
                positionOverride: directSession.position,
                durationOverride: directSession.duration,
                queueIndexOverride: 0,
                queueCountOverride: 1
            ) {
                sendPersistenceEvent(.background(snap), for: directSession.track)
            }
        } else if currentTrack != nil {
            if isPlaying, let snap = makePersistenceSnapshot(isActuallyPlaying: true) {
                sendPersistenceEvent(.background(snap))
            }
            saveStandbySnapshot()
        }
        // 在容器切换与协调器重建窗口期内暂存新事件并在接力后重放，避免丢弃停播/seek/完播状态。
        isSuspendingPersistenceForScopeSwitch = true
        await waitForPendingPersistence()
        pendingScopeSwitchHandoff = nil
        if let subjectTrack = activeDirectVideoSession?.track ?? currentTrack {
            let originScopeKey = didBindMountedStorageScope
                ? resolvedPersistenceOriginScope(for: subjectTrack)?.rawKey
                : mountedStorageScopeKey
            let originToken = Self.normalizedScopeToken(originScopeKey)
            if originToken == mountedStorageScopeToken, let coordinator = persistenceCoordinator {
                if let handoff = await coordinator.exportActiveSessionHandoff() {
                    pendingScopeSwitchHandoff = PendingScopeSwitchHandoff(
                        originScopeToken: originToken,
                        trackID: subjectTrack.id,
                        subjectTrack: subjectTrack,
                        handoff: handoff
                    )
                }
            } else if case .scope(let releasedKey) = releasingTarget,
                      Self.normalizedScopeToken(releasedKey) == originToken,
                      let auxCoord = auxiliaryPersistenceEntries[originToken]?.coordinator {
                if let handoff = await auxCoord.exportActiveSessionHandoff() {
                    pendingScopeSwitchHandoff = PendingScopeSwitchHandoff(
                        originScopeToken: originToken,
                        trackID: subjectTrack.id,
                        subjectTrack: subjectTrack,
                        handoff: handoff
                    )
                }
            }
        }
        if case .scope(let targetKey) = releasingTarget {
            await releaseAuxiliaryPersistenceScope(targetKey)
        }
        // 同账号切站保留活跃曲目时，仅清旧站点缓存并保留正在播放作品的元数据，避免跨站双击详情重拉失败或串库。
        let keptWorkID = activeDirectVideoSession?.track.workId ?? currentTrack?.workId
        if let activeWorkID = keptWorkID, let keptWork = workMetadataCache[activeWorkID] {
            workMetadataCache = [activeWorkID: keptWork]
            workMetadataCacheOrder = [activeWorkID]
        } else {
            workMetadataCache.removeAll()
            workMetadataCacheOrder.removeAll()
        }
        standbySuppressed = false
        standbySuppressedWorks.removeAll()
        standbyPrivacyClearRequests = 0
        checkpointRevision = 0
    }

    /// 账号切换前结算当前播放：保存旧账号断点与待命队列、暂停并清出内存队列，等待所有挂起持久化写盘。
    func prepareForAccountSwitch() async {
        pendingScopeSwitchHandoff = nil
        suspendedScopeSwitchEvents.removeAll()
        if currentTrack != nil {
            saveStandbySnapshot()
            stopPlayback(sentTerminalPersistenceEvent: false)
        } else {
            activeDirectVideoSession = nil
            cancelSleepTimer()
            isPlaying = false
            wantsToPlay = false
        }
        isSuspendingPersistenceForScopeSwitch = true
        await waitForPendingPersistence()
        for key in Array(auxiliaryPersistenceEntries.keys) {
            await releaseAuxiliaryPersistenceScope(key)
        }
        workMetadataCache.removeAll()
        workMetadataCacheOrder.removeAll()
        standbySuppressed = false
        standbySuppressedWorks.removeAll()
        standbyPrivacyClearRequests = 0
        checkpointRevision = 0
        standbyQueueNeedsHydration = false
    }

    /// 在新账号 SwiftData 容器与各隔离存储就绪后，更新待命目录；若同账号切站时保留了活跃曲目，则不覆盖当前迷你播放器。
    func finishStorageScopeSwitch(toDirectory directory: URL?, preservingActivePlayback: Bool) {
        isSuspendingPersistenceForScopeSwitch = false
        replaySuspendedScopeSwitchEventsIfNeeded()
        guard systemIntegrationEnabled else { return }
        standbyStore = directory.map {
            StandbyQueueStore.production(directory: $0, enableLegacyFallback: false)
        } ?? StandbyQueueStore.production()
        guard !preservingActivePlayback || currentTrack == nil else { return }
        standbyQueueNeedsHydration = false
        restoreStandbyTrackIfNeeded()
    }

    /// 在新账号 SwiftData 容器与各隔离存储就绪后，挂载新账号待命目录并载入其暂停队列。
    func finishAccountSwitchAndRestoreStandby(toDirectory directory: URL?) {
        guard systemIntegrationEnabled else { return }
        standbyStore = directory.map {
            StandbyQueueStore.production(directory: $0, enableLegacyFallback: false)
        } ?? StandbyQueueStore.production()
        standbyQueueNeedsHydration = false
        restoreStandbyTrackIfNeeded()
    }

}

// MARK: - 媒体重置 seek 代次门禁

/// 丢弃绑定代次已过期的恢复位置，防止新曲消费旧曲进度。
enum MediaResetSeekGate {
    static func shouldConsume(seekGeneration: Int, currentGeneration: Int) -> Bool {
        seekGeneration == currentGeneration
    }
}

/// 根据当前保护 key 和目标意图计算迁移动作，不执行 I/O。
/// 协调器按提交顺序应用结果，避免旧 key 遗留为受保护状态。
enum AudioCacheProtectionTransition {
    enum Intent: Sendable, Equatable {
        case protect(AudioCacheKey?)
        case release
    }

    struct Transition: Equatable, Sendable {
        let unmarkKey: AudioCacheKey?
        let markKey: AudioCacheKey?
        let shouldSchedule: Bool
    }

    /// 更换 key 时先解除旧保护；相同 key 或释放空状态时不调度迁移。
    static func resolve(currentProtectedKey oldKey: AudioCacheKey?, intent: Intent) -> Transition {
        switch intent {
        case .protect(let newKey):
            let unchanged = (newKey == oldKey)
            let unmark = (oldKey != nil && oldKey != newKey) ? oldKey : nil
            return Transition(unmarkKey: unmark, markKey: newKey, shouldSchedule: !unchanged)
        case .release:
            return Transition(unmarkKey: oldKey, markKey: nil, shouldSchedule: oldKey != nil)
        }
    }
}

// MARK: - 缓存保护串行迁移协调器

/// 按提交顺序串行迁移运行时缓存保护，确保旧 key 一定解除保护。
/// 不以代次过滤旧任务，否则可能丢失 unmark 并使缓存永久无法淘汰。
/// 锁保护任务链和当前 key；维护操作在主 actor 执行。
final class AudioCacheProtectionCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var lastTask: Task<Void, Never>?
    private var _currentProtectedKey: AudioCacheKey?
    private let maintenance: AudioCacheMaintenance

    init(maintenance: AudioCacheMaintenance) {
        self.maintenance = maintenance
    }

    /// 当前保护 key（线程安全读取）。
    var currentProtectedKey: AudioCacheKey? {
        lock.lock()
        defer { lock.unlock() }
        return _currentProtectedKey
    }

    /// 按提交顺序解除旧 key 并保护新 key；目标未变时不调度任务。
    func migrate(to newKey: AudioCacheKey?) {
        lock.lock()
        defer { lock.unlock() }
        let transition = AudioCacheProtectionTransition.resolve(
            currentProtectedKey: _currentProtectedKey, intent: .protect(newKey))
        guard transition.shouldSchedule else { return }
        let maintenance = self.maintenance
        let unmarkKey = transition.unmarkKey
        let markKey = transition.markKey
        let prev = lastTask
        let task = Task { @MainActor in
            _ = await prev?.value
            if let unmarkKey {
                maintenance.unmarkProtected(unmarkKey)
            }
            if let markKey {
                maintenance.markProtected(markKey)
            }
        }
        lastTask = task
        _currentProtectedKey = newKey
    }

    /// 等待调用时已提交的迁移完成，供需要确认保护状态的调用方使用。
    func flushPendingMigrations() async {
        let task: Task<Void, Never>? = {
            lock.lock()
            defer { lock.unlock() }
            return lastTask
        }()
        _ = await task?.value
    }
}

// MARK: - A-B seekability 适配

/// 将 AVPlayer 可定位区间转成毫秒；起点允许为零，终点须严格大于起点。
enum ABLoopSeekabilityAdapter {
    static func ranges(from item: AVPlayerItem?) -> [ABLoopSeekabilityPolicy.SeekableRange] {
        guard let item else { return [] }
        return item.seekableTimeRanges.compactMap { value in
            let range = value.timeRangeValue
            let start = range.start.seconds
            let end = range.end.seconds
            guard start.isFinite, end.isFinite, end > start else { return nil }
            guard let startMs = SliceLoopTime.millisecondsAllowingZero(from: max(0, start)),
                  let endMs = SliceLoopTime.milliseconds(from: end) else { return nil }
            return ABLoopSeekabilityPolicy.SeekableRange(startMs: startMs, endMs: endMs)
        }
    }
}

// MARK: - 待命快照数据模型

/// 供冷启动快速唤醒迷你播放器的轻量待命快照。
struct StandbyTrackSnapshot: Codable, Sendable {
    let id: String
    let title: String
    let streamUrl: String?
    let artist: String?
    let album: String?
    let artworkUrl: String?
    let duration: Double?
    let workId: Int?
    let sourceId: String?
    let hash: String?
    var position: Double? = 0
    var lyricUrl: String? = nil
    var sourcePath: String? = nil
    var sourceMount: SourceMountIdentity? = nil
    var isExternal: Bool? = false
    var sourceTrackRef: SourceTrackRef? = nil
    /// 本地字幕音轨身份；旧快照解码为 nil，恢复后仍能匹配与选择字幕。
    var subtitleContext: SubtitleTrackContext? = nil
    /// 作品声优名单；旧快照缺少该字段时解码为 nil，保持向后兼容。
    var voiceActors: [String]? = nil
    /// 是否属于本机导入作品；旧快照缺省按 false 解码。
    var isLocal: Bool? = false
    /// 是否属于自建 Kikoeru 服务器轨道；旧快照缺省按 false 解码。
    var isSelfHosted: Bool? = false
    /// 是否由原生可播视频转为「只听音频」；旧快照缺省按 false 解码。
    var isVideoAudioTrack: Bool? = false
    /// 是否属于目录文件树浏览；旧快照缺省按 false 解码。
    var isFromDirectoryTree: Bool? = false
    /// 来自节点元数据的格式提示；旧快照缺省为 nil。
    var formatHint: String? = nil
    /// 所属作品是否携带真实结构化编目元数据；旧快照缺省按 false 解码。
    var hasFormalCatalogMetadata: Bool? = false
    /// 自建目录单曲在来源作用域内的目录主键；旧快照缺省为 nil。
    var selfHostedDirectoryKey: String? = nil
    /// 绑定的自建服务器 UUID；旧快照缺省为 nil。
    var selfHostedServerID: UUID? = nil

    func toAudioTrack() -> AudioTrack {
        let route: AudioMediaRoute
        if isExternal == true {
            let capabilities = sourceTrackRef?.work.descriptor.capabilities
            route = .external(ExternalMediaRoute(
                headers: [:], userAgent: ExternalSourceRequestFactory.userAgent,
                supportsByteRangeCache: capabilities?.supportsByteRangeCache ?? false,
                supportsAudioEffects: capabilities?.supportsAudioEffects ?? false,
                requiresPerPlaybackResolution: true,
                kind: capabilities?.supportsProgressiveDownload == false ? .hls : .progressiveAudio))
        } else if isLocal == true {
            route = .local
        } else if isSelfHosted == true {
            route = .selfHosted(headers: [:])
        } else {
            route = .asmrOne
        }
        return AudioTrack(
            id: id,
            title: title,
            streamUrl: isExternal == true ? nil : streamUrl,
            artist: artist,
            album: album,
            artworkUrl: artworkUrl,
            duration: duration,
            lyricUrl: lyricUrl,
            workId: workId,
            sourceId: sourceId,
            hash: hash,
            sourcePath: sourcePath,
            sourceMount: sourceMount,
            mediaRoute: route,
            sourceTrackRef: sourceTrackRef,
            subtitleContext: subtitleContext,
            voiceActors: voiceActors,
            formatHint: formatHint,
            isVideoAudioTrack: isVideoAudioTrack ?? false,
            isFromDirectoryTree: isFromDirectoryTree ?? false,
            hasFormalCatalogMetadata: hasFormalCatalogMetadata ?? false,
            selfHostedDirectoryKey: selfHostedDirectoryKey,
            selfHostedServerID: selfHostedServerID
        )
    }
}

/// 供冷启动恢复整张专辑完整播放列表的队列快照。
struct StandbyQueueSnapshot: Codable, Sendable {
    let tracks: [StandbyTrackSnapshot]
    let currentIndex: Int
    let position: Double
    var queueIsComplete: Bool? = true
}


extension StandbyTrackSnapshot {
    init(track: AudioTrack, position: Double) {
        self.init(id: track.id, title: track.title, streamUrl: track.mediaRoute.isExternal ? nil : track.streamUrl,
                  artist: track.artist, album: track.album, artworkUrl: track.artworkUrl,
                  duration: track.duration.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil },
                  workId: track.workId, sourceId: track.sourceId, hash: track.hash,
                  position: position, lyricUrl: track.lyricUrl, sourcePath: track.sourcePath,
                  sourceMount: track.sourceMount, isExternal: track.mediaRoute.isExternal,
                  sourceTrackRef: track.sourceTrackRef, subtitleContext: track.subtitleContext,
                  voiceActors: track.voiceActors, isLocal: track.mediaRoute.isLocal,
                  isSelfHosted: track.mediaRoute.isSelfHosted,
                  isVideoAudioTrack: track.isVideoAudioTrack,
                  isFromDirectoryTree: track.isFromDirectoryTree,
                  formatHint: track.formatHint,
                  hasFormalCatalogMetadata: track.hasFormalCatalogMetadata,
                  selfHostedDirectoryKey: track.selfHostedDirectoryKey,
                  selfHostedServerID: track.selfHostedServerID)
    }
}

/// 保护远程 VBR / Ogg 流媒体的真实总时长，防止 AVFoundation 凭首段码率估算覆盖权威时长。
enum PlaybackDurationPolicy: Sendable {
    static func inferredAudioExtension(for track: AudioTrack) -> String {
        if let rawURL = track.streamUrl,
           let url = URL(string: rawURL),
           !url.pathExtension.isEmpty {
            return url.pathExtension.lowercased()
        }
        if let sourcePath = track.sourcePath, !sourcePath.isEmpty {
            let ext = URL(fileURLWithPath: sourcePath).pathExtension
            if !ext.isEmpty { return ext.lowercased() }
        }
        return URL(fileURLWithPath: track.title).pathExtension.lowercased()
    }

    static func isOggAudioTrack(_ track: AudioTrack) -> Bool {
        let ext = inferredAudioExtension(for: track)
        return ext == "opus" || ext == "ogg"
    }

    static func resolvedDuration(
        for track: AudioTrack,
        authoritativeDuration: TimeInterval?,
        observedItemDuration: TimeInterval
    ) -> TimeInterval {
        let validObserved = (observedItemDuration.isFinite && observedItemDuration > 0) ? observedItemDuration : nil
        let validAuthoritative = authoritativeDuration.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
            ?? track.duration.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        guard let validAuthoritative else {
            return validObserved ?? 0
        }
        guard let validObserved else {
            return validAuthoritative
        }
        // Ogg/Opus/Vorbis 流下 AVFoundation 凭起播字节码率估算总时长，VBR 场景误差巨大，始终保留权威/尾页时长。
        if isOggAudioTrack(track) {
            return validAuthoritative
        }
        if !track.mediaRoute.isLocal {
            let tolerance = max(15.0, validAuthoritative * 0.35)
            if abs(validObserved - validAuthoritative) > tolerance {
                return validAuthoritative
            }
        }
        return validObserved
    }
}
