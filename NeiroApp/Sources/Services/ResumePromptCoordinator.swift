import Foundation
import Observation

/// 在应用生命周期内抑制同一断点的重复续播询问。
/// 按作品与音轨记录已处理的精确位置，真实差值达到三十秒才再次询问，避免分桶边界误触发。
/// 仅在实际展示后标记处理；播放中、设置关闭或任务取消时不消耗指纹。
@MainActor
@Observable
final class ResumePromptCoordinator {
    /// 本次 App 生命周期已处理（继续/从头/取消）的断点最后位置。
    /// key = `workID|trackHash`，value = 最后已处理 position。
    private(set) var lastPositions: [String: Double] = [:]

    private func key(workID: Int, trackHash: String) -> String {
        "\(workID)|\(trackHash)"
    }

    /// 是否应就该断点弹窗。
    /// - 未记录 → true（首次或音轨变化）。
    /// - 已记录 → 只有 `abs(position - lastPosition) >= 30` 才 true（实质位置变化）。
    /// - position 非有限 → false（防御）。
    func shouldPrompt(workID: Int, trackHash: String, position: Double) -> Bool {
        guard position.isFinite else { return false }
        let k = key(workID: workID, trackHash: trackHash)
        guard let last = lastPositions[k] else { return true }
        return abs(position - last) >= 30
    }

    /// 在异步查找前后复核动态资格；呈现与指纹记录之间不让出主执行器。
    @discardableResult
    func requestPrompt(
        workID: Int,
        isEligible: @MainActor () -> Bool,
        fetchCheckpoint: @MainActor () async -> PlaybackCheckpointRecord?,
        present: @MainActor (PlaybackCheckpointRecord) -> Bool
    ) async -> Bool {
        guard !Task.isCancelled, isEligible() else { return false }
        guard let checkpoint = await fetchCheckpoint() else { return false }
        guard !Task.isCancelled, isEligible(), checkpoint.workID == workID,
              !checkpoint.trackHash.isEmpty,
              shouldPrompt(workID: workID, trackHash: checkpoint.trackHash,
                           position: checkpoint.position) else { return false }
        guard present(checkpoint) else { return false }
        markHandled(workID: workID, trackHash: checkpoint.trackHash, position: checkpoint.position)
        return true
    }

    /// 记录实际展示或用户明确处理的有限位置。
    func markHandled(workID: Int, trackHash: String, position: Double) {
        guard position.isFinite else { return }
        lastPositions[key(workID: workID, trackHash: trackHash)] = position
    }
}
