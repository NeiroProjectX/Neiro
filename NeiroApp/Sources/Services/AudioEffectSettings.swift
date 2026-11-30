import Foundation
import SwiftUI

/// Persisted user intent. The graph separately tracks confirmed gain.
struct AudioEffectSettings: Codable, Equatable, Sendable {
    var isEnabled = false
    var balance: Float = 0
    var channelMode: ChannelMode = .normal
    var gainDB: Float = 0
    var eqEnabled = false
    var eqGains: [Float] = Array(repeating: 0, count: AudioEQBand.frequencies.count)
    /// 45 Hz 二阶高通；清掉耳机听不到的次声与直流漂移，独立于 `eqEnabled`。
    var lowCutEnabled = false
    var volumeThresholdEnabled = false
    var volumeThresholdMode: VolumeThresholdMode = .range
    var volumeLowerDB: Float = -24
    var volumeUpperDB: Float = -6
    var volumeTargetDB: Float = -18
    var volumeMaxBoostDB: Float = 6
    var sceneMode: AudioSceneMode = .off
    var sceneMix: Float = 0.5
    var stereoWidth: Float = 1
    var orbitEnabled = false
    var orbitSpeed: Float = 25
    var orbitDepth: Float = 0.6
    /// BS2B 交叉馈送：降低长时间戴耳机收听的疲劳感。
    var crossfeedEnabled = false
    /// 前瞻砖墙限制器：天花板 -0.3 dBFS / 前瞻 5 ms。
    var limiterEnabled = false
    /// 动态消齿音：4 kHz 以上分带，按 6.5 kHz 侧链能量动态压低，不做固定凹陷。
    var deEsserEnabled = false
    /// 底噪扩展门：低于 -54 dBFS 时向下扩展，带迟滞与平滑起停。
    var expanderEnabled = false
    /// 用户自定义预设。与上面各项同一份持久化，不另开真源。
    var userPresets: [AudioEffectPreset] = []
    /// 本次解码把六段曲线迁到了十段。读取方（`AudioEffectsSettingsStore`）据此把
    /// 规范化后的设置写回一次，迁移只发生一次；不参与编码，避免污染存储格式。
    private(set) var migratedLegacyEQGains = false

    init() {}

    /// `migratedLegacyEQGains` 是**解码过程的副产物**，不是用户设置的一部分，
    /// 因此不参与相等性判断：否则"刚从旧存储迁上来但内容完全相同"的设置会被判为不等，
    /// 保存后立刻再比较又相等，行为随读写路径漂移。
    static func == (lhs: AudioEffectSettings, rhs: AudioEffectSettings) -> Bool {
        lhs.isEnabled == rhs.isEnabled
            && lhs.balance == rhs.balance
            && lhs.channelMode == rhs.channelMode
            && lhs.gainDB == rhs.gainDB
            && lhs.eqEnabled == rhs.eqEnabled
            && lhs.eqGains == rhs.eqGains
            && lhs.lowCutEnabled == rhs.lowCutEnabled
            && lhs.volumeThresholdEnabled == rhs.volumeThresholdEnabled
            && lhs.volumeThresholdMode == rhs.volumeThresholdMode
            && lhs.volumeLowerDB == rhs.volumeLowerDB
            && lhs.volumeUpperDB == rhs.volumeUpperDB
            && lhs.volumeTargetDB == rhs.volumeTargetDB
            && lhs.volumeMaxBoostDB == rhs.volumeMaxBoostDB
            && lhs.sceneMode == rhs.sceneMode
            && lhs.sceneMix == rhs.sceneMix
            && lhs.stereoWidth == rhs.stereoWidth
            && lhs.orbitEnabled == rhs.orbitEnabled
            && lhs.orbitSpeed == rhs.orbitSpeed
            && lhs.orbitDepth == rhs.orbitDepth
            && lhs.crossfeedEnabled == rhs.crossfeedEnabled
            && lhs.limiterEnabled == rhs.limiterEnabled
            && lhs.deEsserEnabled == rhs.deEsserEnabled
            && lhs.expanderEnabled == rhs.expanderEnabled
            && lhs.userPresets == rhs.userPresets
    }

    /// 六段增益搬到十段频点。映射表在 C 侧（`NeiroDSPMigrateEQGains`），
    /// 这里只做定长转接，保证与 DSP 的频点表同源。
    static func migrateLegacyEQGains(_ legacy: [Float]) -> [Float] {
        var buffer = [Float](repeating: 0, count: AudioEQBand.legacyFrequencies.count)
        for index in buffer.indices { buffer[index] = legacy[index] }
        var migrated = [Float](repeating: 0, count: AudioEQBand.frequencies.count)
        buffer.withUnsafeBufferPointer { source in
            migrated.withUnsafeMutableBufferPointer { destination in
                NeiroDSPMigrateEQGains(source.baseAddress, destination.baseAddress)
            }
        }
        return migrated
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled, balance, channelMode, gainDB, eqEnabled, eqGains
        case lowCutEnabled
        case volumeThresholdEnabled, volumeThresholdMode, volumeLowerDB, volumeUpperDB
        case volumeTargetDB, volumeMaxBoostDB, sceneMode, sceneMix, stereoWidth
        case orbitEnabled, orbitSpeed, orbitDepth, userPresets
        case crossfeedEnabled, limiterEnabled
        case deEsserEnabled, expanderEnabled
    }

    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try values.decode(Bool.self, forKey: .isEnabled)
        balance = try values.decode(Float.self, forKey: .balance)
        channelMode = try values.decode(ChannelMode.self, forKey: .channelMode)
        gainDB = try values.decode(Float.self, forKey: .gainDB)
        eqEnabled = try values.decode(Bool.self, forKey: .eqEnabled)
        let storedEQGains = try values.decode([Float].self, forKey: .eqGains)
        if storedEQGains.count == AudioEQBand.frequencies.count {
            eqGains = storedEQGains
        } else if storedEQGains.count == AudioEQBand.legacyFrequencies.count {
            // 老用户存的是六段曲线。直接抛错会让他们的全部音效设置（不止均衡器）
            // 因为一个数组长度不符而整套回退默认值，代价太大；所以按频点搬运。
            eqGains = Self.migrateLegacyEQGains(storedEQGains)
            migratedLegacyEQGains = true
        } else {
            throw AudioEffectsSettingsError.invalidValue(
                "均衡器需要 \(AudioEQBand.frequencies.count) 个 -12…12 dB 的有效值")
        }
        // 旧 v1 只为缺少的新增字段使用默认值；已有字段的 null、错误类型和越界值仍报错。
        if values.contains(.lowCutEnabled) { lowCutEnabled = try values.decode(Bool.self, forKey: .lowCutEnabled) }
        if values.contains(.volumeThresholdEnabled) { volumeThresholdEnabled = try values.decode(Bool.self, forKey: .volumeThresholdEnabled) }
        if values.contains(.volumeThresholdMode) { volumeThresholdMode = try values.decode(VolumeThresholdMode.self, forKey: .volumeThresholdMode) }
        if values.contains(.volumeLowerDB) { volumeLowerDB = try values.decode(Float.self, forKey: .volumeLowerDB) }
        if values.contains(.volumeUpperDB) { volumeUpperDB = try values.decode(Float.self, forKey: .volumeUpperDB) }
        if values.contains(.volumeTargetDB) { volumeTargetDB = try values.decode(Float.self, forKey: .volumeTargetDB) }
        if values.contains(.volumeMaxBoostDB) { volumeMaxBoostDB = try values.decode(Float.self, forKey: .volumeMaxBoostDB) }
        if values.contains(.sceneMode) { sceneMode = try values.decode(AudioSceneMode.self, forKey: .sceneMode) }
        if values.contains(.sceneMix) { sceneMix = try values.decode(Float.self, forKey: .sceneMix) }
        if values.contains(.stereoWidth) { stereoWidth = try values.decode(Float.self, forKey: .stereoWidth) }
        if values.contains(.orbitEnabled) { orbitEnabled = try values.decode(Bool.self, forKey: .orbitEnabled) }
        if values.contains(.orbitSpeed) { orbitSpeed = try values.decode(Float.self, forKey: .orbitSpeed) }
        if values.contains(.orbitDepth) { orbitDepth = try values.decode(Float.self, forKey: .orbitDepth) }
        if values.contains(.userPresets) { userPresets = try values.decode([AudioEffectPreset].self, forKey: .userPresets) }
        if values.contains(.crossfeedEnabled) { crossfeedEnabled = try values.decode(Bool.self, forKey: .crossfeedEnabled) }
        if values.contains(.limiterEnabled) { limiterEnabled = try values.decode(Bool.self, forKey: .limiterEnabled) }
        if values.contains(.deEsserEnabled) { deEsserEnabled = try values.decode(Bool.self, forKey: .deEsserEnabled) }
        if values.contains(.expanderEnabled) { expanderEnabled = try values.decode(Bool.self, forKey: .expanderEnabled) }
        try validate()
    }

    func validate() throws {
        guard balance.isFinite, (-1...1).contains(balance) else {
            throw AudioEffectsSettingsError.invalidValue("左右平衡超出 -1…1")
        }
        guard gainDB.isFinite, (-24...12).contains(gainDB) else {
            throw AudioEffectsSettingsError.invalidValue("应用增益超出 -24…12 dB")
        }
        guard eqGains.count == AudioEQBand.frequencies.count,
              eqGains.allSatisfy({ $0.isFinite && (-12...12).contains($0) }) else {
            throw AudioEffectsSettingsError.invalidValue(
                "均衡器需要 \(AudioEQBand.frequencies.count) 个 -12…12 dB 的有效值")
        }
        guard volumeLowerDB.isFinite, (-60 ... -6).contains(volumeLowerDB),
              volumeUpperDB.isFinite, (-24...0).contains(volumeUpperDB),
              volumeLowerDB <= volumeUpperDB else {
            throw AudioEffectsSettingsError.invalidValue("音量下限需在 -60…-6 dB，上限需在 -24…0 dB，且下限不得超过上限")
        }
        guard volumeTargetDB.isFinite, (-36 ... -6).contains(volumeTargetDB),
              volumeMaxBoostDB.isFinite, (0...12).contains(volumeMaxBoostDB) else {
            throw AudioEffectsSettingsError.invalidValue("目标响度需在 -36…-6 dB，最大提升需在 0…12 dB")
        }
        guard sceneMix.isFinite, (0...1).contains(sceneMix) else {
            throw AudioEffectsSettingsError.invalidValue("场景混合比例超出 0…1")
        }
        guard stereoWidth.isFinite, (0...2).contains(stereoWidth) else {
            throw AudioEffectsSettingsError.invalidValue("立体声宽度超出 0…2")
        }
        guard orbitSpeed.isFinite, (0...90).contains(orbitSpeed),
              orbitDepth.isFinite, (0...1).contains(orbitDepth) else {
            throw AudioEffectsSettingsError.invalidValue("环绕速度需在 0…90 度/秒，深度需在 0…1")
        }
        guard userPresets.count <= AudioEffectPreset.maximumUserPresets else {
            throw AudioEffectsSettingsError.invalidValue(
                "自定义预设最多 \(AudioEffectPreset.maximumUserPresets) 个")
        }
        guard Set(userPresets.map(\.name)).count == userPresets.count else {
            throw AudioEffectsSettingsError.invalidValue("自定义预设名称不得重复")
        }
        // 名称来自用户输入并会写进存储，必须先在这里挡住空串与超长串，
        // 否则界面会出现无法点中的空行、存储里也会留下无法清除的孤儿条目。
        guard userPresets.allSatisfy({ name in
            !name.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && name.name.count <= AudioEffectPreset.maximumNameLength
        }) else {
            throw AudioEffectsSettingsError.invalidValue(
                "预设名称不得为空且不超过 \(AudioEffectPreset.maximumNameLength) 个字")
        }
    }
}

enum ChannelMode: Int, CaseIterable, Codable, Sendable {
    case normal = 0
    case swap = 1
    case leftOnly = 2
    case rightOnly = 3
    case mono = 4
}

/// RMS 音量调节策略；原始值与 C DSP 协议保持一致。
enum VolumeThresholdMode: Int, CaseIterable, Codable, Sendable {
    case range = 0
    case normalize = 1

    // 界面文案；LocalizedStringKey 才会查 Localizable.strings。
    var title: LocalizedStringKey {
        switch self {
        case .range: return "范围限制"
        case .normalize: return "响度归一"
        }
    }
}

/// 场景效果标识；原始值与 C DSP 协议保持一致。
enum AudioSceneMode: Int, CaseIterable, Codable, Sendable {
    case off = 0
    case bathroom = 1
    case underBlanket = 2
    case telephone = 3

    // 界面文案；LocalizedStringKey 才会查 Localizable.strings。
    var title: LocalizedStringKey {
        switch self {
        case .off: return "关闭"
        case .bathroom: return "浴室"
        case .underBlanket: return "被窝"
        case .telephone: return "电话"
        }
    }
}

enum AudioEQBand {
    /// 与 `AudioDSPCore.c` 的 `kEQFrequencies` 必须逐项一致（下标即 C 侧 section 编号）。
    static let frequencies: [Double] = [31, 60, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000]
    /// 六段时代的频点，仅用于迁移断言与文档。
    static let legacyFrequencies: [Double] = [60, 250, 1_000, 4_000, 8_000, 16_000]
}

enum AudioEQPreset: String, CaseIterable, Identifiable, Sendable {
    case flat, bassBoost, vocalEnhance, treble, sleepSoft, custom

    var id: String { rawValue }
    /// 界面文案：消费点为 `NeiroMenuButton`、`Text` 与 `.accessibilityValue`，
    /// 均可用 `Text(key)` 渲染，因此改类型后可跟随应用内语言。
    var title: LocalizedStringKey {
        switch self {
        case .flat: return "平直"
        case .bassBoost: return "低音增强"
        case .vocalEnhance: return "清晰人声"
        case .treble: return "高音清亮"
        case .sleepSoft: return "睡眠温和"
        case .custom: return "自定义"
        }
    }
    var gains: [Float]? {
        switch self {
        // 十段布局：[31, 60, 125, 250, 500, 1k, 2k, 4k, 8k, 16k]，对应频点映射增益。
        case .flat: return [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        case .bassBoost: return [0, 4, 0, 2, 0, 0, 0, 0, 0, 0]
        case .vocalEnhance: return [0, -2, 0, -1, 0, 2, 0, 2, -1, -2]
        case .treble: return [0, 0, 0, 0, 0, 0, 0, 1, 3, 3]
        case .sleepSoft: return [0, 0, 0, -1, 0, 0, 0, -2, -4, -6]
        case .custom: return nil
        }
    }
}
