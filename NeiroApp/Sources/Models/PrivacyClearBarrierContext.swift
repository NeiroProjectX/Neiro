import Foundation

/// 不依赖音轨快照的隐私清理屏障，使未播放、暂停和播放状态均可发起清理。
/// generation 阻止旧事件写回；清理失败时用发起屏障时的单调时钟快照恢复计时基线。
public struct PrivacyClearBarrierContext: Sendable, Equatable {
    public let generation: Int
    /// 发起屏障时的单调时钟毫秒值，用于清理失败后的计时恢复。
    public let monotonicUptimeMs: Int64
    /// 当前播放 workID；nil 表示无轨（仅诊断，不代替 Coordinator savedState）。
    public let activeWorkID: Int?

    public init(generation: Int, monotonicUptimeMs: Int64, activeWorkID: Int?) {
        self.generation = generation
        self.monotonicUptimeMs = monotonicUptimeMs
        self.activeWorkID = activeWorkID
    }
}
