import Foundation
import SwiftUI

/// 用户自定义预设：现有 `AudioEffectSettings` 的具名快照。
///
/// 不另建 `ObservableObject` + Documents/JSON 单例：本仓库全用 `@Observable`，
/// 设置只由 `AudioEffectSettings` 驱动。预设跟着同一份设置一起持久化，
/// 因此不存在"设置以谁为准"的第二个真源。
///
/// 快照里不含 `userPresets` 本身（应用时会保留当前列表），否则一个预设会递归
/// 内嵌整棵预设树，存储体积随使用次数指数增长。
struct AudioEffectPreset: Codable, Equatable, Identifiable, Sendable {
    /// 名称上限：够长到能描述场景，又能在卡片的一行里显示完整。
    static let maximumNameLength = 24
    /// 上限用于挡住异常存储与失控写入；正常使用远到不了。
    static let maximumUserPresets = 30

    var name: String
    var snapshot: AudioEffectSettings

    var id: String { name }

    init(name: String, snapshot: AudioEffectSettings) {
        var copy = snapshot
        copy.userPresets = []
        self.name = name
        self.snapshot = copy
    }

    /// 从当前设置里摘出一个预设；名称已去空白。
    static func capture(name: String, from settings: AudioEffectSettings) -> AudioEffectPreset {
        AudioEffectPreset(name: name.trimmingCharacters(in: .whitespacesAndNewlines), snapshot: settings)
    }

    /// 把快照合并回一份设置。保留调用方自己的预设列表，避免应用预设时把用户的
    /// 其它自定义预设一起冲掉。
    func applied(to settings: AudioEffectSettings) -> AudioEffectSettings {
        var result = snapshot
        result.userPresets = settings.userPresets
        return result
    }
}

/// 出厂预设。
///
/// 与 `AudioEQPreset` 的关系：`AudioEQPreset` 只有 6 段 EQ 曲线，是均衡器页面用的
/// "曲线选择器"；出厂预设是**整份设置的快照**（EQ + 声道 + 阈值 + 场景 + 立体声），
/// 因此后者包含前者而非取代它——预设的 EQ 部分直接复用 `AudioEQPreset.gains`，
/// 两条路径不会各自维护一份曲线。
enum AudioEffectFactoryPreset: String, CaseIterable, Identifiable, Sendable {
    /// 直通：全部效果归零，用来快速回到"什么都没加"的对照状态。
    case bypass
    /// 贴耳温润：低频略降、中高频轻抬，适合近距离耳语素材，避免 60 Hz 嗡声糊住细节。
    case intimate
    /// 深度助眠：削掉高频毛刺、压低整体响度并收窄声场，长时间听不刺激。
    case sleepDeep
    /// 清晰人声：抬中人声清晰度，压低齿音易聚集的高频，适合播客式独白。
    case clearVoice

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .bypass: return "直通"
        case .intimate: return "贴耳温润"
        case .sleepDeep: return "深度助眠"
        case .clearVoice: return "清晰人声"
        }
    }

    /// 解析后的名称。需要拼进 `String`（预设名输入框、无障碍标签）时用它，
    /// `LocalizedStringKey` 只在 `Text` 里才会查表。
    var localizedName: String { NeiroLocalization.string(nameKey) }

    /// 中文原文，同时是 `.strings` 的键。
    var nameKey: String {
        switch self {
        case .bypass: return "直通"
        case .intimate: return "贴耳温润"
        case .sleepDeep: return "深度助眠"
        case .clearVoice: return "清晰人声"
        }
    }

    /// 卡片里的一句话说明，讲清这条预设对听感做了什么。
    var detail: LocalizedStringKey {
        switch self {
        case .bypass: return "不添加任何音效 用作对照"
        case .intimate: return "削去低频嗡声 轻抬中高频 贴近耳语质感"
        case .sleepDeep: return "柔化高频 收窄声场 降低刺激感"
        case .clearVoice: return "抬升人声清晰度 抑制齿音"
        }
    }

    /// 说明文案的中文原文，同时是 `.strings` 的键。
    /// 与 `nameKey` 一样单独暴露：键完整性测试与补表脚本都要求拿到**键**本身，
    /// 而不是按当前应用语言解析后的文本（那在英文环境下就查不到中文键了）。
    var detailKey: String {
        switch self {
        case .bypass: return "不添加任何音效 用作对照"
        case .intimate: return "削去低频嗡声 轻抬中高频 贴近耳语质感"
        case .sleepDeep: return "柔化高频 收窄声场 降低刺激感"
        case .clearVoice: return "抬升人声清晰度 抑制齿音"
        }
    }

    func snapshot() -> AudioEffectSettings {
        var settings = AudioEffectSettings()
        settings.isEnabled = true
        // 十段布局 [31, 60, 125, 250, 500, 1k, 2k, 4k, 8k, 16k]：
        // 出厂预设只动真正需要的频点，其余留零，避免 10 段叠加出过量。
        switch self {
        case .bypass:
            break
        case .intimate:
            settings.eqEnabled = true
            // 抬 2k–8k 的"耳语质感"，同时收一点 31/60 Hz 的低频轰鸣。
            settings.eqGains = [-1, 1, 0, 1, 1, 1, 2, 2, 1, 0]
            settings.stereoWidth = 1.1
        case .sleepDeep:
            settings.eqEnabled = true
            // 31/60 Hz 给一点低频体感（心跳、呼吸），2k 以上逐级下压。
            settings.eqGains = [1, 1, 0, 0, -1, -1, -2, -3, -5, -6]
            settings.stereoWidth = 0.85
            settings.gainDB = -2
            // 助眠场景最需要的是"不刺耳"：交叉馈送降低双耳分离感，限制器兜住瞬态。
            settings.crossfeedEnabled = true
            settings.limiterEnabled = true
        case .clearVoice:
            settings.eqEnabled = true
            // 抬 1k–4k 的清晰度，压 31/60 Hz 与 16k 的齿音与轰鸣。
            settings.eqGains = [-2, -3, -1, -2, 0, 1, 2, 3, 1, -2]
            settings.stereoWidth = 1
            settings.limiterEnabled = true
        }
        return settings
    }
}
