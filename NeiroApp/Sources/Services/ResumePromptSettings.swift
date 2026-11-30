import Foundation
import Observation

/// 持久化进入作品详情时是否询问续播的偏好，默认开启。
/// 关闭后从头开始且不自动播放；切换设置、从头播放或取消询问均不删除断点。
@MainActor
@Observable
final class ResumePromptSettings {
    private(set) var askOnEnterWork: Bool

    private let defaults: UserDefaults
    private let key = "neiro.resumePrompt.askOnEnterWork"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: key) != nil {
            self.askOnEnterWork = defaults.bool(forKey: key)
        } else {
            self.askOnEnterWork = true
        }
    }

    /// 切换设置。不删除断点（断点由 PlaybackCheckpointStore 独立管理，与设置无关）。
    func setAskOnEnterWork(_ value: Bool) {
        askOnEnterWork = value
        defaults.set(value, forKey: key)
    }
}
