import SwiftUI
import UIKit

/// 作品列表展示模式：默认双列瀑布流网格，可选单列横排列表视图。
enum WorkCardLayoutMode: String, CaseIterable, Identifiable, Sendable {
    case grid
    case list

    var id: String { rawValue }
}

/// 列表卡片封面显示效果：常规完整圆角裁切，或类播放历史右缘柔和渐隐融入底色。
enum ListCoverEffect: String, CaseIterable, Identifiable, Sendable {
    case standard
    case fade

    var id: String { rawValue }
}

/// 交互预设与浏览默认配置的持久化键集合。
enum InteractionPreferencesKeys {
    static let defaultHomeFeed = "neiro.interaction.defaultHomeFeed"
    static let defaultHomeOrder = "neiro.interaction.defaultHomeOrder"
    static let defaultHomeSort = "neiro.interaction.defaultHomeSort"
    static let defaultHomePageSize = "neiro.interaction.defaultHomePageSize"
    static let cardTagDensity = "neiro.interaction.cardTagDensity"
    static let listCoverEffect = "neiro.interaction.listCoverEffect"
    static let workCardLayoutMode = "neiro.interaction.workCardLayoutMode"
    static let defaultSubtitleOnly = "neiro.interaction.defaultSubtitleOnly"
    static let hapticFeedbackEnabled = "neiro.interaction.hapticFeedbackEnabled"
    static let keepScreenAwakeDuringPlayback = "neiro.interaction.keepScreenAwakeDuringPlayback"
    static let recordSearchHistory = "neiro.interaction.recordSearchHistory"
    static let launchSplashEnabled = "neiro.interaction.launchSplashEnabled"
    static let playerArtworkZoomEnabled = "neiro.interaction.playerArtworkZoomEnabled"

    static let supportedPageSizes: [Int] = [20, 30, 40, 60, 80, 100]
}

/// 读取已持久化的交互预设默认值，供首页与搜索模块初始化消费。
enum InteractionPreferences {
    static func defaultHomeFeed(defaults: UserDefaults = .standard) -> HomeFeed {
        guard let raw = defaults.string(forKey: InteractionPreferencesKeys.defaultHomeFeed),
              let feed = HomeFeed(rawValue: raw) else {
            return .latest
        }
        if feed == .local && !defaults.bool(forKey: LocalAudioSource.homeVisibilityStorageKey) {
            return .latest
        }
        return feed
    }

    static func defaultHomeOrder(defaults: UserDefaults = .standard) -> WorkOrder {
        guard let raw = defaults.string(forKey: InteractionPreferencesKeys.defaultHomeOrder),
              let order = WorkOrder(rawValue: raw),
              WorkOrder.displayCases.contains(order) else {
            return .createdAt
        }
        return order
    }

    static func defaultHomeSort(for order: WorkOrder, defaults: UserDefaults = .standard) -> WorkSort {
        guard let raw = defaults.string(forKey: InteractionPreferencesKeys.defaultHomeSort),
              let sort = WorkSort(rawValue: raw) else {
            return order == .nsfw ? .asc : .desc
        }
        return order.normalizedSort(sort)
    }

    static func defaultHomePageSize(defaults: UserDefaults = .standard) -> Int {
        let stored = defaults.integer(forKey: InteractionPreferencesKeys.defaultHomePageSize)
        return InteractionPreferencesKeys.supportedPageSizes.contains(stored) ? stored : 20
    }

    static func cardTagDensity(defaults: UserDefaults = .standard) -> CardDensity {
        guard let raw = defaults.string(forKey: InteractionPreferencesKeys.cardTagDensity),
              let density = CardDensity(rawValue: raw) else {
            return .detail
        }
        return density
    }

    static func listCoverEffect(defaults: UserDefaults = .standard) -> ListCoverEffect {
        guard let raw = defaults.string(forKey: InteractionPreferencesKeys.listCoverEffect),
              let effect = ListCoverEffect(rawValue: raw) else {
            return .standard
        }
        return effect
    }

    static func workCardLayoutMode(defaults: UserDefaults = .standard) -> WorkCardLayoutMode {
        guard let raw = defaults.string(forKey: InteractionPreferencesKeys.workCardLayoutMode),
              let mode = WorkCardLayoutMode(rawValue: raw) else {
            return .grid
        }
        return mode
    }

    static func defaultSubtitleOnly(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: InteractionPreferencesKeys.defaultSubtitleOnly)
    }

    static func isHapticFeedbackEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: InteractionPreferencesKeys.hapticFeedbackEnabled) as? Bool ?? true
    }

    static func keepsScreenAwakeDuringPlayback(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: InteractionPreferencesKeys.keepScreenAwakeDuringPlayback) as? Bool ?? true
    }

    static func recordsSearchHistory(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: InteractionPreferencesKeys.recordSearchHistory) as? Bool ?? true
    }

    static func isLaunchSplashEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: InteractionPreferencesKeys.launchSplashEnabled) as? Bool ?? true
    }

    static func isPlayerArtworkZoomEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: InteractionPreferencesKeys.playerArtworkZoomEnabled) as? Bool ?? true
    }
}

/// 统一受「触感反馈」开关约束的震动辅助工具。
@MainActor
enum NeiroHaptics {
    static var isEnabled: Bool {
        InteractionPreferences.isHapticFeedbackEnabled()
    }

    static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle, intensity: CGFloat = 1.0) {
        guard isEnabled else { return }
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.impactOccurred(intensity: intensity)
    }

    static func selectionChanged() {
        guard isEnabled else { return }
        UISelectionFeedbackGenerator().selectionChanged()
    }

    static func notification(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        guard isEnabled else { return }
        UINotificationFeedbackGenerator().notificationOccurred(type)
    }
}

/// 仅在全屏播放器或全屏字幕界面处于播放态时维持屏幕常亮，退出或暂停立即交还系统息屏策略。
@MainActor
final class ScreenIdleTimerController {
    static let shared = ScreenIdleTimerController()

    private var activePlayerSurfaceCount = 0
    private var isPlaying = false

    func surfaceAppeared(isPlaying: Bool) {
        activePlayerSurfaceCount += 1
        self.isPlaying = isPlaying
        apply()
    }

    func surfaceDisappeared() {
        activePlayerSurfaceCount = max(0, activePlayerSurfaceCount - 1)
        apply()
    }

    func updatePlaybackState(isPlaying: Bool) {
        self.isPlaying = isPlaying
        apply()
    }

    func refreshPreference() {
        apply()
    }

    private func apply() {
        let shouldDisable = InteractionPreferences.keepsScreenAwakeDuringPlayback()
            && activePlayerSurfaceCount > 0
            && isPlaying
        if UIApplication.shared.isIdleTimerDisabled != shouldDisable {
            UIApplication.shared.isIdleTimerDisabled = shouldDisable
        }
    }
}
