import Foundation

/// 可跨 actor 传递的不可变播放持久化事件；增量与快照独立校验全局 revision 且共用删除门禁。
/// 收听增量基于单调时钟，事件日期由上层捕获。
public enum PlaybackPersistenceEvent: Sendable {
    /// 累计收听时长和播放次数，并更新展示元数据，不修改位置快照。
    /// 仅接受大于增量门禁与删除门禁的 revision，避免重放时重复累计。
    case historyDelta(workID: Int,
                      deltaSeconds: Double,
                      deltaPlays: Int,
                      track: PlaybackTrackRef,
                      revision: Int,
                      at: Date)

    /// 更新最近播放快照，不修改累计值。
    /// 快照门禁独立于增量门禁，但同样受删除门禁约束。
    case historySnapshot(workID: Int,
                         snapshot: PlaybackHistorySnapshot,
                         revision: Int,
                         at: Date)

    /// 删除作品历史并更新两类写入共享的门禁；更大的 revision 允许重新写入。
    case clearHistory(workID: Int, revision: Int, at: Date)

    /// 创建收听会话；已存在的 sessionID 不覆盖，包括已关闭会话。
    /// 统计日必须非空，初始音轨数至少为一，避免生成不完整的统计记录。
    case sessionStart(workID: Int,
                      track: PlaybackTrackRef,
                      sessionID: String,
                      startedAt: Date,
                      statisticalDay: String,
                      initialTrackCount: Int,
                      revision: Int)

    /// 为活跃会话累计收听增量，写入层拒绝旧 revision 及已关闭会话。
    case sessionTick(sessionID: String,
                     deltaSeconds: Double,
                     revision: Int,
                     at: Date)

    /// 以更大的 revision 关闭会话，后续重复或迟到事件不予写入。
    case sessionClose(sessionID: String,
                      endedAt: Date,
                      revision: Int)
}

/// 持久化事件使用的音轨标识与离线展示元数据，不持有媒体框架对象。
public struct PlaybackTrackRef: Sendable, Equatable {
    public let workID: Int
    /// 音轨 hash（`workID/fileId`），可空。
    public let trackHash: String?
    public let trackTitle: String
    public let workTitle: String
    public let circleName: String
    public let sourceID: String
    /// 作品封面 URL（事件管道携带，供新会话写入 artworkURL；空串表示缺失）。
    public let artworkURL: String
    public let queueIndex: Int
    public let queueCount: Int
    public let completed: Bool

    public init(workID: Int,
                trackHash: String?,
                trackTitle: String,
                workTitle: String = "",
                circleName: String = "",
                sourceID: String = "",
                artworkURL: String = "",
                queueIndex: Int = 0,
                queueCount: Int = 0,
                completed: Bool = false) {
        self.workID = workID
        self.trackHash = trackHash
        self.trackTitle = trackTitle
        self.workTitle = workTitle
        self.circleName = circleName
        self.sourceID = sourceID
        self.artworkURL = artworkURL
        self.queueIndex = queueIndex
        self.queueCount = queueCount
        self.completed = completed
    }
}

/// 最近播放状态的不可变快照，用于覆盖历史快照字段，不修改累计值。
public struct PlaybackHistorySnapshot: Sendable, Equatable {
    public let workID: Int
    public let trackHash: String?
    public let trackTitle: String
    /// 最近播放位置（秒）。
    public let position: Double
    /// 音轨总时长（秒）。
    public let duration: Double
    public let playedAt: Date
    public let workTitle: String
    public let circleName: String
    public let sourceID: String
    /// 作品封面 URL（与事件管线快照字段对齐，空串表示缺失；当前 `WorkPlaybackHistory` 不持久化此字段）。
    public let artworkURL: String
    public let queueIndex: Int
    public let queueCount: Int
    public let completed: Bool
    /// 备份还原携带的权威累计时长；nil 表示沿用增量累计，不覆盖既有记录。
    public let totalListenSeconds: Double?
    /// 备份还原携带的权威播放次数；nil 表示沿用增量累计，不覆盖既有记录。
    public let playCount: Int?

    public init(workID: Int,
                trackHash: String?,
                trackTitle: String,
                position: Double,
                duration: Double,
                playedAt: Date,
                workTitle: String = "",
                circleName: String = "",
                sourceID: String = "",
                artworkURL: String = "",
                queueIndex: Int = 0,
                queueCount: Int = 0,
                completed: Bool = false,
                totalListenSeconds: Double? = nil,
                playCount: Int? = nil) {
        self.workID = workID
        self.trackHash = trackHash
        self.trackTitle = trackTitle
        self.position = position
        self.duration = duration
        self.playedAt = playedAt
        self.workTitle = workTitle
        self.circleName = circleName
        self.sourceID = sourceID
        self.artworkURL = artworkURL
        self.queueIndex = queueIndex
        self.queueCount = queueCount
        self.completed = completed
        self.totalListenSeconds = totalListenSeconds
        self.playCount = playCount
    }
}

// MARK: - 播放器侧输入快照与协调器事件

/// 播放器捕获的不可变状态快照，供持久化协调器消费以避免读取播放器私有状态。
/// `monotonicUptimeMs` 仅用于计算收听增量（不乘播放速率），`wallDate` 用于统计归属与会话切分。
public struct PlaybackPlayerSnapshot: Sendable, Equatable {
    /// 播放器捕获的代次，用于协调器拒绝过期事件。
    public let generation: Int
    public let workID: Int
    public let trackID: String
    /// 音轨 hash（`AudioTrack.hash`，`workID/fileId`），可空。
    public let trackHash: String?
    public let trackTitle: String
    public let workTitle: String
    public let circleName: String
    /// 作品真实番号（离线展示用，默认空串表示缺失）。
    public let sourceID: String
    /// 作品封面 URL（从 AudioTrack.artworkUrl 写入，供新会话创建时持久化；空串表示缺失）。
    public let artworkURL: String
    /// 是否正在实际播放（rate>0 且非缓冲/暂停）。
    public let isActuallyPlaying: Bool
    /// 媒体内容当前位置（秒）。
    public let position: Double
    /// 音轨总时长（秒）。
    public let duration: Double
    /// monotonic uptime 快照（毫秒），用于 delta 计算。
    public let monotonicUptimeMs: Int64
    /// 墙钟时间快照，用于统计日/显示/lastPlayedAt。
    public let wallDate: Date
    public let queueIndex: Int
    /// 队列总数（展示用，0 表示未知队列）。
    public let queueCount: Int
    /// 播放速率（仅记录，不乘入 delta）。
    public let speed: Float
    /// 是否参与完整收听会话统计与日历/偏好雷达；本地作品为 `false`（仅写续听快照与断点）。
    public let persistsSession: Bool
    /// 是否写入 `WorkPlaybackHistory` 与主站断点表；自建目录单曲为 `false`（只写会话统计，续播断点由目录库独立管理）。
    public let persistsHistory: Bool

    public init(generation: Int,
                workID: Int,
                trackID: String,
                trackHash: String?,
                trackTitle: String,
                workTitle: String = "",
                circleName: String = "",
                sourceID: String = "",
                artworkURL: String = "",
                isActuallyPlaying: Bool = false,
                position: Double = 0,
                duration: Double = 0,
                monotonicUptimeMs: Int64 = 0,
                wallDate: Date = Date(timeIntervalSince1970: 0),
                queueIndex: Int = 0,
                queueCount: Int = 0,
                speed: Float = 1,
                persistsSession: Bool = true,
                persistsHistory: Bool = true) {
        self.generation = generation
        self.workID = workID
        self.trackID = trackID
        self.trackHash = trackHash
        self.trackTitle = trackTitle
        self.workTitle = workTitle
        self.circleName = circleName
        self.sourceID = sourceID
        self.artworkURL = artworkURL
        self.isActuallyPlaying = isActuallyPlaying
        self.position = position
        self.duration = duration
        self.monotonicUptimeMs = monotonicUptimeMs
        self.wallDate = wallDate
        self.queueIndex = queueIndex
        self.queueCount = queueCount
        self.speed = speed
        self.persistsSession = persistsSession
        self.persistsHistory = persistsHistory
    }

    func withGeneration(_ newGeneration: Int) -> PlaybackPlayerSnapshot {
        PlaybackPlayerSnapshot(
            generation: newGeneration,
            workID: workID,
            trackID: trackID,
            trackHash: trackHash,
            trackTitle: trackTitle,
            workTitle: workTitle,
            circleName: circleName,
            sourceID: sourceID,
            artworkURL: artworkURL,
            isActuallyPlaying: isActuallyPlaying,
            position: position,
            duration: duration,
            monotonicUptimeMs: monotonicUptimeMs,
            wallDate: wallDate,
            queueIndex: queueIndex,
            queueCount: queueCount,
            speed: speed,
            persistsSession: persistsSession,
            persistsHistory: persistsHistory
        )
    }
}

/// 驱动历史、会话与断点写入的播放器生命周期事件；仅实际播放采样计入单调时钟增量。
/// 跳转、暂停及中断须重置计时基线，过期代次由协调器丢弃。
public enum PlaybackCoordinatorEvent: Sendable, Equatable {
    case prepared(PlaybackPlayerSnapshot)
    case started(PlaybackPlayerSnapshot)
    case tick(PlaybackPlayerSnapshot)
    case seekCommitted(PlaybackPlayerSnapshot)
    case paused(PlaybackPlayerSnapshot)
    case stopped(PlaybackPlayerSnapshot)
    case trackWillChange(PlaybackPlayerSnapshot)
    case trackEnded(PlaybackPlayerSnapshot)
    case background(PlaybackPlayerSnapshot)
    case interruption(PlaybackPlayerSnapshot)
    case routeChange(PlaybackPlayerSnapshot)

    func withGeneration(_ newGeneration: Int) -> PlaybackCoordinatorEvent {
        let updated = snapshot.withGeneration(newGeneration)
        switch self {
        case .prepared: return .prepared(updated)
        case .started: return .started(updated)
        case .tick: return .tick(updated)
        case .seekCommitted: return .seekCommitted(updated)
        case .paused: return .paused(updated)
        case .stopped: return .stopped(updated)
        case .trackWillChange: return .trackWillChange(updated)
        case .trackEnded: return .trackEnded(updated)
        case .background: return .background(updated)
        case .interruption: return .interruption(updated)
        case .routeChange: return .routeChange(updated)
        }
    }
}
