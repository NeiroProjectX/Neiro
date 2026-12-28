import Foundation
import Observation

/// 在应用生命周期内抑制同一断点的重复续播询问，真实位置变化达到 30 秒才再次提示（避免分桶边界抖动误触发）。
/// 仅在弹窗实际展示并完成处理后记录位置，播放中、设置关闭或异步取消均不消耗记录。
@MainActor
@Observable
final class ResumePromptCoordinator {
    /// 本次 App 生命周期已处理（继续/从头/取消）的断点最后位置。
    /// key = `scopeKey|workID|trackHash`，value = 最后已处理 position。
    private(set) var lastPositions: [String: Double] = [:]

    private func key(scopeKey: String = "", workID: Int, trackHash: String) -> String {
        "\(scopeKey)|\(workID)|\(trackHash)"
    }

    /// 判断是否应对指定断点弹窗：仅当 `position` 为有限值，且尚无记录或与上次处理位置差值至少 30 秒时返回 `true`。
    func shouldPrompt(scopeKey: String = "", workID: Int, trackHash: String, position: Double) -> Bool {
        guard position.isFinite else { return false }
        let k = key(scopeKey: scopeKey, workID: workID, trackHash: trackHash)
        guard let last = lastPositions[k] else { return true }
        return abs(position - last) >= 30
    }

    /// 在异步查找前后复核动态资格；呈现与指纹记录之间不让出主执行器。
    @discardableResult
    func requestPrompt(
        scopeKey: String = "",
        workID: Int,
        isEligible: @MainActor () -> Bool,
        fetchCheckpoint: @MainActor () async -> PlaybackCheckpointRecord?,
        present: @MainActor (PlaybackCheckpointRecord) -> Bool
    ) async -> Bool {
        guard !Task.isCancelled, isEligible() else { return false }
        guard let checkpoint = await fetchCheckpoint() else { return false }
        guard !Task.isCancelled, isEligible(), checkpoint.workID == workID,
              !checkpoint.trackHash.isEmpty,
              shouldPrompt(scopeKey: scopeKey, workID: workID, trackHash: checkpoint.trackHash,
                           position: checkpoint.position) else { return false }
        guard present(checkpoint) else { return false }
        markHandled(scopeKey: scopeKey, workID: workID, trackHash: checkpoint.trackHash, position: checkpoint.position)
        return true
    }

    /// 记录实际展示或用户明确处理的有限位置。
    func markHandled(scopeKey: String = "", workID: Int, trackHash: String, position: Double) {
        guard position.isFinite else { return }
        lastPositions[key(scopeKey: scopeKey, workID: workID, trackHash: trackHash)] = position
    }
}
