import Foundation
import SwiftUI

/// 作品的收听标记，对应 review 接口的 progress 字段。
/// 无标记使用 nil，避免界面与 API 各自维护状态字符串。
enum ReviewProgress: String, CaseIterable, Identifiable, Codable, Equatable, Hashable {
    case marked
    case listening
    case listened
    case replay
    case postponed

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .marked:     return "想听"
        case .listening:  return "在听"
        case .listened:   return "听过"
        case .replay:     return "重听"
        case .postponed:  return "搁置"
        }
    }

    /// 语言表的键（中文原文）。需要 `String` 的场合由此解析。
    var localizationKey: String {
        switch self {
        case .marked:     return "想听"
        case .listening:  return "在听"
        case .listened:   return "听过"
        case .replay:     return "重听"
        case .postponed:  return "搁置"
        }
    }

    /// 查表用的本地化键。
    var localizedKey: LocalizedStringKey { LocalizedStringKey(localizationKey) }

    /// 作品长按菜单按当前进度显示对应动作文案（如「想听作品」「在听作品」）。
    var workMenuLocalizationKey: String {
        switch self {
        case .marked:     return "想听作品"
        case .listening:  return "在听作品"
        case .listened:   return "听过作品"
        case .replay:     return "重听作品"
        case .postponed:  return "搁置作品"
        }
    }

    /// 已翻译的标签，供需要 `String` 的共享组件（如 `NeiroMenuButton`）使用。
    var localizedDisplayName: String { NeiroLocalization.string(localizationKey) }

    var iconName: String {
        switch self {
        case .marked:     return "heart.text.square"
        case .listening:  return "headphones"
        case .listened:   return "checkmark.seal"
        case .replay:     return "arrow.triangle.2.circlepath"
        case .postponed:  return "hourglass"
        }
    }

    /// 目录与文件列表行内手动进度标记的语义配色，与自动收听态（「已听完」「已听 x 分」）保持明显视觉区分。
    @MainActor
    var inlineStatusColor: Color {
        switch self {
        case .marked:     return NeiroTheme.accentText
        case .listening:  return NeiroTheme.warningText
        case .listened:   return NeiroTheme.infoText
        case .replay:     return NeiroTheme.logDebugText
        case .postponed:  return NeiroTheme.textSecondary
        }
    }

    /// GET /api/review?filter= 使用的原始字符串。
    var filterValue: String { rawValue }
}

extension Work {
    /// 读取作品在当前上下文（外源/主站/自建）的已标记进度，统一供卡片角标与长按菜单共用。
    @MainActor
    func resolvedMarkedProgress(review: UserReviewService?) -> ReviewProgress? {
        guard !isLocalImported else { return nil }
        if let mount = sourceMount {
            guard !ExternalSourceID.isDirectoryProvider(providerID: mount.providerID) else { return nil }
            return ExternalPersonalLibraryStore.shared.webWorkProgress(self)
        }
        if let snapshot = review?.snapshot(for: id) {
            return snapshot.progress
        }
        return progress.flatMap { ReviewProgress(rawValue: $0) }
    }
}

/// Review 列表的排序字段；年龄选项使用 nsfw 的两个排序方向，不过滤作品。
enum ReviewOrder: String, CaseIterable, Identifiable {
    case r18, allAges, markedAt, release, reviewCount, dlCount, userRating

    var id: String { rawValue }
    var apiValue: String {
        switch self {
        case .r18, .allAges: return "nsfw"
        case .markedAt: return "updated_at"
        case .release: return "release"
        case .reviewCount: return "review_count"
        case .dlCount: return "dl_count"
        case .userRating: return "userRating"
        }
    }
    var label: String {
        switch self {
        case .r18: return "R18"
        case .allAges: return "全年龄"
        case .markedAt: return "标记时间"
        case .release: return "发布时间"
        case .reviewCount: return "评论数量"
        case .dlCount: return "售出数量"
        case .userRating: return "我的评价"
        }
    }
    var isAgeOrder: Bool { self == .r18 || self == .allAges }

    func sortOnSelection(from sort: WorkSort) -> WorkSort {
        isAgeOrder ? (self == .r18 ? .desc : .asc) : sort
    }
}
