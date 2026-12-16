import SwiftUI

/// 设置入口与外观选项的图标和显示名称。
///
/// `title` 使用 `LocalizedStringKey`：SwiftUI 的 `Text`/`Label` 只有在拿到这个类型时
/// 才会查 `Localizable.strings`。若声明成 `String`，界面会原样显示中文，即为漏翻。
enum SettingsSymbol: CaseIterable {
    case progress
    case resumePrompt
    case homeRanking
    case blindBox
    case appearance
    case blocklist
    case backgroundPrivacy
    case darkMode
    case lightMode
    case externalSources
    case language
    case playerSettings
    case playerPaging
    case systemVolume
    case blockSpeaker
    case networkMirror
    case storage
    case disguise
    case audioType
    case similarWorks
    case circleWorks
    case voiceActorWorks
    case seriesTimeline
    case multiEditionMerging
    case clipboardDetection
    case hideWorkSubtitles
    case checkUpdates
    case runtimeLogs
    case interactionPresets
    case localAudio

    /// 保持向前兼容的别名
    static var playerSection: SettingsSymbol { .playerSettings }

    /// 语言表的键（中文原文）。需要 `String` 的场合由此解析。
    var localizationKey: String {
        switch self {
        case .progress: "我的进度"
        case .resumePrompt: "询问续播"
        case .homeRanking: "主页排名"
        case .blindBox: "随心漫游"
        case .appearance: "颜色模式"
        case .blocklist: "屏蔽管理"
        case .backgroundPrivacy: "后台模糊"
        case .darkMode: AppColorMode.dark.localizationKey
        case .lightMode: AppColorMode.light.localizationKey
        case .externalSources: "外部音源"
        case .language: "界面语言"
        case .playerSettings: "播放器设置"
        case .playerPaging: "音频拾忆"
        case .systemVolume: "系统音量"
        case .blockSpeaker: "禁用扬声器"
        case .networkMirror: "网络代理"
        case .storage: "存储管理"
        case .disguise: "锁屏伪装"
        case .audioType: "音频偏好"
        case .similarWorks: "相似作品"
        case .circleWorks: "社团作品"
        case .voiceActorWorks: "声优作品"
        case .seriesTimeline: "系列作品"
        case .multiEditionMerging: "版本合流"
        case .clipboardDetection: "剪贴板识别"
        case .hideWorkSubtitles: "隐藏详情字幕"
        case .checkUpdates: "检查更新"
        case .runtimeLogs: "运行日志"
        case .interactionPresets: "交互预设"
        case .localAudio: "本地音频"
        }
    }

    var title: LocalizedStringKey { LocalizedStringKey(localizationKey) }

    /// 需要以 `String` 使用的场合（无障碍标签、测试断言）由此取译好的文本。
    var localizedTitle: String { NeiroLocalization.string(localizationKey) }

    var systemName: String {
        switch self {
        case .progress: "checklist"
        case .resumePrompt: "clock.arrow.circlepath"
        case .homeRanking: "trophy"
        case .blindBox: "sparkles"
        case .appearance: "paintpalette"
        case .blocklist: "eye.slash"
        case .backgroundPrivacy: "app.dashed"
        case .darkMode: "moon.stars"
        case .lightMode: "sun.max"
        case .externalSources: "antenna.radiowaves.left.and.right"
        case .language: "character.bubble"
        case .playerSettings: "play.square"
        case .playerPaging: "sparkles.rectangle.stack"
        case .systemVolume: "speaker.wave.2"
        case .blockSpeaker: "speaker.slash"
        case .networkMirror: "arrow.triangle.swap"
        case .storage: "internaldrive"
        case .disguise: "lock.shield"
        case .audioType: "dial.medium"
        // 相似作品使用集合图标；`sparkles` 已归随心漫游使用，同组图标保持唯一。
        case .similarWorks: "rectangle.stack"
        case .circleWorks: "person.2"
        case .voiceActorWorks: "mic"
        case .seriesTimeline: "film.stack"
        case .multiEditionMerging: "arrow.triangle.merge"
        case .clipboardDetection: "doc.text.viewfinder"
        case .hideWorkSubtitles: "text.badge.minus"
        case .checkUpdates: "arrow.down.circle"
        case .runtimeLogs: "list.bullet.rectangle"
        case .interactionPresets: "slider.horizontal.2.square"
        case .localAudio: "music.note.house"
        }
    }
}
