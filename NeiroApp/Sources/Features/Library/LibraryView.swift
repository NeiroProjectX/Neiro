import SwiftUI
import Observation
import PhotosUI

/// 隔离设置页半屏与子弹窗呈现状态，避免关闭弹窗松手帧触发整个设置页树重算。
@MainActor
@Observable
private final class LibrarySheetPresentation {
    var showSleepTimer = false
    var showAudioEffects = false
    var showLogin = false
    var showAccountSwitcher = false
    var showCrop = false
    var cropCandidate: LibraryView.CropCandidate?
}

/// 展示账户资料与个人收藏、播放偏好及数据管理入口。
/// 支持导航栈页面与独立弹窗容器，子页面导航保持在所属容器内。
struct LibraryView: View {
    var isPresentedInSheet: Bool = false
    @Environment(AuthSession.self) private var auth
    @Environment(AccountRegistryStore.self) private var accountRegistry
    @Environment(UserLibraryService.self) private var library
    @Environment(PlaylistService.self) private var playlists
    @Environment(AvatarStore.self) private var avatarStore
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(\.playbackPersistenceStore) private var persistenceStore
    @Environment(\.dismiss) private var dismiss
    @State private var sheetPresentation = LibrarySheetPresentation()

    @State private var showFavourites = false
    @State private var showMyProgress = false
    @State private var showPlaylists = false
    @State private var showStatistics = false
    @State private var showCachedWorks = false
    @State private var showPreferences = false
    @State private var showExternalSources = false
    @State private var showSubtitles = false
    @State private var showRuntimeLogs = false
    @State private var showAbout = false
    @State private var logCenter = NeiroLogCenter.shared
    @State private var selfHostedStore = SelfHostedServerStore.shared
    @Environment(ExternalSourcesSettings.self) private var externalSettings: ExternalSourcesSettings?
    @State private var photosItem: PhotosPickerItem?

    private var resolvedExternalSettings: ExternalSourcesSettings {
        externalSettings ?? .shared
    }
    @State private var showPhotosPicker = false
    @State private var photoPickerDidDismiss = true
    @State private var avatarError: String?
    /// 每次选图递增，使旧任务无法建立或保存裁切候选。
    @State private var selectionGeneration: Int = 0

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                profileHeader
                if isViewingExternalLibrary {
                    ExternalContinueListeningSection()
                    libraryHistoryCard
                } else if selfHostedStore.activeServer != nil || !resolvedExternalSettings.isHomeExternalActive {
                    ContinueListeningSection()
                    libraryHistoryCard
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("播放设置")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .padding(.horizontal, 4)
                    VStack(spacing: 0) {
                        preferencesRow
                        if resolvedExternalSettings.isEnabled && resolvedExternalSettings.entryPlacement == .settings {
                            Divider().padding(.leading, 54)
                            externalSourcesRow
                        }
                        Divider().padding(.leading, 54)
                        cachedWorksRow
                        Divider().padding(.leading, 54)
                        subtitlesRow
                        Divider().padding(.leading, 54)
                        audioEffectsRow
                        Divider().padding(.leading, 54)
                        sleepTimerRow
                    }
                    .neiroCardSurface(cornerRadius: 12)
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("关于")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .padding(.horizontal, 4)
                    VStack(spacing: 0) {
                        if logCenter.isEntryVisible {
                            runtimeLogsRow
                            Divider().padding(.leading, 54)
                        }
                        aboutRow
                    }
                    .neiroCardSurface(cornerRadius: 12)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, TransparentHeaderStyle.primary.slotHeight)
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .transparentHeader(.primary, NeiroLocalization.string("设置"), onBack: isPresentedInSheet ? nil : { dismiss() })
        .accessibilityAction(.escape) { dismiss() }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .modifier(LibrarySheetsModifier(
            presentation: sheetPresentation,
            onCropped: handleCropped,
            onClearCrop: clearCropCandidate
        ))
        .task(id: accountIdentity) {
            await refreshActiveAccountHeaderMetrics()
        }
        .onReceive(NotificationCenter.default.publisher(for: AccountStorageScope.didSwitchNotification)) { _ in
            Task { await refreshActiveAccountHeaderMetrics() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .playbackDataCleared)) { _ in
            Task { await refreshActiveAccountHeaderMetrics() }
        }
        .photosPicker(isPresented: $showPhotosPicker, selection: $photosItem, matching: .images)
        .onChange(of: showPhotosPicker) { wasPresented, isPresented in
            if wasPresented && !isPresented {
                photoSelectionDidDismiss()
            }
        }
        .onChange(of: photosItem) { _, item in
            if let item {
                let gen = selectionGeneration
                showPhotosPicker = false
                Task { await handlePickedItem(item, generation: gen) }
            }
        }
        .onChange(of: accountIdentity) { _, _ in
            selectionGeneration += 1
            photosItem = nil
            sheetPresentation.cropCandidate = nil
            sheetPresentation.showCrop = false
            showPhotosPicker = false
            avatarError = nil
        }
        .navigationDestination(isPresented: $showFavourites) {
            if isViewingExternalLibrary {
                ExternalFavouritesView()
            } else {
                FavouritesView()
            }
        }
        .navigationDestination(isPresented: $showMyProgress) {
            if isViewingExternalLibrary {
                ExternalMyProgressView()
            } else {
                MyProgressView()
            }
        }
        .navigationDestination(isPresented: $showPlaylists) {
            if isViewingExternalLibrary {
                LocalPersonalPlaylistsView(scope: .external)
            } else {
                PlaylistsView()
            }
        }
        .navigationDestination(isPresented: $showAbout) {
            AboutView()
        }
        .navigationDestination(isPresented: $showRuntimeLogs) {
            RuntimeLogView()
        }
        .navigationDestination(isPresented: $showStatistics) {
            if isViewingExternalLibrary {
                ExternalListeningStatisticsView()
            } else {
                ListeningStatisticsView()
            }
        }
        .navigationDestination(isPresented: $showPreferences) {
            PreferencesView()
        }
        .navigationDestination(isPresented: $showExternalSources) {
            ExternalSourcesView()
                .environment(\.sourceRequestContext, .external)
        }
        .navigationDestination(isPresented: $showSubtitles) {
            SubtitleLibraryView()
        }
        .navigationDestination(isPresented: $showCachedWorks) {
            CachedWorksView()
        }
    }


    private var isViewingExternalLibrary: Bool {
        selfHostedStore.activeServer == nil && resolvedExternalSettings.isHomeExternalActive
    }

    private var libraryHistoryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("收藏与历史")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                favouritesRow
                Divider().padding(.leading, 54)
                myProgressRow
                Divider().padding(.leading, 54)
                playlistsRow
                Divider().padding(.leading, 54)
                statisticsRow
            }
            .neiroCardSurface(cornerRadius: 12)
        }
    }

    @ViewBuilder
    private var profileHeader: some View {
        if let activeServer = selfHostedStore.activeServer {
            selfHostedHeader(activeServer)
        } else if resolvedExternalSettings.isHomeExternalActive,
                  let activeExtID = resolvedExternalSettings.activeHomeProviderID {
            externalWebsiteHeader(activeExtID)
        } else {
            switch auth.state {
            case .restoring:
                restoringHeader
            case .loggedOut, .expired:
                loggedOutHeader
            case .authenticating:
                authenticatingHeader
            case .authenticated:
                authenticatedHeader
            }
        }
    }

    private func selfHostedHeader(_ server: SelfHostedServerProfile) -> some View {
        let _ = avatarStore.avatarRevision
        let serverAvatar = avatarStore.avatar(forSelfHostedServerID: server.id)
        let ownedPart = playlists.partition(for: .owned)
        let ownedCount = ownedPart.state == .loaded ? ownedPart.totalCount : selfHostedStore.ownedPlaylistCount(forServerID: server.id)
        return VStack(spacing: 8) {
            HStack(spacing: 14) {
                Button {
                    presentAvatarMenu()
                } label: {
                    if let serverAvatar {
                        AvatarView(
                            image: serverAvatar,
                            size: 52,
                            shapeKind: .roundedHexagon,
                            strokeWidth: 0.5,
                            strokeColor: NeiroTheme.hairline,
                            shadowColor: .clear,
                            shadowRadius: 0,
                            shadowY: 0
                        )
                    } else {
                        Image(systemName: "server.rack")
                            .font(.system(size: 28, weight: .regular))
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .frame(width: 52, height: 52)
                            .contentShape(Rectangle())
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NeiroLocalization.string(serverAvatar != nil ? "头像，已自定义" : "头像，默认"))
                .accessibilityHint("点按管理头像")

                VStack(alignment: .leading, spacing: 6) {
                    Text(server.displayName)
                        .font(.headline)
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(1)
                    Text(AccountSummaryFormatter.compactSubtitle(
                        seconds: selfHostedStore.listeningSeconds(forServerID: server.id),
                        ownedPlaylistCount: ownedCount
                    ))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button {
                    sheetPresentation.showAccountSwitcher = true
                } label: {
                    WeightedHexClusterShape()
                        .fill(NeiroTheme.accentText)
                        .frame(width: 20, height: 20)
                        .frame(width: 32, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切换账户")
            }

            if let err = avatarError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(NeiroTheme.dangerText)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 16)
    }

    private func externalWebsiteHeader(_ providerID: String) -> some View {
        let _ = avatarStore.avatarRevision
        let extStore = ExternalPersonalLibraryStore.shared
        let siteAvatar = avatarStore.exositeAvatar(preferredLegacyProviderID: providerID)
        let siteCode = ExternalSourceID.twoLetterCode(for: providerID)
        let summaryText = AccountSummaryFormatter.compactSubtitle(
            seconds: extStore.totalExternalListeningSeconds,
            ownedPlaylistCount: extStore.playlists(for: .external).count
        )
        return VStack(spacing: 8) {
            HStack(spacing: 14) {
                Button {
                    presentAvatarMenu()
                } label: {
                    if let siteAvatar {
                        AvatarView(
                            image: siteAvatar,
                            size: 52,
                            shapeKind: .roundedSquare(14),
                            strokeWidth: 0.5,
                            strokeColor: NeiroTheme.hairline,
                            shadowColor: .clear,
                            shadowRadius: 0,
                            shadowY: 0
                        )
                    } else {
                        Image(systemName: SettingsSymbol.externalSources.systemName)
                            .symbolVariant(.none)
                            .font(.system(size: 27, weight: .regular))
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .frame(width: 52, height: 52)
                            .contentShape(Rectangle())
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NeiroLocalization.string(siteAvatar != nil ? "头像，已自定义" : "头像，默认"))
                .accessibilityHint("点按管理头像")

                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: "Exosite")
                        .font(.headline)
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(1)
                    Text(verbatim: "\(siteCode) · \(summaryText)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button {
                    sheetPresentation.showAccountSwitcher = true
                } label: {
                    WeightedHexClusterShape()
                        .fill(NeiroTheme.accentText)
                        .frame(width: 20, height: 20)
                        .frame(width: 32, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切换账户")
            }

            if let err = avatarError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(NeiroTheme.dangerText)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 16)
    }

    private var restoringHeader: some View {
        HStack(spacing: 14) {
            if auth.isOffline {
                ZStack {
                    Circle().fill(NeiroTheme.surface)
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 22, weight: .regular))
                        .foregroundStyle(NeiroTheme.textSecondary)
                }
                .frame(width: 56, height: 56)
            } else {
                NeiroSkeletonBlock(cornerRadius: 28)
                    .frame(width: 56, height: 56)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(NeiroLocalization.string(auth.isOffline ? "无法连接账户" : "正在验证账户…"))
                    .font(.headline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                Text(NeiroLocalization.string(auth.isOffline ? "暂时无法验证，Token 已保留" : "正在连接 ASMR.ONE…"))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if auth.isOffline {
                HStack(spacing: 4) {
                    Button {
                        Task { await auth.restoreSession() }
                    } label: {
                        Image(systemName: "arrow.2.circlepath")
                            .font(.system(size: 20, weight: .regular))
                            .foregroundStyle(NeiroTheme.accentText)
                            .frame(width: 32, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("重试")

                    if accountRegistry.hasSavedAccounts {
                        Button {
                            sheetPresentation.showAccountSwitcher = true
                        } label: {
                            WeightedHexClusterShape()
                                .fill(NeiroTheme.accentText)
                                .frame(width: 20, height: 20)
                                .frame(width: 32, height: 40)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("切换账户")
                    }
                }
            }
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 16)
    }

    private var loggedOutHeader: some View {
        HStack(spacing: 14) {
            Image(systemName: "person")
                .symbolVariant(.none)
                .font(.system(size: 34, weight: .regular))
                .foregroundStyle(NeiroTheme.textSecondary)
                .frame(width: 52, height: 52)

            VStack(alignment: .leading, spacing: 8) {
                Text("未登录")
                    .font(.headline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                Text(NeiroLocalization.string(auth.state == .expired ? "登录已过期，请重新登录" : "登录后可同步收藏与作品状态"))
                    .font(.caption)
                    .foregroundStyle(auth.state == .expired ? NeiroTheme.dangerText : NeiroTheme.textSecondary)
            }
            Spacer()
            Button {
                if accountRegistry.hasSavedAccounts {
                    sheetPresentation.showAccountSwitcher = true
                } else {
                    sheetPresentation.showLogin = true
                }
            } label: {
                Text("登录")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(NeiroTheme.accentCrimson))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("登录 asmr.one 账户")
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 16)
    }

    private var authenticatingHeader: some View {
        HStack(spacing: 14) {
            NeiroSkeletonBlock(cornerRadius: 28)
                .frame(width: 56, height: 56)

            VStack(alignment: .leading, spacing: 8) {
                Text("登录中…")
                    .font(.headline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                Text("正在验证凭据")
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textSecondary)
            }
            Spacer()
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 16)
    }

    private var authenticatedHeader: some View {
        let user = auth.user
        return VStack(spacing: 8) {
            HStack(alignment: .center, spacing: 14) {
                Button {
                    presentAvatarMenu()
                } label: {
                    if let avatar = avatarStore.currentAvatar {
                        AvatarView(
                            image: avatar,
                            size: 52,
                            strokeWidth: 0.5,
                            strokeColor: NeiroTheme.hairline,
                            shadowColor: .clear,
                            shadowRadius: 0,
                            shadowY: 0,
                            defaultBackground: NeiroTheme.accentCrimson,
                            defaultIconColor: .white
                        )
                    } else {
                        Image(systemName: "person")
                            .symbolVariant(.none)
                            .font(.system(size: 36, weight: .regular))
                            .foregroundStyle(NeiroTheme.accentText)
                            .frame(width: 52, height: 52)
                            .contentShape(Rectangle())
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NeiroLocalization.string(avatarStore.currentAvatar != nil ? "头像，已自定义" : "头像，默认"))
                .accessibilityHint("点按管理头像")

                VStack(alignment: .leading, spacing: 8) {
                    Text(user?.name ?? NeiroLocalization.string("已登录"))
                        .font(.headline)
                        .foregroundStyle(NeiroTheme.textPrimary)
                    let activeKey = auth.storageAccountKey ?? accountRegistry.activeAccountKey
                    let activeProfile = activeKey.flatMap { key in
                        accountRegistry.accounts.first(where: { $0.accountKey == key })
                    }
                    let ownedPart = playlists.partition(for: .owned)
                    let ownedCount = ownedPart.state == .loaded ? ownedPart.totalCount : activeProfile?.ownedPlaylistCount
                    Text(AccountSummaryFormatter.compactSubtitle(
                        seconds: activeProfile?.totalListeningSeconds,
                        ownedPlaylistCount: ownedCount
                    ))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button {
                    sheetPresentation.showAccountSwitcher = true
                } label: {
                    WeightedHexClusterShape()
                        .fill(NeiroTheme.accentText)
                        .frame(width: 20, height: 20)
                        .frame(width: 32, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切换账户")
            }

            if let err = avatarError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(NeiroTheme.dangerText)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 16)
    }

    private func refreshActiveAccountHeaderMetrics() async {
        if let activeServer = selfHostedStore.activeServer {
            let seconds = await persistenceStore?.totalListeningSeconds()
            if playlists.partition(for: .owned).state == .idle {
                await playlists.ensureSynced()
                await playlists.loadList(filter: .owned, page: 1, pageSize: 20)
            }
            guard selfHostedStore.activeServer?.id == activeServer.id else { return }
            selfHostedStore.updateListeningSeconds(seconds ?? 0, forServerID: activeServer.id)
            let ownedPart = playlists.partition(for: .owned)
            if ownedPart.state == .loaded {
                selfHostedStore.updateOwnedPlaylistCount(ownedPart.totalCount, forServerID: activeServer.id)
            }
            return
        }
        guard auth.state == .authenticated,
              let key = auth.storageAccountKey else { return }
        let seconds = await persistenceStore?.totalListeningSeconds()
        if playlists.partition(for: .owned).state == .idle {
            await playlists.loadList(filter: .owned, page: 1, pageSize: 20)
        }
        guard selfHostedStore.activeServer == nil, key == auth.storageAccountKey else { return }
        let ownedPart = playlists.partition(for: .owned)
        let count = ownedPart.state == .loaded ? ownedPart.totalCount : nil
        accountRegistry.updateStats(
            forAccountKey: key,
            listeningSeconds: seconds,
            ownedPlaylistCount: count
        )
    }

    private var activeAvatarTargetKey: String? {
        if let activeServer = selfHostedStore.activeServer {
            return AvatarStore.selfHostedAccountKey(serverID: activeServer.id)
        }
        if resolvedExternalSettings.isHomeExternalActive {
            return AvatarStore.exositeAccountKey
        }
        return avatarStore.accountToken
    }

    private var hasActiveCustomAvatar: Bool {
        if let activeServer = selfHostedStore.activeServer {
            return avatarStore.avatar(forSelfHostedServerID: activeServer.id) != nil
        }
        if resolvedExternalSettings.isHomeExternalActive {
            return avatarStore.exositeAvatar(preferredLegacyProviderID: resolvedExternalSettings.activeHomeProviderID) != nil
        }
        return avatarStore.currentAvatar != nil
    }

    /// 用于失效账户相关临时状态，区分同为已登录状态、自建服务器与外源网站；不删除磁盘头像。
    private var accountIdentity: String {
        let name = auth.user?.name ?? ""
        let uuid = auth.user?.recommenderUuid ?? ""
        let serverID = selfHostedStore.activeServer?.id.uuidString ?? ""
        let extID = resolvedExternalSettings.isHomeExternalActive ? (resolvedExternalSettings.activeHomeProviderID ?? "") : ""
        return "\(auth.state)|\(name)|\(uuid)|\(serverID)|\(extID)"
    }

    /// 开始新一轮选图并清除前次错误与裁切状态。
    private func startPhotoSelection() {
        guard selfHostedStore.activeServer != nil
                || resolvedExternalSettings.isHomeExternalActive
                || auth.state == .authenticated else { return }
        selectionGeneration += 1
        sheetPresentation.cropCandidate = nil
        photosItem = nil
        avatarError = nil
        photoPickerDidDismiss = false
        showPhotosPicker = true
    }

    private func presentAvatarMenu() {
        let identity = accountIdentity
        floatingPanel.present(
            CompactFormPanel(title: NeiroLocalization.string("头像"), onClose: { floatingPanel.dismiss() }) {
                HStack(spacing: 10) {
                    if hasActiveCustomAvatar {
                        Button {
                            floatingPanel.dismiss(onDismiss: {
                                guard accountIdentity == identity else { return }
                                removeAvatarWithFeedback()
                            })
                        } label: {
                            Text("恢复默认")
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(CompactSecondaryActionStyle())
                    }
                    Button {
                        floatingPanel.dismiss(onDismiss: {
                            guard accountIdentity == identity else { return }
                            startPhotoSelection()
                        })
                    } label: {
                        Text("上传头像")
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(CompactPrimaryActionStyle())
                }
                .frame(maxWidth: .infinity)
            },
            dismissOnOutsideTap: true
        )
    }

    /// 明确等待原生 PhotosPicker 退场动画完成后再呈现半屏裁切，避免两个模态冲突。
    private func photoSelectionDidDismiss() {
        let expectedGeneration = selectionGeneration
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard expectedGeneration == selectionGeneration, !showPhotosPicker else { return }
            photoPickerDidDismiss = true
            if let candidate = sheetPresentation.cropCandidate,
               candidate.generation == expectedGeneration {
                sheetPresentation.showCrop = true
            }
        }
    }

    /// 解码选图并携带账户标识与请求代次进入裁切流程，确认后再保存。
    @MainActor
    private func handlePickedItem(_ item: PhotosPickerItem?, generation: Int) async {
        guard let item else { return }
        guard generation == selectionGeneration else { return }
        avatarError = nil
        // 解码前捕获账户、自建服或外源网站标识，保存时核对未发生切换。
        let shapeKind: AvatarShape = {
            if selfHostedStore.activeServer != nil { return .roundedHexagon }
            if resolvedExternalSettings.isHomeExternalActive { return .roundedSquare(0) }
            return .circle
        }()
        let token = activeAvatarTargetKey
        do {
            guard let data = try await item.loadTransferable(type: Data.self),
                  let image = UIImage(data: data) else {
                guard generation == selectionGeneration else { return }
                avatarError = "无法读取所选图片"
                clearPhotosItem(matching: item, generation: generation)
                return
            }
            // await 后校验 generation：旧任务不建立裁切候选。
            guard generation == selectionGeneration else { return }
            sheetPresentation.cropCandidate = CropCandidate(
                image: image,
                token: token,
                generation: generation,
                shapeKind: shapeKind
            )
            if photoPickerDidDismiss { sheetPresentation.showCrop = true }
        } catch {
            guard generation == selectionGeneration else { return }
            avatarError = "选择图片失败，请重试"
        }
        // 清空 photosItem 支持重复选择同一图片。
        clearPhotosItem(matching: item, generation: generation)
    }

    /// 裁切确认时校验选图代次；账户身份由头像服务在保存前核对。
    @MainActor
    private func handleCropped(_ cropped: UIImage, generation: Int, token: String?) {
        guard generation == selectionGeneration else { return }
        let result: AvatarStore.SaveResult
        if let activeServer = selfHostedStore.activeServer {
            let expectedKey = AvatarStore.selfHostedAccountKey(serverID: activeServer.id)
            if let token, token == expectedKey {
                result = avatarStore.saveAvatar(cropped, forSelfHostedServerID: activeServer.id)
            } else {
                result = .staleAccount
            }
        } else if resolvedExternalSettings.isHomeExternalActive {
            if let token, token == AvatarStore.exositeAccountKey {
                result = avatarStore.saveExositeAvatar(cropped)
            } else {
                result = .staleAccount
            }
        } else {
            result = avatarStore.saveAvatar(cropped, expectedToken: token)
        }
        switch result {
        case .success:
            avatarError = nil
        case .staleAccount:
            avatarError = "账户已切换，未保存"
        case .failure:
            avatarError = "保存头像失败，请重试"
        }
        clearCropCandidate()
    }

    @MainActor
    private func clearCropCandidate() {
        sheetPresentation.cropCandidate = nil
        sheetPresentation.showCrop = false
    }

    /// 避免旧解码任务结束后误清用户新选择的图片。
    private func clearPhotosItem(matching item: PhotosPickerItem, generation: Int) {
        guard generation == selectionGeneration else { return }
        if photosItem == item {
            photosItem = nil
        }
    }

    /// 移除头像；磁盘操作失败时保留当前头像并显示错误。
    @MainActor
    private func removeAvatarWithFeedback() {
        selectionGeneration += 1
        sheetPresentation.cropCandidate = nil
        let result: AvatarStore.RemoveResult
        if let activeServer = selfHostedStore.activeServer {
            result = avatarStore.removeAvatar(forSelfHostedServerID: activeServer.id)
        } else if resolvedExternalSettings.isHomeExternalActive {
            result = avatarStore.removeExositeAvatar()
        } else {
            result = avatarStore.removeAvatar()
        }
        switch result {
        case .success, .noAccount:
            avatarError = nil
        case .failure:
            avatarError = "移除头像失败，请重试"
        }
    }

    private var preferencesRow: some View {
        Button {
            showPreferences = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 20))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(width: 28)
                Text("偏好设定")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("偏好设定")
    }

    private var externalSourcesRow: some View {
        Button {
            showExternalSources = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: SettingsSymbol.externalSources.systemName)
                    .symbolVariant(.none)
                    .font(.system(size: 20))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(width: 28)
                Text("外源网站")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings-external-sources")
        .accessibilityHint("打开外源网站并自动加载作品")
    }

    private var subtitlesRow: some View {
        Button { showSubtitles = true } label: {
            HStack(spacing: 12) {
                Image(systemName: "captions.bubble")
                    .symbolVariant(.none)
                    .font(.system(size: 20))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(width: 28)
                Text("本地字幕")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("library.local-subtitles")
    }

    private var sleepTimerRow: some View {
        Button {
            sheetPresentation.showSleepTimer = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "moon.zzz")
                    .font(.system(size: 20))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(width: 28)
                Text("睡眠定时")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("睡眠定时")
    }

    private var audioEffectsRow: some View {
        Button {
            sheetPresentation.showAudioEffects = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "waveform")
                    .font(.system(size: 20))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(width: 28)
                Text("音效调节")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("音效调节")
    }

    private var runtimeLogsRow: some View {
        Button {
            showRuntimeLogs = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: SettingsSymbol.runtimeLogs.systemName)
                    .font(.system(size: 20))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(width: 28)
                Text(SettingsSymbol.runtimeLogs.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(SettingsSymbol.runtimeLogs.localizedTitle)
    }

    private var aboutRow: some View {
        Button {
            showAbout = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "info.circle")
                    .font(.system(size: 20))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(width: 28)
                Text("关于 Neiro")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("关于 Neiro")
    }

    /// 收听统计属于设备数据，未登录也可查看。
    private var statisticsRow: some View {
        Button {
            showStatistics = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "chart.bar")
                    .font(.system(size: 20))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(width: 28)
                Text("收听统计")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("收听统计")
    }

    /// 仅在账户、自建服或本机外源入口就绪时允许进入，避免缺少标识时发起无效请求。
    private var favouritesRow: some View {
        let enabled = isViewingExternalLibrary
            || (auth.isCloudAuthenticated && (selfHostedStore.isSelfHostedActive || library.likedPlaylistId != nil))
        return Button {
            if isViewingExternalLibrary {
                showFavourites = true
            } else if auth.isCloudAuthenticated {
                if !selfHostedStore.isSelfHostedActive && library.likedPlaylistId == nil {
                    Task { await library.ensureSynced() }
                } else {
                    showFavourites = true
                }
            } else if selfHostedStore.isSelfHostedActive {
                SelfHostedLoginPresenter.presentActiveServerEditor()
            } else {
                sheetPresentation.showLogin = true
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "heart")
                    .font(.system(size: 20))
                    .foregroundStyle(enabled ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                    .frame(width: 28)
                Text("我的收藏")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                if enabled {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12))
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("我的收藏")
        .accessibilityValue(NeiroLocalization.string(enabled ? "可进入" : "暂不可用"))
    }

    /// 评价进度由本机外源、云端或当前自建服务器维护，独立于播放位置。
    private var myProgressRow: some View {
        let enabled = isViewingExternalLibrary || auth.isCloudAuthenticated
        return Button {
            if enabled {
                showMyProgress = true
            } else if selfHostedStore.isSelfHostedActive {
                SelfHostedLoginPresenter.presentActiveServerEditor()
            } else {
                sheetPresentation.showLogin = true
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: SettingsSymbol.progress.systemName)
                    .symbolVariant(.none)
                    .font(.system(size: 20))
                    .foregroundStyle(enabled ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                    .frame(width: 28)
                Text(SettingsSymbol.progress.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                if enabled {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12))
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(SettingsSymbol.progress.localizedTitle)
        .accessibilityValue(NeiroLocalization.string(enabled ? "可进入" : "暂不可用"))
    }

    private var playlistsRow: some View {
        let enabled = isViewingExternalLibrary || auth.isCloudAuthenticated
        return Button {
            if enabled {
                showPlaylists = true
            } else if selfHostedStore.isSelfHostedActive {
                SelfHostedLoginPresenter.presentActiveServerEditor()
            } else {
                sheetPresentation.showLogin = true
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "music.note.list")
                    .font(.system(size: 20))
                    .foregroundStyle(enabled ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                    .frame(width: 28)
                Text("播放列表")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                if enabled {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12))
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("播放列表")
        .accessibilityValue(NeiroLocalization.string(enabled ? "可进入" : "暂不可用"))
    }

    /// 离线缓存为本地数据，与账户状态无关，因此不设登录门槛。
    private var cachedWorksRow: some View {
        Button {
            showCachedWorks = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "cube.box")
                    .font(.system(size: 20))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(width: 28)
                Text("离线缓存")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("离线缓存")
    }

    /// 裁切候选（待裁切确认才保存）。decode 完成后建立，裁切确认时校验 generation+token。
    fileprivate struct CropCandidate {
        let image: UIImage
        let token: String?
        let generation: Int
        let shapeKind: AvatarShape
    }
}

@MainActor
private struct LibrarySheetsModifier: ViewModifier {
    @Bindable var presentation: LibrarySheetPresentation
    let onCropped: @MainActor (UIImage, Int, String?) -> Void
    let onClearCrop: @MainActor () -> Void

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $presentation.showLogin) {
                LoginView()
            }
            .sheet(isPresented: $presentation.showAccountSwitcher) {
                AccountSwitcherSheet()
            }
            .sheet(isPresented: $presentation.showSleepTimer) {
                SleepTimerView()
            }
            .sheet(isPresented: $presentation.showAudioEffects) {
                AudioEffectsView(openedFromSettings: true)
            }
            .sheet(isPresented: $presentation.showCrop, onDismiss: onClearCrop) {
                if let candidate = presentation.cropCandidate {
                    AvatarCropView(
                        image: candidate.image,
                        shapeKind: candidate.shapeKind,
                        onCrop: { cropped in
                            onCropped(cropped, candidate.generation, candidate.token)
                        },
                        onCancel: onClearCrop
                    )
                }
            }
    }
}

/// 中心加权六边点阵（7 点几何），与设置行图标等比 20pt，替代占宽的箭头符号。
private struct WeightedHexClusterShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let scale = min(rect.width, rect.height) / 20.0
        let centerRadius = 2.6 * scale
        path.addEllipse(in: CGRect(
            x: center.x - centerRadius,
            y: center.y - centerRadius,
            width: centerRadius * 2,
            height: centerRadius * 2
        ))
        let outerRadius = 1.65 * scale
        let orbit = 6.7 * scale
        for index in 0..<6 {
            let angle = (Double(index) * .pi / 3.0) - (.pi / 2.0)
            let px = center.x + CGFloat(cos(angle)) * orbit
            let py = center.y + CGFloat(sin(angle)) * orbit
            path.addEllipse(in: CGRect(
                x: px - outerRadius,
                y: py - outerRadius,
                width: outerRadius * 2,
                height: outerRadius * 2
            ))
        }
        return path
    }
}
