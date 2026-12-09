import SwiftUI
import UIKit

/// 统一处理作品菜单动作及登录门禁，供列表与详情页复用。
@MainActor
struct WorkContextActionRouter {
    let auth: AuthSession
    let library: UserLibraryService
    let floatingPanel: FloatingPanelCoordinator
    /// 登录入口由宿主决定。
    let onLogin: () -> Void

    /// 菜单内容身份；写入授权另由 sessionRevision 校验。
    var accountKey: String {
        "\(auth.state)|\(auth.user?.name ?? "")|\(auth.user?.recommenderUuid ?? "")"
    }

    func favouriteTitle(for workID: Int) -> String {
        let isFav = library.isFavourite(workID: workID) ?? false
        return isFav ? "取消收藏" : "收藏作品"
    }

    func favouriteImage(for workID: Int) -> String {
        let isFav = library.isFavourite(workID: workID) ?? false
        return isFav ? "heart.fill" : "heart"
    }

    func favouriteInProgress(for workID: Int) -> Bool {
        library.toggleInFlight.contains(workID) || library.membershipLoading.contains(workID)
    }

    /// 复制无需登录；收藏、标记和加入播放列表仅向已认证账户开放。
    func handle(_ work: Work, _ action: WorkContextAction) {
        if action == .copyTitle {
            ClipboardFeedback.copy(work.title, message: "已复制标题")
            return
        }
        if action == .copyRJ {
            // 仅复制真实 source_id 且匹配 RJ 番号；禁止内部 id 冒充。
            if let sid = work.sourceId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !sid.isEmpty,
               sid.range(of: #"^RJ\d{6,8}$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                ClipboardFeedback.copy(sid.uppercased(), message: "已复制 RJ 号")
            }
            return
        }
        switch auth.state {
        case .authenticating:
            return
        case .restoring:
            // 验证请求在途时静默忽略；离线保留凭据的终态引导重新验证，避免点击无响应。
            guard !auth.isVerifyingAccount else { return }
            floatingPanel.present(LoginPromptFloatingCard(
                message: "此操作需要登录 ASMR.ONE 账户",
                onLogin: { floatingPanel.dismiss(); onLogin() },
                onCancel: { floatingPanel.dismiss() }
            ))
            return
        case .loggedOut, .expired:
            floatingPanel.present(LoginPromptFloatingCard(
                onLogin: { floatingPanel.dismiss(); onLogin() },
                onCancel: { floatingPanel.dismiss() }
            ))
            return
        case .authenticated:
            break
        }
        switch action {
        case .favourite:
            guard !favouriteInProgress(for: work.id) else { return }
            let revision = auth.sessionRevision
            Task {
                guard auth.state == .authenticated, auth.sessionRevision == revision else { return }
                if library.isFavourite(workID: work.id) == nil {
                    await library.loadFavouriteStatus(workID: work.id)
                    // load 后仍可能未知（likedPlaylistId 未就绪等），不继续 toggle 避免误写。
                    guard library.isFavourite(workID: work.id) != nil else { return }
                }
                guard !Task.isCancelled, auth.state == .authenticated,
                      auth.sessionRevision == revision else { return }
                await library.toggleFavourite(workID: work.id)
            }
        case .mark:
            floatingPanel.presentSheet(
                WorkContextProgressView(workID: work.id, workSnapshot: work, accountKey: accountKey,
                                        sessionRevision: auth.sessionRevision),
                detents: [.height(390), .medium]
            )
        case .addToPlaylist:
            floatingPanel.presentSheet(AddToPlaylistSheet(workID: work.id), detents: [.medium, .large])
        case .copyTitle, .copyRJ:
            break // 已在上方处理
        }
    }
}
