import Foundation
import SwiftData

/// 设备本地的单次收听会话，按单调时钟增量累计时长。
///
/// Store 仅接受递增 revision，且不向已关闭会话写入。约束由写入层执行。
/// 事件时间与统计日由上层传入，模型仅持久化。
@Model
final class ListeningSession {
    /// 会话唯一 ID（UUID 字符串）。
    @Attribute(.unique) var sessionID: String
    var workID: Int
    /// 音轨 hash（可空，会话开始时可能无精确 hash）。
    var trackHash: String?
    var trackTitle: String
    var startedAt: Date
    /// 会话结束时间（nil = active，closed 后非 nil）。
    var endedAt: Date?
    /// 会话内累计收听秒数（仅累加上层传入的 delta）。
    var listenSeconds: Double
    var isClosed: Bool
    /// 会话事件 revision（单调递增，active tick 推进，close 时设置）。
    var revision: Int
    var createdAt: Date
    var updatedAt: Date

    // MARK: - 离线展示与统计
    var workTitle: String
    var circleName: String
    var sourceID: String
    /// 最近一次活跃时间（tick 更新，便于统计"最近 N 天活跃会话"）。
    var lastActiveAt: Date
    /// 会话内播放过的音轨数（上层可在切轨时累计）。
    var trackCount: Int
    var completed: Bool
    /// 创建时由统计策略固化的日期，用于跨时区稳定归组。
    var statisticalDay: String
    /// 离线展示用封面 URL，缺失时允许后续补全。
    /// 声明默认空串，使旧数据库可通过 SwiftData 轻量迁移补齐字段。
    var artworkURL: String = ""

    init(sessionID: String,
         workID: Int,
         trackHash: String?,
         trackTitle: String,
         startedAt: Date,
         endedAt: Date? = nil,
         listenSeconds: Double = 0,
         isClosed: Bool = false,
         revision: Int = 0,
         createdAt: Date,
         updatedAt: Date,
         workTitle: String = "",
         circleName: String = "",
         sourceID: String = "",
         lastActiveAt: Date? = nil,
         trackCount: Int = 0,
         completed: Bool = false,
         statisticalDay: String = "",
         artworkURL: String = "") {
        self.sessionID = sessionID
        self.workID = workID
        self.trackHash = trackHash
        self.trackTitle = trackTitle
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.listenSeconds = listenSeconds
        self.isClosed = isClosed
        self.revision = revision
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.workTitle = workTitle
        self.circleName = circleName
        self.sourceID = sourceID
        self.lastActiveAt = lastActiveAt ?? startedAt
        self.trackCount = trackCount
        self.completed = completed
        self.statisticalDay = statisticalDay
        self.artworkURL = artworkURL
    }
}

/// 收听会话的不可变值快照，可安全跨 actor 传递。
/// 在 Store 的有效上下文内映射，避免向界面暴露非 `Sendable` 的 SwiftData 模型。
struct ListeningSessionRecord: Sendable, Equatable {
    let sessionID: String
    let workID: Int
    let trackHash: String?
    let trackTitle: String
    let startedAt: Date
    let endedAt: Date?
    let listenSeconds: Double
    let isClosed: Bool
    let revision: Int
    let createdAt: Date
    let updatedAt: Date
    let workTitle: String
    let circleName: String
    let sourceID: String
    let lastActiveAt: Date
    let trackCount: Int
    let completed: Bool
    let statisticalDay: String
    /// 离线封面地址；空串表示元数据缺失，允许后续补全。
    let artworkURL: String

    init(from s: ListeningSession) {
        self.sessionID = s.sessionID
        self.workID = s.workID
        self.trackHash = s.trackHash
        self.trackTitle = s.trackTitle
        self.startedAt = s.startedAt
        self.endedAt = s.endedAt
        self.listenSeconds = s.listenSeconds
        self.isClosed = s.isClosed
        self.revision = s.revision
        self.createdAt = s.createdAt
        self.updatedAt = s.updatedAt
        self.workTitle = s.workTitle
        self.circleName = s.circleName
        self.sourceID = s.sourceID
        self.lastActiveAt = s.lastActiveAt
        self.trackCount = s.trackCount
        self.completed = s.completed
        self.statisticalDay = s.statisticalDay
        self.artworkURL = s.artworkURL
    }
}
