import SwiftUI
import Foundation
import UIKit
import Observation

/// 展示设备本地可续播记录，空数据隐藏，读取失败时提供重试。
struct ContinueListeningSection: View {
    @Environment(\.playbackPersistenceStore) private var store
    @Environment(AuthSession.self) private var auth
    @Environment(UserLibraryService.self) private var library
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(\.asmrAPI) private var api
    @State private var status: ContinueLoadStatus = .loading
    @State private var records: [WorkPlaybackHistoryRecord] = []
    @State private var loadGeneration = 0
    @State private var menuLoader = SnapshotWorkMenuLoader()
    @State private var showLogin = false

    enum ContinueLoadStatus {
        case loading       // 加载中（不占位，避免闪烁）
        case hiddenEmpty   // 无可恢复记录（隐藏整行）
        case content       // 有记录显示
        case error         // 数据库错误 / store 未注入，显示紧凑错误+重试
    }

    var body: some View {
        Group {
            switch status {
            case .loading, .hiddenEmpty:
                EmptyView()
            case .content:
                sectionContent(records)
            case .error:
                errorRow
            }
        }
        .task { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .playbackDataCleared)) { _ in
            Task { await load() }
        }
        .sheet(isPresented: $showLogin) {
            LoginView()
        }
    }

    // MARK: - 作品菜单

    private var contextRouter: WorkContextActionRouter {
        WorkContextActionRouter(
            auth: auth,
            library: library,
            floatingPanel: floatingPanel,
            onLogin: { showLogin = true }
        )
    }

    private func favouriteLabel(_ workID: Int) -> (title: String, image: String, disabled: Bool) {
        SnapshotWorkMenu.favouriteLabelResolved(
            isFavourite: library.isFavourite(workID: workID),
            inProgress: contextRouter.favouriteInProgress(for: workID),
            isVerifyingAccount: auth.isVerifyingAccount
        )
    }

    private func handleMenuAction(_ record: WorkPlaybackHistoryRecord, _ action: WorkContextAction) {
        menuLoader.perform(
            record: record,
            action: action,
            api: api,
            router: contextRouter,
            floatingPanel: floatingPanel,
            onLogin: { showLogin = true }
        )
    }

    @ViewBuilder
    private func sectionContent(_ records: [WorkPlaybackHistoryRecord]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("继续收听")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                Spacer()
                Text("仅保存在本机")
                    .font(.caption2)
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 4)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(records, id: \.workID) { record in
                        ContinueListeningCard(
                            record: record,
                            artworkURL: api?.coverURL(workId: record.workID, type: "240x240"),
                            favouriteLabel: favouriteLabel,
                            isMenuLoading: menuLoader.isLoading(record.workID),
                            menuErrorMessage: menuLoader.errorMessage(for: record.workID),
                            onMenuAction: { handleMenuAction(record, $0) }
                        )
                    }
                }
                .padding(.horizontal, 4)
            }
        }
    }

    private var errorRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 13))
                .foregroundStyle(NeiroTheme.accentText)
            Text("继续收听读取失败")
                .font(.caption)
                .foregroundStyle(NeiroTheme.textTertiary)
            Spacer()
            Button("重试") {
                Task { await load() }
            }
            .buttonStyle(NeiroTextActionStyle())
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .accessibilityLabel("继续收听读取失败，点按重试")
    }

    // MARK: - 加载

    private func load() async {
        guard let store else { status = .error; return }
        loadGeneration += 1
        let gen = loadGeneration
        let result = await store.fetchContinueListening(limit: 4)
        guard gen == loadGeneration else { return }
        switch result {
        case .success(let r):
            if r.isEmpty {
                status = .hiddenEmpty
            } else {
                records = r
                status = .content
            }
        case .failure:
            status = .error
        }
    }
}

/// 展示本地续播快照；需要完整作品的菜单操作交由宿主加载。
private struct ContinueListeningCard: View {
    let record: WorkPlaybackHistoryRecord
    let artworkURL: URL?
    let favouriteLabel: (Int) -> (title: String, image: String, disabled: Bool)
    let isMenuLoading: Bool
    let menuErrorMessage: String?
    let onMenuAction: (WorkContextAction) -> Void
    @State private var showsDetail = false

    var body: some View {
        cardLabel
        .neiroCompactContextMenu(onOpen: { showsDetail = true }) {
            snapshotWorkMenuButtons(
                workID: record.workID,
                sourceID: record.sourceID,
                favouriteLabel: favouriteLabel,
                onAction: { onMenuAction($0) }
            )
        } preview: {
            menuPreview
        }
        .navigationDestination(isPresented: $showsDetail) {
            PlaybackHistoryWorkDestination(
                workID: record.workID,
                snapshot: PlaybackWorkSnapshot(workID: record.workID, title: record.workTitle)
            )
        }
        .accessibilityLabel(String(format: NeiroLocalization.string("继续收听：%@"),
                                   record.workTitle.isEmpty ? NeiroLocalization.string("未知作品") : record.workTitle))
    }

    private var cardLabel: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Text((record.workTitle.isEmpty ? "未知作品" : record.workTitle).neiroLocalized)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if !record.lastTrackTitle.isEmpty {
                    Text(record.lastTrackTitle)
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                }
                Text("\(formatPlaybackTime(seconds: record.lastPosition)) / \(formatPlaybackTime(seconds: record.lastDuration))")
                    .font(.caption2)
                    .foregroundStyle(NeiroTheme.accentText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "play.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(NeiroTheme.accentText)
                .accessibilityHidden(true)
        }
        .frame(width: 184, alignment: .leading)
        .padding(12)
        .neiroCardSurface(cornerRadius: 12)
        // 反馈浮层不拦截长按和导航点击。
        .overlay(alignment: .bottomTrailing) {
            menuFeedbackBadge
        }
    }

    @ViewBuilder
    private var menuFeedbackBadge: some View {
        if isMenuLoading {
            HStack(spacing: 4) {
                ProgressView().scaleEffect(0.6)
                Text("加载中…")
                    .font(.caption2)
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(6)
            .allowsHitTesting(false)
        } else if let msg = menuErrorMessage {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 9))
                Text(msg)
                    .font(.caption2)
            }
            .foregroundStyle(NeiroTheme.accentText)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(6)
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var menuPreview: some View {
        VStack(spacing: 8) {
            RemoteImage(url: artworkURL, targetPointSize: CGSize(width: 120, height: 120))
                .frame(width: 120, height: 120)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            Text((record.workTitle.isEmpty ? "未知作品" : record.workTitle).neiroLocalized)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 160)
            if !record.circleName.isEmpty {
                Text(record.circleName)
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(12)
    }
}

/// 跨 actor 传递的作品摘要，在完整作品加载前提供详情占位内容。
struct PlaybackWorkSnapshot: Sendable, Equatable {
    let workID: Int
    let title: String
    let circle: String?
    let artworkURL: URL?

    init(workID: Int, title: String, circle: String? = nil, artworkURL: URL? = nil) {
        self.workID = workID
        self.title = title
        self.circle = circle
        self.artworkURL = artworkURL
    }
}

/// 从播放记录加载完整作品后进入详情页，续播判断由详情页处理。
/// 加载和错误状态使用快照占位及独立页头，成功后由详情页接管页头。
struct PlaybackHistoryWorkDestination: View {
    let workID: Int
    let snapshot: PlaybackWorkSnapshot?
    @Environment(\.asmrAPI) private var api
    @Environment(\.dismiss) private var dismiss
    @State private var work: Work?
    @State private var status: DestStatus = .loading
    @State private var loadGeneration = 0

    enum DestStatus { case loading, loaded, error }

    init(workID: Int, snapshot: PlaybackWorkSnapshot? = nil) {
        self.workID = workID
        self.snapshot = snapshot
    }

    /// 返回快照标题，缺失时使用默认标题；导航页头另用固定标题。
    static func headerTitle(snapshot: PlaybackWorkSnapshot?) -> String {
        let t = snapshot?.title ?? ""
        return t.isEmpty ? "作品详情" : t
    }

    static let fixedHeaderTitle = "作品详情"

    /// 加载和错误状态共用的快照卡片显示数据。
    struct SnapshotCardProjection: Equatable {
        let cardTitle: String
        let cardCircle: String?
        let artworkURL: URL?
    }

    static func cardProjection(
        snapshot: PlaybackWorkSnapshot?,
        derivedArtworkURL: URL?
    ) -> SnapshotCardProjection {
        let title = snapshot?.title ?? ""
        let cardTitle = title.isEmpty ? "未知作品" : title
        let circle: String?
        if let c = snapshot?.circle, !c.isEmpty {
            circle = c
        } else {
            circle = nil
        }
        let artwork = snapshot?.artworkURL ?? derivedArtworkURL
        return SnapshotCardProjection(
            cardTitle: cardTitle,
            cardCircle: circle,
            artworkURL: artwork
        )
    }

    /// 拒绝已取消或被后续请求取代的结果。
    static func shouldApplyResult(
        generation gen: Int,
        currentGeneration: Int,
        isCancelled: Bool
    ) -> Bool {
        gen == currentGeneration && !isCancelled
    }

    var body: some View {
        Group {
            switch status {
            case .loading:
                loadingView
                    .transparentHeader(.secondary, Self.fixedHeaderTitle) { dismiss() }
                    .navigationBarBackButtonHidden(true)
            case .error:
                errorView
                    .transparentHeader(.secondary, Self.fixedHeaderTitle) { dismiss() }
                    .navigationBarBackButtonHidden(true)
            case .loaded:
                if let work, let api {
                    WorkDetailView(work: work, api: api)
                } else {
                    errorView
                        .transparentHeader(.secondary, Self.fixedHeaderTitle) { dismiss() }
                        .navigationBarBackButtonHidden(true)
                }
            }
        }
        .task(id: workID) { await load() }
    }

    // MARK: - 加载与失败占位

    private var loadingView: some View {
        snapshotContainer { loadingFooter }
    }

    private var errorView: some View {
        snapshotContainer { errorFooter }
    }

    @ViewBuilder
    private func snapshotContainer<Footer: View>(@ViewBuilder footer: () -> Footer) -> some View {
        VStack(spacing: 16) {
            Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight + 8)
            Spacer(minLength: 24)
            snapshotCard
            footer()
            Spacer(minLength: 48)
            Spacer(minLength: 48)
        }
        .miniPlayerContentPadding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(NeiroTheme.background)
    }

    @ViewBuilder
    private var snapshotCard: some View {
        let proj = Self.cardProjection(snapshot: snapshot, derivedArtworkURL: derivedArtworkURL)
        VStack(spacing: 10) {
            // 按原图解码，避免高像素密度屏幕上的封面模糊。
            RemoteImage(url: proj.artworkURL)
                .frame(width: 132, height: 132)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            Text(proj.cardTitle.neiroLocalized)
                .font(.headline)
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            if let circle = proj.cardCircle {
                Text(circle)
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .lineLimit(1)
                    .padding(.horizontal, 24)
            }
        }
    }

    private var loadingFooter: some View {
        HStack(spacing: 6) {
            ProgressView().tint(NeiroTheme.accentText)
            Text("正在加载作品详情…")
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textTertiary)
        }
    }

    private var errorFooter: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(NeiroTheme.accentText)
                Text("作品加载失败")
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textSecondary)
            }
            Button("重试") {
                Task { await load() }
            }
            .buttonStyle(NeiroTextActionStyle())
        }
        .accessibilityLabel("作品加载失败，点按重试")
    }

    private var derivedArtworkURL: URL? {
        guard let api else { return nil }
        return api.coverURL(workId: workID, type: "main")
    }

    private func load() async {
        guard let api else { status = .error; return }
        loadGeneration += 1
        let gen = loadGeneration
        status = .loading
        do {
            let loaded = try await api.getWork(id: workID)
            guard Self.shouldApplyResult(generation: gen, currentGeneration: loadGeneration, isCancelled: Task.isCancelled) else { return }
            work = loaded
            status = .loaded
        } catch {
            guard Self.shouldApplyResult(generation: gen, currentGeneration: loadGeneration, isCancelled: Task.isCancelled) else { return }
            status = .error
        }
    }
}

// MARK: - 快照菜单

/// 提供播放快照菜单的动作条件与复制操作；账户业务动作仍需加载完整作品。
enum SnapshotWorkMenu {
    /// 校验真实 RJ 番号，避免把内部作品 ID 当作来源编号。
    static func hasRealRJ(_ sourceID: String?) -> Bool {
        guard let sid = sourceID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sid.isEmpty else { return false }
        return sid.range(of: #"^RJ\d{6,8}$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    @MainActor
    static func copyTitle(_ title: String) {
        ClipboardFeedback.copy(title, message: "已复制标题")
    }

    /// 复制有效 RJ 番号并统一大写；无效来源编号不写剪贴板。
    @MainActor
    static func copyRJ(_ sourceID: String?) {
        guard let sid = sourceID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sid.isEmpty,
              sid.range(of: #"^RJ\d{6,8}$"#, options: [.regularExpression, .caseInsensitive]) != nil else { return }
        ClipboardFeedback.copy(sid.uppercased(), message: "已复制 RJ 号")
    }

    /// 判断动作是否需要加载完整作品；复制操作仅使用本地快照。
    static func requiresFullWork(_ action: WorkContextAction) -> Bool {
        switch action {
        case .favourite, .mark, .addToPlaylist: return true
        case .copyTitle, .copyRJ: return false
        }
    }

    /// 拒绝已取消或被后续菜单操作取代的加载结果。
    static func shouldApplyLoadResult(generation gen: Int, currentGeneration: Int, isCancelled: Bool) -> Bool {
        gen == currentGeneration && !isCancelled
    }

    /// 生成收藏按钮状态；未登录时仍可点击，以便触发登录提示。
    static func favouriteLabelResolved(
        isFavourite: Bool?,
        inProgress: Bool,
        isVerifyingAccount: Bool
    ) -> (title: String, image: String, disabled: Bool) {
        let isFav = isFavourite == true
        let title = isFav ? "取消收藏" : "收藏"
        let image = isFav ? "heart.fill" : "heart"
        let disabled = inProgress || isVerifyingAccount
        return (title, image, disabled)
    }
}

/// 按需为快照菜单加载完整作品，丢弃过期请求，并将业务动作限定于发起时的登录会话。
/// 加载失败后可重新选择菜单动作重试。
@MainActor
@Observable
final class SnapshotWorkMenuLoader {
    private(set) var workCache: [Int: Work] = [:]
    private(set) var loadingWorkID: Int?
    private(set) var errorWorkID: Int?
    private var generation = 0
    private(set) var actionTask: Task<Void, Never>?

    func isLoading(_ workID: Int) -> Bool { loadingWorkID == workID }
    func hasError(_ workID: Int) -> Bool { errorWorkID == workID }
    func errorMessage(for workID: Int) -> String? {
        guard errorWorkID == workID else { return nil }
        return "作品信息加载失败"
    }

    /// 执行快照菜单动作；复制无需登录，账户动作要求登录并取得完整作品。
    func perform(
        record: WorkPlaybackHistoryRecord,
        action: WorkContextAction,
        api: AsmrAPI?,
        router: WorkContextActionRouter,
        floatingPanel: FloatingPanelCoordinator,
        onLogin: @escaping () -> Void
    ) {
        actionTask?.cancel()
        actionTask = nil
        generation += 1
        let gen = generation
        loadingWorkID = nil
        errorWorkID = nil
        if action == .copyTitle {
            SnapshotWorkMenu.copyTitle(record.workTitle)
            return
        }
        if action == .copyRJ {
            SnapshotWorkMenu.copyRJ(record.sourceID)
            return
        }
        switch router.auth.state {
        case .authenticating:
            return
        case .restoring:
            // 验证在途时静默忽略；离线保留凭据的终态引导重新验证，避免点击无响应。
            guard !router.auth.isVerifyingAccount else { return }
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
        let sessionRevision = router.auth.sessionRevision
        if let cached = workCache[record.workID] {
            router.handle(cached, action)
            return
        }
        loadingWorkID = record.workID
        errorWorkID = nil
        guard let api else {
            applyFailure(workID: record.workID, gen: gen)
            return
        }
        actionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let work = try await api.getWork(id: record.workID)
                guard SnapshotWorkMenu.shouldApplyLoadResult(
                    generation: gen, currentGeneration: self.generation, isCancelled: Task.isCancelled) else { return }
                self.workCache[record.workID] = work
                self.loadingWorkID = nil
                // 元数据可跨账户缓存，延迟业务意图只能属于发起时的会话。
                guard router.auth.state == .authenticated,
                      router.auth.sessionRevision == sessionRevision else { return }
                router.handle(work, action)
            } catch {
                guard SnapshotWorkMenu.shouldApplyLoadResult(
                    generation: gen, currentGeneration: self.generation, isCancelled: Task.isCancelled) else { return }
                self.loadingWorkID = nil
                guard router.auth.state == .authenticated,
                      router.auth.sessionRevision == sessionRevision else { return }
                self.applyFailure(workID: record.workID, gen: gen)
            }
        }
    }

    private func applyFailure(workID: Int, gen: Int) {
        guard gen == generation else { return }
        loadingWorkID = nil
        errorWorkID = workID
    }
}

/// 为续播卡片与历史记录共用作品菜单，收藏状态由宿主提供。
@ViewBuilder
func snapshotWorkMenuButtons(
    workID: Int,
    sourceID: String?,
    favouriteLabel: @escaping (Int) -> (title: String, image: String, disabled: Bool),
    onAction: @escaping (WorkContextAction) -> Void
) -> some View {
    ForEach(WorkContextAction.allCases, id: \.self) { action in
        if action == .favourite {
            let state = favouriteLabel(workID)
            NeiroMenuButton(LocalizedStringKey(state.title), systemImage: state.image) {
                onAction(action)
            }
            .disabled(state.disabled)
        } else {
            NeiroMenuButton(LocalizedStringKey(action.title), systemImage: action.systemImage) {
                onAction(action)
            }
            .disabled(action == .copyRJ && !SnapshotWorkMenu.hasRealRJ(sourceID))
        }
    }
}

/// 格式化播放时长为 m:ss 或 h:mm:ss；非正数或非有限值返回 "--:--"。
func formatPlaybackTime(seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "--:--" }
    let total = Int(seconds.rounded())
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
}
