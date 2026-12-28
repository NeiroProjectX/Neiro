import SwiftUI
import UIKit

private struct IsDetachedCrossSiteOriginKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    var isDetachedCrossSiteOrigin: Bool {
        get { self[IsDetachedCrossSiteOriginKey.self] }
        set { self[IsDetachedCrossSiteOriginKey.self] = newValue }
    }
}

/// 统一处理作品菜单动作及登录门禁，供列表与详情页复用。
@MainActor
struct WorkContextActionRouter {
    let auth: AuthSession
    let library: UserLibraryService
    let floatingPanel: FloatingPanelCoordinator
    var isDetachedOrigin: Bool = false
    /// 登录入口由宿主决定。
    let onLogin: () -> Void

    /// 菜单内容身份；写入授权另由 effectiveCloudSessionRevision 校验。
    var accountKey: String {
        auth.effectiveCloudSessionKey ?? "\(auth.state)|\(auth.user?.name ?? "")|\(auth.user?.recommenderUuid ?? "")"
    }

    static func externalFavouriteTitle(for work: Work) -> String {
        ExternalPersonalLibraryStore.shared.isWebWorkFavourite(work) ? "取消收藏" : "收藏作品"
    }

    static func externalFavouriteImage(for work: Work) -> String {
        ExternalPersonalLibraryStore.shared.isWebWorkFavourite(work) ? "heart.fill" : "heart"
    }

    /// 处理无需主站登录的外源或剪贴板动作；已处理返回 `true`。
    @discardableResult
    static func handleStandalone(_ work: Work, _ action: WorkContextAction, floatingPanel: FloatingPanelCoordinator) -> Bool {
        if action == .copyTitle {
            ClipboardFeedback.copy(work.title, message: "已复制标题")
            return true
        }
        if action == .copyRJ {
            if let code = work.copyableCatalogCode {
                ClipboardFeedback.copy(code, message: work.catalogCopiedToastKey)
            }
            return true
        }
        if let mount = work.sourceMount,
           !ExternalSourceID.isDirectoryProvider(providerID: mount.providerID) {
            let store = ExternalPersonalLibraryStore.shared
            switch action {
            case .favourite:
                store.toggleWebWorkFavourite(work)
                NeiroHaptics.impact(.light)
            case .mark:
                floatingPanel.presentSheet(
                    LocalPersonalProgressSheet(target: .webWork(work)),
                    detents: [.height(390), .medium]
                )
            case .addToPlaylist:
                floatingPanel.presentSheet(
                    LocalPersonalAddToPlaylistSheet(
                        scope: .external,
                        entryKind: .webWork(identityKey: mount.identityKey),
                        ensurePersistedRecord: {
                            store.ensureWebWorkPersisted(work)
                        }
                    ),
                    detents: [.medium, .large]
                )
            case .copyTitle, .copyRJ:
                break
            }
            return true
        }
        return false
    }

    func favouriteTitle(for work: Work) -> String {
        if work.sourceMount != nil {
            return Self.externalFavouriteTitle(for: work)
        }
        guard !isDetachedOrigin else { return "收藏作品" }
        return favouriteTitle(for: work.id)
    }

    func favouriteImage(for work: Work) -> String {
        if work.sourceMount != nil {
            return Self.externalFavouriteImage(for: work)
        }
        guard !isDetachedOrigin else { return "heart" }
        return favouriteImage(for: work.id)
    }

    func favouriteTitle(for workID: Int) -> String {
        guard !isDetachedOrigin else { return "收藏作品" }
        let isFav = library.isFavourite(workID: workID) ?? false
        return isFav ? "取消收藏" : "收藏作品"
    }

    func favouriteImage(for workID: Int) -> String {
        guard !isDetachedOrigin else { return "heart" }
        let isFav = library.isFavourite(workID: workID) ?? false
        return isFav ? "heart.fill" : "heart"
    }

    func favouriteInProgress(for workID: Int) -> Bool {
        guard !isDetachedOrigin else { return false }
        return library.toggleInFlight.contains(workID) || library.membershipLoading.contains(workID)
    }

    /// 复制无需登录；外源网页作品直落本机外源空间；主站与自建编目写入需已认证账户。
    func handle(_ work: Work, _ action: WorkContextAction) {
        if Self.handleStandalone(work, action, floatingPanel: floatingPanel) {
            return
        }
        guard !isDetachedOrigin else { return }
        if auth.isSelfHostedCloudSession {
            if !auth.isCloudAuthenticated {
                floatingPanel.present(LoginPromptFloatingCard(
                    message: "请登录当前自建服务器",
                    onLogin: {
                        floatingPanel.dismiss()
                        SelfHostedLoginPresenter.presentActiveServerEditor()
                    },
                    onCancel: { floatingPanel.dismiss() }
                ))
                return
            }
        } else {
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
        }
        switch action {
        case .favourite:
            guard !favouriteInProgress(for: work.id) else { return }
            let revision = auth.effectiveCloudSessionRevision
            Task {
                guard auth.isCloudAuthenticated, auth.effectiveCloudSessionRevision == revision else { return }
                if library.isFavourite(workID: work.id) == nil {
                    await library.loadFavouriteStatus(workID: work.id)
                    // load 后仍可能未知（likedPlaylistId 未就绪等），不继续 toggle 避免误写。
                    guard library.isFavourite(workID: work.id) != nil else { return }
                }
                guard !Task.isCancelled, auth.isCloudAuthenticated,
                      auth.effectiveCloudSessionRevision == revision else { return }
                await library.toggleFavourite(workID: work.id)
            }
        case .mark:
            floatingPanel.presentSheet(
                WorkContextProgressView(workID: work.id, workSnapshot: work, accountKey: accountKey,
                                        sessionRevision: auth.effectiveCloudSessionRevision),
                detents: [.height(390), .medium]
            )
        case .addToPlaylist:
            floatingPanel.presentSheet(AddToPlaylistSheet(workID: work.id), detents: [.medium, .large])
        case .copyTitle, .copyRJ:
            break // 已在上方处理
        }
    }
}
