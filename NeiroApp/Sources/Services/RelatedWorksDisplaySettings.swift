import Foundation
import Observation

/// 持久化作品详情页相似作品、同社团与同声优区域的显示偏好。
/// 三个区域默认开启，缺失或损坏的设置恢复为开启。
@MainActor
@Observable
final class RelatedWorksDisplaySettings {
    private(set) var showSimilarWorks: Bool

    private(set) var showCircleWorks: Bool

    private(set) var showVoiceActorWorks: Bool

    private(set) var showSeriesTimeline: Bool

    private let defaults: UserDefaults
    private let showSimilarKey = "neiro.relatedWorks.showSimilar"
    private let showCircleKey = "neiro.relatedWorks.showCircle"
    private let showVoiceActorKey = "neiro.relatedWorks.showVoiceActor"
    static let showSeriesTimelineKey = "neiro.relatedWorks.showSeriesTimeline"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.showSimilarWorks = Self.boolValue(in: defaults, forKey: showSimilarKey, default: true)
        self.showCircleWorks = Self.boolValue(in: defaults, forKey: showCircleKey, default: true)
        self.showVoiceActorWorks = Self.boolValue(in: defaults, forKey: showVoiceActorKey, default: true)
        self.showSeriesTimeline = Self.boolValue(in: defaults, forKey: Self.showSeriesTimelineKey, default: true)
    }

    func setShowSimilarWorks(_ value: Bool) {
        showSimilarWorks = value
        defaults.set(value, forKey: showSimilarKey)
    }

    func setShowCircleWorks(_ value: Bool) {
        showCircleWorks = value
        defaults.set(value, forKey: showCircleKey)
    }

    func setShowVoiceActorWorks(_ value: Bool) {
        showVoiceActorWorks = value
        defaults.set(value, forKey: showVoiceActorKey)
    }

    func setShowSeriesTimeline(_ value: Bool) {
        showSeriesTimeline = value
        defaults.set(value, forKey: Self.showSeriesTimelineKey)
    }

    private static func boolValue(in defaults: UserDefaults, forKey key: String, default defaultValue: Bool) -> Bool {
        guard let value = defaults.object(forKey: key) else { return defaultValue }
        if let bool = value as? Bool { return bool }
        return defaultValue
    }
}
