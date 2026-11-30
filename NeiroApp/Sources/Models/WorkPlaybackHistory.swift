import Foundation
import SwiftData

/// 按作品汇总的本地收听历史，保存累计时长与最近播放快照。
///
/// 时长增量与事件时间由上层提供；Store 独立维护增量、快照和删除门禁。
/// Store 按唯一 workID 更新记录；展示元数据支持离线读取。
@Model
final class WorkPlaybackHistory {
    @Attribute(.unique) var workID: Int

    /// 累计实际收听秒数（仅累加上层传入的 monotonic delta，不自行推导）。
    var totalListenSeconds: Double
    var playCount: Int

    /// 最近一次播放的音轨 hash（asmr.one 文件树节点 hash，`workID/fileId`）。
    /// 用于"继续收听"时按 workID + trackHash 精确匹配断点；nil 表示无精确音轨标识。
    var lastTrackHash: String?
    var lastTrackTitle: String
    /// 最近一次播放位置（秒）。
    var lastPosition: Double
    /// 最近一次音轨总时长（秒）。
    var lastDuration: Double
    /// 最近一次播放时间（event 携带，Store 不自行 Date()）。
    var lastPlayedAt: Date

    // MARK: - 离线展示与恢复
    /// 作品标题（离线展示用，不依赖网络拉取 Work）。
    var workTitle: String
    var circleName: String
    var sourceID: String
    var queueIndex: Int
    var queueCount: Int
    /// 播放完成标志，参与继续收听资格判断。
    var completed: Bool

    var createdAt: Date
    var updatedAt: Date

    init(workID: Int,
         totalListenSeconds: Double = 0,
         playCount: Int = 0,
         lastTrackHash: String? = nil,
         lastTrackTitle: String = "",
         lastPosition: Double = 0,
         lastDuration: Double = 0,
         lastPlayedAt: Date,
         workTitle: String = "",
         circleName: String = "",
         sourceID: String = "",
         queueIndex: Int = 0,
         queueCount: Int = 0,
         completed: Bool = false,
         createdAt: Date,
         updatedAt: Date) {
        self.workID = workID
        self.totalListenSeconds = totalListenSeconds
        self.playCount = playCount
        self.lastTrackHash = lastTrackHash
        self.lastTrackTitle = lastTrackTitle
        self.lastPosition = lastPosition
        self.lastDuration = lastDuration
        self.lastPlayedAt = lastPlayedAt
        self.workTitle = workTitle
        self.circleName = circleName
        self.sourceID = sourceID
        self.queueIndex = queueIndex
        self.queueCount = queueCount
        self.completed = completed
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// 播放历史的不可变值快照，可安全跨 actor 传递。
/// 在 Store 的有效上下文内映射，避免向界面暴露非 `Sendable` 的 SwiftData 模型。
struct WorkPlaybackHistoryRecord: Sendable, Equatable {
    let workID: Int
    let totalListenSeconds: Double
    let playCount: Int
    let lastTrackHash: String?
    let lastTrackTitle: String
    let lastPosition: Double
    let lastDuration: Double
    let lastPlayedAt: Date
    let workTitle: String
    let circleName: String
    let sourceID: String
    let queueIndex: Int
    let queueCount: Int
    let completed: Bool
    let createdAt: Date
    let updatedAt: Date

    init(from h: WorkPlaybackHistory) {
        self.workID = h.workID
        self.totalListenSeconds = h.totalListenSeconds
        self.playCount = h.playCount
        self.lastTrackHash = h.lastTrackHash
        self.lastTrackTitle = h.lastTrackTitle
        self.lastPosition = h.lastPosition
        self.lastDuration = h.lastDuration
        self.lastPlayedAt = h.lastPlayedAt
        self.workTitle = h.workTitle
        self.circleName = h.circleName
        self.sourceID = h.sourceID
        self.queueIndex = h.queueIndex
        self.queueCount = h.queueCount
        self.completed = h.completed
        self.createdAt = h.createdAt
        self.updatedAt = h.updatedAt
    }
}
