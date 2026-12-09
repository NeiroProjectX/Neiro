import Foundation

/// 按首次事件、作品或统计日变化及静默超过 `splitInterval`（默认 30 分钟）判定会话切分；旧会话关闭与新会话创建由上层协调。
struct SessionSplitPolicy: Sendable {
    let splitInterval: TimeInterval

    init(splitInterval: TimeInterval = 1800) {
        self.splitInterval = splitInterval
    }

    /// 首次事件、作品变化、已知统计日变化或静默严格超过 `splitInterval` 时返回 `true`。
    ///
    /// - Parameters:
    ///   - previousWorkID: 上次事件作品 ID，`nil` 视为首次会话。
    ///   - currentWorkID: 当前事件作品 ID。
    ///   - previousStatisticalDay: 上次事件的统计日（由 `StatisticsDayPolicy` 派生）；`nil` 或空串视为未知，不触发切分。
    ///   - currentStatisticalDay: 当前事件的统计日；空串视为未知，不触发切分。
    ///   - lastEventAt: 上次事件时间，`nil` 视为首次会话。
    ///   - currentAt: 当前事件时间。
    func shouldSplit(previousWorkID: Int?,
                     currentWorkID: Int,
                     previousStatisticalDay: String?,
                     currentStatisticalDay: String,
                     lastEventAt: Date?,
                     currentAt: Date) -> Bool {
        guard let last = lastEventAt, let prevWork = previousWorkID else { return true }
        if prevWork != currentWorkID { return true }
        // 空统计日视为未知，不据此切分会话。
        if let prev = previousStatisticalDay, !prev.isEmpty,
           !currentStatisticalDay.isEmpty, prev != currentStatisticalDay {
            return true
        }
        return currentAt.timeIntervalSince(last) > splitInterval
    }

    /// 仅按静默间隔超过 `splitInterval` 或缺失上次事件时间判定是否切分（用于无作品与统计日上下文的场景）。
    func shouldSplit(lastEventAt: Date?, currentAt: Date) -> Bool {
        guard let last = lastEventAt else { return true }
        return currentAt.timeIntervalSince(last) > splitInterval
    }
}
