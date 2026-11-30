import Foundation

/// 根据作品、统计日或静默间隔判断是否应切分收听会话。
/// 首次事件、作品或统计日变化、静默严格超过三十分钟时切分；时间由调用方提供。
/// 旧会话关闭与新会话创建由上层协调。
struct SessionSplitPolicy: Sendable {
    let splitInterval: TimeInterval

    init(splitInterval: TimeInterval = 1800) {
        self.splitInterval = splitInterval
    }

    /// 首次事件、作品变化、已知统计日变化或静默超过阈值时开始新会话。
    ///
    /// - Parameters:
    ///   - previousWorkID: 上次事件的作品 ID；nil 视为首次。
    ///   - currentWorkID: 当前事件的作品 ID。
    ///   - previousStatisticalDay: 上次事件的统计日（由 StatisticsDayPolicy 派生）。
    ///   - currentStatisticalDay: 当前事件的统计日。
    ///   - lastEventAt: 上次事件时间；nil 视为首次。
    ///   - currentAt: 当前事件时间。
    /// - Returns: 是否应切分新会话。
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

    /// 简化入口：仅按静默间隔判定（保留向后兼容，用于无作品/统计日信息的场景）。
    /// - Parameters:
    ///   - lastEventAt: 上次事件时间；nil 视为必须开始新会话。
    ///   - currentAt: 当前事件时间。
    /// - Returns: 间隔超过阈值或无上次事件时返回 true。
    func shouldSplit(lastEventAt: Date?, currentAt: Date) -> Bool {
        guard let last = lastEventAt else { return true }
        return currentAt.timeIntervalSince(last) > splitInterval
    }
}
