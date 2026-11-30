import Foundation
import SwiftData

/// 按作品 ID 和音轨 hash 精确定位的本地播放断点，退出登录后仍保留。
/// 写入层依赖 hash 精确匹配；标题仅作展示，避免恢复到同名音轨。
@Model
final class PlaybackCheckpoint {
    /// `workID|trackHash` 唯一键。
    @Attribute(.unique) var key: String
    var workID: Int
    /// 音轨 hash（asmr.one 文件树节点的 hash，形如 `workID/fileId`）。
    var trackHash: String
    var trackTitle: String
    /// 播放位置（秒）。
    var position: Double
    /// 音轨总时长（秒）。
    var duration: Double
    var queueIndex: Int
    var updatedAt: Date

    init(key: String,
         workID: Int,
         trackHash: String,
         trackTitle: String,
         position: Double,
         duration: Double,
         queueIndex: Int,
         updatedAt: Date) {
        self.key = key
        self.workID = workID
        self.trackHash = trackHash
        self.trackTitle = trackTitle
        self.position = position
        self.duration = duration
        self.queueIndex = queueIndex
        self.updatedAt = updatedAt
    }
}

/// 断点的不可变读取快照：`@Model` 实体绑定创建它的 `ModelContext`，
/// 跨 actor 传出后上下文可能已销毁，属性访问会失败。读取查询一律返回此结构。
struct PlaybackCheckpointRecord: Sendable, Equatable {
    let workID: Int
    let trackHash: String
    let trackTitle: String
    let position: Double
    let duration: Double
    let queueIndex: Int
    let updatedAt: Date

    init(workID: Int,
         trackHash: String,
         trackTitle: String,
         position: Double,
         duration: Double,
         queueIndex: Int,
         updatedAt: Date) {
        self.workID = workID
        self.trackHash = trackHash
        self.trackTitle = trackTitle
        self.position = position
        self.duration = duration
        self.queueIndex = queueIndex
        self.updatedAt = updatedAt
    }

    /// 仅在创建实体的上下文仍然存活时调用。
    init(_ checkpoint: PlaybackCheckpoint) {
        self.init(workID: checkpoint.workID,
                  trackHash: checkpoint.trackHash,
                  trackTitle: checkpoint.trackTitle,
                  position: checkpoint.position,
                  duration: checkpoint.duration,
                  queueIndex: checkpoint.queueIndex,
                  updatedAt: checkpoint.updatedAt)
    }
}
