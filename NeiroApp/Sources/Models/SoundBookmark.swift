import Foundation

// MARK: - 声音打点与拾遗胶囊模型（同表同源）

/// 打点分类（严格双字规范，专属不重复 SF Symbol 图标）。
enum SoundBookmarkCategory: String, Codable, CaseIterable, Sendable, Identifiable {
    case custom         // 标记
    case climax         // 绝顶
    case breath         // 吐息
    case heartbeat      // 心跳
    case healing        // 治愈
    case masturbation   // 自慰
    case discipline     // 调教
    case earLicking     // 舔耳
    case earCleaning    // 掏耳
    case whisper        // 耳语
    case kiss           // 亲吻
    case panting        // 喘息
    case hypnosis       // 催眠
    case sleep          // 哄睡
    case edging         // 寸止
    case prelude        // 前戏

    var id: String { rawValue }

    var title: String {
        switch self {
        case .custom: return NeiroLocalization.string("标记")
        case .climax: return NeiroLocalization.string("绝顶")
        case .breath: return NeiroLocalization.string("吐息")
        case .heartbeat: return NeiroLocalization.string("心跳")
        case .healing: return NeiroLocalization.string("治愈")
        case .masturbation: return NeiroLocalization.string("自慰")
        case .discipline: return NeiroLocalization.string("调教")
        case .earLicking: return NeiroLocalization.string("舔耳")
        case .earCleaning: return NeiroLocalization.string("掏耳")
        case .whisper: return NeiroLocalization.string("耳语")
        case .kiss: return NeiroLocalization.string("亲吻")
        case .panting: return NeiroLocalization.string("喘息")
        case .hypnosis: return NeiroLocalization.string("催眠")
        case .sleep: return NeiroLocalization.string("哄睡")
        case .edging: return NeiroLocalization.string("寸止")
        case .prelude: return NeiroLocalization.string("前戏")
        }
    }

    var iconName: String {
        switch self {
        case .custom: return "tag.fill"
        case .climax: return "flame.fill"
        case .breath: return "wind"
        case .heartbeat: return "waveform.path.ecg"
        case .healing: return "sun.max.fill"
        case .masturbation: return "drop.fill"
        case .discipline: return "speaker.wave.3.fill"
        case .earLicking: return "ear.and.waveform"
        case .earCleaning: return "ear"
        case .whisper: return "ellipsis.bubble.fill"
        case .kiss: return "mouth.fill"
        case .panting: return "waveform.path"
        case .hypnosis: return "circle.hexagongrid.fill"
        case .sleep: return "moon.stars.fill"
        case .edging: return "pause.circle.fill"
        case .prelude: return "sparkles"
        }
    }

    // 反序列化未知分类时回退为 .custom
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self = SoundBookmarkCategory(rawValue: raw) ?? .custom
    }
}

/// 声音打点与拾遗胶囊。
///
/// **同表同源设计**：
/// - 单点时间戳书签（F06）：`endMs == nil`，点击瞬间 Seek 直达；
/// - 拾遗胶囊区间（F10）：`endMs != nil`，支持 A-B 循环随点随听。
///
/// **仅限主站约束**：仅对主站作品（整数 `workID` + `"workId/fileId"` 格式的 `trackHash`）建立书签。
struct SoundBookmark: Codable, Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let workID: Int
    let sourceID: String
    let workTitle: String
    let circleName: String
    let trackHash: String
    let trackTitle: String
    let trackDuration: Double
    let startMs: Int64
    let endMs: Int64?
    var category: SoundBookmarkCategory
    var note: String
    let createdAt: Date

    init(id: UUID = UUID(),
         workID: Int,
         sourceID: String = "",
         workTitle: String = "",
         circleName: String = "",
         trackHash: String,
         trackTitle: String = "",
         trackDuration: Double = 0,
         startMs: Int64,
         endMs: Int64? = nil,
         category: SoundBookmarkCategory = .climax,
         note: String = "",
         createdAt: Date = Date()) {
        self.id = id
        self.workID = workID
        self.sourceID = sourceID
        self.workTitle = workTitle
        self.circleName = circleName
        self.trackHash = trackHash
        self.trackTitle = trackTitle
        self.trackDuration = trackDuration
        self.startMs = max(0, startMs)
        if let end = endMs, end > startMs {
            self.endMs = end
        } else {
            self.endMs = nil
        }
        self.category = category
        self.note = note
        self.createdAt = createdAt
    }

    /// 是否为区间胶囊（F10）。
    var isCapsule: Bool { endMs != nil }

    /// 是否为整轨胶囊（当 startMs == 0 且 endMs != nil 且接近 trackDuration 时为 true）。
    var isFullTrack: Bool {
        guard let endMs, startMs == 0 else { return false }
        guard trackDuration > 0 else { return false }
        let durationMs = trackDuration * 1000.0
        return abs(Double(endMs) - durationMs) <= 2000.0 || Double(endMs) >= (durationMs - 1000.0)
    }

    /// 格式化 RJ 番号显示（优先 sourceID，缺失时以 RJ%06d 格式化 workID）。
    var displayRJ: String {
        let trimmed = sourceID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed.uppercased().hasPrefix("RJ") ? trimmed.uppercased() : "RJ\(trimmed)"
        }
        return String(format: "RJ%06d", workID)
    }

    /// 起始位置（秒）。
    var startSeconds: Double { Double(startMs) / 1000.0 }

    /// 结束位置（秒）。
    var endSeconds: Double? { endMs.map { Double($0) / 1000.0 } }

    /// 区间长度（毫秒）。
    var lengthMs: Int64 {
        guard let endMs else { return 0 }
        return max(0, endMs - startMs)
    }

    /// 校验后的 A-B 循环切片，越界或长度不足 1 秒时返回 nil。整轨胶囊不作为切片循环。
    var validatedSlice: Slice? {
        guard !isFullTrack else { return nil }
        guard let endMs else { return nil }
        let durMs = SliceLoopTime.milliseconds(from: trackDuration) ?? 0
        return Slice.validated(a: startMs, b: endMs, durationMs: durMs)
    }
}
