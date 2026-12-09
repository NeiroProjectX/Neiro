import Foundation

/// 作品卡片菜单动作，由宿主统一处理导航与呈现。
/// 收藏动作的文案与图标由权威状态动态生成，避免静态枚举标题误导用户。
enum WorkContextAction: Int, CaseIterable {
    case favourite
    case mark
    case addToPlaylist
    case copyTitle
    case copyRJ

    /// 静态文案（仅 mark/addToPlaylist/copyTitle/copyRJ 使用；favourite 动态文案在调用方生成）。
    var title: String {
        switch self {
        case .favourite:     return "收藏作品" // 占位；实际文案见 WorkContextActionRouter.favouriteTitle
        case .mark:          return "标记进度"
        case .addToPlaylist: return "添加歌单"
        case .copyTitle:     return "复制标题"
        case .copyRJ:        return "复制 RJ 号"
        }
    }

    /// 静态图标（仅 mark/addToPlaylist/copyTitle/copyRJ 使用；favourite 动态图标在调用方生成）。
    var systemImage: String {
        switch self {
        case .favourite:     return "heart" // 占位；实际图标见 WorkContextActionRouter.favouriteImage
        case .mark:          return "checklist"
        case .addToPlaylist: return "text.badge.plus"
        case .copyTitle:     return "doc.on.doc"
        case .copyRJ:        return "number"
        }
    }
}
