import AVFoundation
import Foundation
import MediaToolbox
import Observation
import OSLog

enum AudioEffectGraphError: Error, LocalizedError, Equatable {
    case tapCreationFailed(OSStatus)
    case contextCreationFailed
    case trackMismatch
    case notAudioTrack
    case alreadyAttached
    case existingAudioMix

    var errorDescription: String? {
        switch self {
        case .tapCreationFailed(let status): return "无法创建音频处理器（\(status)）。"
        case .contextCreationFailed: return "无法分配音频处理资源或实时原子操作不受支持。"
        case .trackMismatch: return "音轨不属于当前播放资源。"
        case .notAudioTrack: return "选中的轨道不是音频轨。"
        case .alreadyAttached: return "当前播放项已安装音频处理器。"
        case .existingAudioMix: return "播放项已有其他音频混音，无法安全接管。"
        }
    }
}

struct AudioEffectDiagnostics: Equatable {
    var sourceError: Int32 = 0
    var processCount: UInt32 = 0
    var processedFrames: UInt64 = 0
    var appliedRevision: UInt32 = 0
    var limitedFrames: UInt64 = 0
    var invalidFrames: UInt32 = 0
    var peak: Float = 0
}

/// 每个 tap 的控制侧资源所有者；C 回调不持有 Swift 对象。
/// SAFETY: Sendable 仅用于从 deinit 移交 MainActor，所有可变状态由 MainActor 访问。
private final class AudioTapAttachment: @unchecked Sendable {
    let context: OpaquePointer
    private weak var item: AVPlayerItem?
    private var tap: MTAudioProcessingTap?
    private var retired = false

    @MainActor
    init(context: OpaquePointer, item: AVPlayerItem, tap: MTAudioProcessingTap) {
        self.context = context
        self.item = item
        self.tap = tap
    }

    @MainActor
    func retire() {
        guard !retired else { return }
        retired = true
        // Leave a foreign replacement/combined mix alone. Its owner now controls the tap lifetime.
        if let item, let tap, let inputs = item.audioMix?.inputParameters,
           inputs.count == 1, inputs[0].audioTapProcessor === tap {
            item.audioMix = nil
        }
        item = nil
        tap = nil
        AudioTapReaper.shared.retire(self)
    }
}

/// Finalize only publishes a C atomic flag. Destruction happens here on the control actor.
@MainActor
private final class AudioTapReaper {
    static let shared = AudioTapReaper()
    private var pending: [AudioTapAttachment] = []
    private var task: Task<Void, Never>?

    func retire(_ attachment: AudioTapAttachment) {
        pending.append(attachment)
        collect()
        guard !pending.isEmpty, task == nil else { return }
        task = Task { @MainActor in
            while !self.pending.isEmpty {
                do { try await Task.sleep(nanoseconds: 100_000_000) }
                catch { break }
                self.collect()
            }
            self.task = nil
        }
    }

    private func collect() {
        pending.removeAll { attachment in
            guard NeiroDSPIsFinalized(attachment.context) else { return false }
            NeiroDSPDestroy(attachment.context)
            return true
        }
    }
}

/// Sole source of user configuration. Each AVPlayerItem gets an independent C state machine.
/// The player decides when to play/stop; this object only prepares and observes effects.
@Observable
@MainActor
final class AudioEffectGraph {
    enum Availability: Equatable {
        case idle
        case preparing
        case attached
        case active
        case unsupported(String)
        case failed(String)
    }

    private(set) var settings = AudioEffectSettings()
    private(set) var effectiveGainDB: Float = 0
    private(set) var pendingGainDB: Float?
    private(set) var availability: Availability = .idle
    private(set) var diagnostics = AudioEffectDiagnostics()
    private(set) var sampleRate: Double?
    private var configurationError: String?
    private var runtimeError: String?
    var lastError: String? { runtimeError ?? configurationError }
    var pendingPositiveGainConfirmation: Bool { pendingGainDB != nil }
    var selectedEQPreset: AudioEQPreset {
        AudioEQPreset.allCases.first { $0.gains == settings.eqGains } ?? .custom
    }

    @ObservationIgnored private let settingsStore: AudioEffectsSettingsStore
    @ObservationIgnored private var safety = AppVolumeSafety()
    @ObservationIgnored private var revision: UInt32 = 1
    @ObservationIgnored private var attachments: [ObjectIdentifier: AudioTapAttachment] = [:]
    @ObservationIgnored private var displayedItemID: ObjectIdentifier?
    private static let logger = Logger(subsystem: "Neiro", category: "AudioEffects")

    init(settingsStore: AudioEffectsSettingsStore? = nil) {
        let store = settingsStore ?? AudioEffectsSettingsStore()
        self.settingsStore = store
        do {
            if let restored = try store.load() { settings = restored }
            if safety.requiresConfirmation(gainDB: settings.gainDB) {
                pendingGainDB = settings.gainDB
            } else {
                effectiveGainDB = settings.gainDB
            }
        } catch {
            configurationError = "读取音效设置失败，已使用默认设置：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))"
            Self.logger.error("\(self.configurationError ?? "", privacy: .public)")
        }
    }

    deinit {
        let remaining = Array(attachments.values)
        // A graph may be released by a caller on another executor; detach only on MainActor.
        Task { @MainActor in
            for attachment in remaining { attachment.retire() }
        }
    }

    /// 从存储中重新加载音效与自定义预设（供备份恢复后热更新生效）。
    func reloadFromStore() {
        do {
            if let restored = try settingsStore.load() {
                settings = restored
                if safety.requiresConfirmation(gainDB: settings.gainDB) {
                    pendingGainDB = settings.gainDB
                } else {
                    pendingGainDB = nil
                    effectiveGainDB = settings.gainDB
                }
                publish()
            }
        } catch {
            configurationError = "读取音效设置失败：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))"
            Self.logger.error("\(self.configurationError ?? "", privacy: .public)")
        }
    }

    func setEnabled(_ enabled: Bool) {
        update(\.isEnabled, enabled)
    }

    func setBalance(_ balance: Float, persist: Bool = true) {
        update(\.balance, balance, persist: persist)
    }

    func setChannelMode(_ mode: ChannelMode) {
        update(\.channelMode, mode)
    }

    func setVolumeThresholdEnabled(_ enabled: Bool) { update(\.volumeThresholdEnabled, enabled) }
    func setVolumeThresholdMode(_ mode: VolumeThresholdMode) { update(\.volumeThresholdMode, mode) }
    func setVolumeThresholdLowerDB(_ db: Float, persist: Bool = true) { update(\.volumeLowerDB, db, persist: persist) }
    func setVolumeThresholdUpperDB(_ db: Float, persist: Bool = true) { update(\.volumeUpperDB, db, persist: persist) }
    func setVolumeThresholdTargetDB(_ db: Float, persist: Bool = true) { update(\.volumeTargetDB, db, persist: persist) }
    func setVolumeThresholdMaxBoostDB(_ db: Float, persist: Bool = true) { update(\.volumeMaxBoostDB, db, persist: persist) }
    func setSceneMode(_ mode: AudioSceneMode) { update(\.sceneMode, mode) }
    func setSceneMix(_ mix: Float, persist: Bool = true) { update(\.sceneMix, mix, persist: persist) }
    func setStereoWidth(_ width: Float, persist: Bool = true) { update(\.stereoWidth, width, persist: persist) }
    func setOrbitEnabled(_ enabled: Bool) { update(\.orbitEnabled, enabled) }

    /// 原子更新声像平衡与声场宽度并关闭冲突的 `orbitEnabled`，避免 2D 摇杆拖动触发双倍持久化与参数发布。
    ///
    /// - Parameters:
    ///   - rawBalance: 左右平衡，钳位至 `-1...1`；`NaN`/`Inf` 直接记录错误并忽略，不改动任何设置。
    ///   - rawStereoWidth: 声场宽度，钳位至 `0...2`；`NaN`/`Inf` 直接忽略。
    ///   - persist: `false` 跳过落盘仅更新内存与实时 DSP 参数（用于高频拖动）；`true` 执行落盘（用于松手与复位）。
    ///
    /// 手动声像与自动环绕共用声场自由度，且本方法刻意不触碰 `gainDB`，避免意外触发正增益安全确认或覆盖主增益。
    func setSoundstage(balance rawBalance: Float, stereoWidth rawStereoWidth: Float,
                       persist: Bool = true) {
        guard rawBalance.isFinite, rawStereoWidth.isFinite else {
            recordConfigurationError("声像摇杆坐标无效，已忽略本次调整。")
            return
        }
        let balance = min(max(rawBalance, -1), 1)
        let stereoWidth = min(max(rawStereoWidth, 0), 2)
        var updated = settings
        updated.balance = balance
        updated.stereoWidth = stereoWidth
        updated.orbitEnabled = false
        // 拖动中未变化跳过重复发布；`persist == true` 时即使值与最后节流点相同仍须执行唯一一次落盘。
        if !persist, updated == settings { return }
        commit(updated, persist: persist)
    }
    func setOrbitSpeed(_ speed: Float, persist: Bool = true) { update(\.orbitSpeed, speed, persist: persist) }
    func setOrbitDepth(_ depth: Float, persist: Bool = true) { update(\.orbitDepth, depth, persist: persist) }
    func setCrossfeedEnabled(_ enabled: Bool) { update(\.crossfeedEnabled, enabled) }
    func setLimiterEnabled(_ enabled: Bool) { update(\.limiterEnabled, enabled) }
    func setDeEsserEnabled(_ enabled: Bool) { update(\.deEsserEnabled, enabled) }
    func setExpanderEnabled(_ enabled: Bool) { update(\.expanderEnabled, enabled) }

    @discardableResult
    func setGainDB(_ db: Float, persist: Bool = true) -> GainChangeResult {
        var updated = settings
        updated.gainDB = db
        guard validate(updated) else { return .rejected }
        if safety.requiresConfirmation(gainDB: db) {
            pendingGainDB = db
            apply(updated, persist: persist)
            return .requiresConfirmation
        }
        pendingGainDB = nil
        effectiveGainDB = db
        apply(updated, persist: persist)
        return .applied
    }

    func confirmPendingGain() {
        guard let pendingGainDB else { return }
        safety.confirmPositiveGain()
        effectiveGainDB = pendingGainDB
        self.pendingGainDB = nil
        publish()
    }

    func cancelPendingGain() {
        guard pendingGainDB != nil else { return }
        pendingGainDB = nil
        var updated = settings
        updated.gainDB = effectiveGainDB
        apply(updated)
    }

    /// 还原默认音效参数，显式保留 `isEnabled` 总开关与 `userPresets` 自建预设列表（避免默认构造清空预设库）。
    func resetEffects() {
        var updated = AudioEffectSettings()
        updated.isEnabled = settings.isEnabled
        updated.userPresets = settings.userPresets
        pendingGainDB = nil
        effectiveGainDB = 0
        apply(updated)
    }

    func setEQEnabled(_ enabled: Bool) {
        update(\.eqEnabled, enabled)
    }

    func setLowCutEnabled(_ enabled: Bool) { update(\.lowCutEnabled, enabled) }

    // MARK: - 预设系统

    /// 当前生效的出厂预设；只在整份设置与它完全一致时命中，否则是"自定义"。
    var selectedFactoryPreset: AudioEffectFactoryPreset? {
        AudioEffectFactoryPreset.allCases.first { $0.snapshot() == equivalentSettingsForPresetMatch() }
    }

    /// 当前命中的用户预设；通过 `equivalentSettingsForPresetMatch()` 剔除 `userPresets` 后比较，
    /// 避免因 `preset.snapshot` 清空了自身列表以防递归而与 `settings` 直接判等失配。
    var selectedUserPreset: AudioEffectPreset? {
        let comparable = equivalentSettingsForPresetMatch()
        return settings.userPresets.first { $0.snapshot == comparable }
    }

    /// 用户预设按名称顺序展示，避免每次保存后列表顺序跳动。
    var userPresets: [AudioEffectPreset] {
        settings.userPresets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 比较时剔除预设列表本身：列表内容不属于"音效配置"，两个预设列表不同不该
    /// 让同一份音效参数判定为自定义。
    private func equivalentSettingsForPresetMatch() -> AudioEffectSettings {
        var value = settings
        value.userPresets = []
        return value
    }

    /// 应用出厂预设。与 EQ 预设一致：预设必然开启音效总开关，否则点了没有反应。
    func applyFactoryPreset(_ preset: AudioEffectFactoryPreset) {
        var updated = preset.snapshot()
        updated.userPresets = settings.userPresets
        applyPresetSettings(updated)
    }

    /// 把当前设置另存为具名预设。名称重复时返回 false，由调用方提示改名。
    @discardableResult
    func saveCurrentAsPreset(named rawName: String) -> Bool {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= AudioEffectPreset.maximumNameLength else {
            recordConfigurationError("预设名称需在 1…\(AudioEffectPreset.maximumNameLength) 个字之间。")
            return false
        }
        guard !settings.userPresets.contains(where: { $0.name == name }) else {
            recordConfigurationError("已有同名预设，请换一个名称。")
            return false
        }
        var updated = settings
        var snapshot = updated
        if pendingGainDB != nil { snapshot.gainDB = effectiveGainDB }
        updated.userPresets.append(AudioEffectPreset.capture(name: name, from: snapshot))
        apply(updated)
        return true
    }

    /// 用当前设置覆盖已有同名预设；不存在则等同新建。
    @discardableResult
    func overwritePreset(named name: String) -> Bool {
        guard let index = settings.userPresets.firstIndex(where: { $0.name == name }) else {
            return saveCurrentAsPreset(named: name)
        }
        var updated = settings
        var snapshot = updated
        if pendingGainDB != nil { snapshot.gainDB = effectiveGainDB }
        updated.userPresets[index] = AudioEffectPreset.capture(name: name, from: snapshot)
        apply(updated)
        return true
    }

    /// 应用用户预设，保留其余预设列表与音效总开关语义。
    func applyPreset(_ preset: AudioEffectPreset) {
        let merged = preset.applied(to: settings)
        applyPresetSettings(merged)
    }

    /// 删除用户预设。删除当前正在使用的预设不会改回音效参数——
    /// 用户听到的声音不该因为清理列表而突然变化。
    func deletePreset(named name: String) {
        guard settings.userPresets.contains(where: { $0.name == name }) else { return }
        var updated = settings
        updated.userPresets.removeAll { $0.name == name }
        apply(updated)
    }

    func setEQBand(index: Int, gainDB: Float, persist: Bool = true) {
        guard settings.eqGains.indices.contains(index) else {
            recordConfigurationError("均衡器频段索引无效。")
            return
        }
        var updated = settings
        updated.eqGains[index] = gainDB
        apply(updated, persist: persist)
    }

    func zeroEQBands() {
        var updated = settings
        updated.eqGains = AudioEffectSettings().eqGains
        apply(updated)
    }

    func resetSoundstage() {
        let baseline = AudioEffectSettings()
        var updated = settings
        updated.channelMode = baseline.channelMode
        updated.balance = baseline.balance
        updated.stereoWidth = baseline.stereoWidth
        apply(updated)
    }

    func setEQPreset(_ preset: AudioEQPreset) {
        guard let gains = preset.gains else { return }
        var updated = settings
        updated.eqGains = gains
        updated.eqEnabled = true
        apply(updated)
    }

    func isEQBandAvailable(_ index: Int) -> Bool {
        guard AudioEQBand.frequencies.indices.contains(index) else { return false }
        guard let sampleRate else { return true }
        return AudioEQBand.frequencies[index] < 0.45 * sampleRate
    }

    func markPreparing() {
        displayedItemID = nil
        runtimeError = nil
        sampleRate = nil
        diagnostics = AudioEffectDiagnostics()
        availability = .preparing
    }

    func markUnsupported(_ reason: String) {
        displayedItemID = nil
        sampleRate = nil
        diagnostics = AudioEffectDiagnostics()
        availability = .unsupported(reason)
    }

    func markFailed(_ reason: String) {
        guard availability != .failed(reason) else { return }
        runtimeError = reason
        availability = .failed(reason)
        Self.logger.error("\(reason, privacy: .public)")
    }

    func markIdle() {
        displayedItemID = nil
        sampleRate = nil
        diagnostics = AudioEffectDiagnostics()
        runtimeError = nil
        availability = .idle
    }

    /// Capture is opt-in and bounded. Production passes zero and allocates no capture buffer.
    func attach(to item: AVPlayerItem, track: AVAssetTrack, captureCapacity: UInt32 = 0) throws {
        let id = try createAndAttachTap(to: item, track: track, captureCapacity: captureCapacity)
        displayedItemID = id
        runtimeError = nil
        diagnostics = AudioEffectDiagnostics()
        sampleRate = nil
        availability = .attached
    }

    /// 预载待机轨提前装配音效 Tap，不抢占当前播放项的 UI 展示与诊断状态。
    func prepareStandbyAttachment(for item: AVPlayerItem, track: AVAssetTrack, captureCapacity: UInt32 = 0) throws {
        _ = try createAndAttachTap(to: item, track: track, captureCapacity: captureCapacity)
    }

    /// 将已预装的待机 Tap 提升为当前诊断与展示焦点，失败时保持状态隔离。
    @discardableResult
    func promoteAttachment(for item: AVPlayerItem) -> Bool {
        let id = ObjectIdentifier(item)
        guard attachments[id] != nil else { return false }
        displayedItemID = id
        runtimeError = nil
        diagnostics = AudioEffectDiagnostics()
        sampleRate = nil
        availability = .attached
        return true
    }

    private func createAndAttachTap(to item: AVPlayerItem, track: AVAssetTrack, captureCapacity: UInt32) throws -> ObjectIdentifier {
        let id = ObjectIdentifier(item)
        guard attachments[id] == nil else { throw AudioEffectGraphError.alreadyAttached }
        guard track.mediaType == .audio else { throw AudioEffectGraphError.notAudioTrack }
        guard track.asset === item.asset else { throw AudioEffectGraphError.trackMismatch }
        guard item.audioMix == nil else { throw AudioEffectGraphError.existingAudioMix }
        var parameters = makeParameters()
        guard let context = NeiroDSPCreate(&parameters, captureCapacity) else {
            throw AudioEffectGraphError.contextCreationFailed
        }
        var status: OSStatus = noErr
        guard let tap = NeiroDSPCreateTap(context, &status) else {
            // C guarantees failed creation has no surviving callback/context ownership.
            NeiroDSPDestroy(context)
            throw AudioEffectGraphError.tapCreationFailed(status)
        }
        let input = AVMutableAudioMixInputParameters(track: track)
        input.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [input]
        item.audioMix = mix
        attachments[id] = AudioTapAttachment(context: context, item: item, tap: tap)
        return id
    }

    func retireAttachment(for item: AVPlayerItem) {
        let id = ObjectIdentifier(item)
        attachments.removeValue(forKey: id)?.retire()
        if displayedItemID == id { markIdle() }
    }

    func retireAllAttachments() {
        for attachment in attachments.values { attachment.retire() }
        attachments.removeAll()
        markIdle()
    }

    /// The caller supplies its current item. Old item diagnostics cannot replace current UI state.
    func refreshDiagnostics(for item: AVPlayerItem) {
        let id = ObjectIdentifier(item)
        guard id == displayedItemID, let attachment = attachments[id] else { return }
        let value = NeiroDSPReadDiagnostics(attachment.context)
        if value.needsCoefficientRefresh {
            var parameters = makeParameters()
            guard NeiroDSPPublish(attachment.context, &parameters) else {
                markFailed("无法更新采样率对应的均衡器系数。")
                return
            }
        }
        let nextDiagnostics = AudioEffectDiagnostics(
            sourceError: value.sourceError,
            processCount: value.processCount,
            processedFrames: UInt64(value.processedFrames),
            appliedRevision: value.appliedRevision,
            limitedFrames: UInt64(value.limitedFrames),
            invalidFrames: value.invalidSampleCount,
            peak: value.outputPeak
        )
        if diagnostics != nextDiagnostics { diagnostics = nextDiagnostics }
        let nextSampleRate: Double? = value.sampleRate.isFinite && value.sampleRate > 0 ? value.sampleRate : nil
        if sampleRate != nextSampleRate { sampleRate = nextSampleRate }
        if value.sourceError != 0 {
            markFailed("音频处理器读取源音频失败（\(value.sourceError)）。")
        } else if value.invalidBufferCount > 0 {
            markFailed("音频缓冲布局或帧数无效，已停止音效播放。")
        } else if value.formatStatus == UInt32(NeiroDSPFormatUnsupported) {
            let nextAvailability: Availability = .unsupported("当前音源的 PCM 格式不支持音效")
            if availability != nextAvailability { availability = nextAvailability }
        } else if case .failed = availability {
            // A processing fault is sticky until the player rebuilds the item.
            return
        } else if value.formatStatus == UInt32(NeiroDSPFormatSupported), value.processedFrames > 0 {
            if availability != .active { availability = .active }
        } else {
            if availability != .attached { availability = .attached }
        }
    }

    /// Copies only the C buffer's published prefix; this never runs from an audio callback.
    func capturedOutput(for item: AVPlayerItem, capacity: UInt32) -> (left: [Float], right: [Float]) {
        guard capacity > 0, let attachment = attachments[ObjectIdentifier(item)] else { return ([], []) }
        var left = [Float](repeating: 0, count: Int(capacity))
        var right = left
        let count = left.withUnsafeMutableBufferPointer { leftBuffer in
            right.withUnsafeMutableBufferPointer { rightBuffer in
                NeiroDSPCopyCapture(attachment.context, leftBuffer.baseAddress, rightBuffer.baseAddress, capacity)
            }
        }
        return (Array(left.prefix(Int(count))), Array(right.prefix(Int(count))))
    }

    private func update<Value>(_ keyPath: WritableKeyPath<AudioEffectSettings, Value>, _ value: Value,
                               persist: Bool = true) {
        var updated = settings
        updated[keyPath: keyPath] = value
        apply(updated, persist: persist)
    }

    private func apply(_ updated: AudioEffectSettings, persist: Bool = true) {
        commit(updated, persist: persist)
    }

    private func applyPresetSettings(_ updated: AudioEffectSettings) {
        guard validate(updated) else { return }
        if safety.requiresConfirmation(gainDB: updated.gainDB) {
            pendingGainDB = updated.gainDB
        } else {
            pendingGainDB = nil
            effectiveGainDB = updated.gainDB
        }
        apply(updated)
    }

    private func commit(_ updated: AudioEffectSettings, persist: Bool) {
        guard validate(updated) else { return }
        settings = updated
        if persist {
            do {
                try settingsStore.save(updated)
                configurationError = nil
            } catch {
                recordConfigurationError("保存音效设置失败：\(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))")
            }
        } else {
            configurationError = nil
        }
        publish()
    }

    private func validate(_ updated: AudioEffectSettings) -> Bool {
        do {
            try updated.validate()
            return true
        } catch {
            recordConfigurationError(NetworkErrorText.message(for: error, fallback: "操作失败，请稍后重试"))
            return false
        }
    }

    private func recordConfigurationError(_ message: String) {
        configurationError = message
        Self.logger.error("\(message, privacy: .public)")
    }

    func makeParameters() -> NeiroDSPSettings {
        var result = NeiroDSPDefaultSettings()
        result.revision = revision
        result.enabled = settings.isEnabled
        result.balance = settings.balance
        result.channelMode = Int32(settings.channelMode.rawValue)
        result.gainDB = effectiveGainDB
        result.eqEnabled = settings.eqEnabled
        settings.eqGains.withUnsafeBufferPointer { gains in
            NeiroDSPSetEQGains(&result, gains.baseAddress, UInt32(gains.count))
        }
        result.lowCutEnabled = settings.lowCutEnabled
        result.volumeThresholdEnabled = settings.volumeThresholdEnabled
        result.volumeThresholdMode = Int32(settings.volumeThresholdMode.rawValue)
        result.volumeLowerDB = settings.volumeLowerDB
        result.volumeUpperDB = settings.volumeUpperDB
        result.volumeTargetDB = settings.volumeTargetDB
        result.volumeMaxBoostDB = settings.volumeMaxBoostDB
        result.sceneMode = Int32(settings.sceneMode.rawValue)
        result.sceneMix = settings.sceneMix
        result.stereoWidth = settings.stereoWidth
        result.orbitEnabled = settings.orbitEnabled
        result.orbitSpeed = settings.orbitSpeed
        result.orbitDepth = settings.orbitDepth
        result.crossfeedEnabled = settings.crossfeedEnabled
        result.limiterEnabled = settings.limiterEnabled
        result.deEsserEnabled = settings.deEsserEnabled
        result.expanderEnabled = settings.expanderEnabled
        return result
    }

    private func publish() {
        revision &+= 1
        if revision == 0 { revision = 1 }
        var parameters = makeParameters()
        var publishFailed = false
        for attachment in attachments.values {
            if !NeiroDSPPublish(attachment.context, &parameters) {
                publishFailed = true
            }
        }
        if publishFailed { markFailed("音频处理器拒绝了调音参数。") }
    }
}
