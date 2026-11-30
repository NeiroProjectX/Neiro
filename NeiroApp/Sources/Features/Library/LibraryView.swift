import SwiftUI
import PhotosUI

/// 展示账户资料与个人收藏、播放偏好及数据管理入口。
/// 支持导航栈页面与独立弹窗容器，子页面导航保持在所属容器内。
struct LibraryView: View {
    var isPresentedInSheet: Bool = false
    @Environment(AuthSession.self) private var auth
    @Environment(UserLibraryService.self) private var library
    @Environment(AvatarStore.self) private var avatarStore
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(\.dismiss) private var dismiss
    @State private var showSleepTimer = false
    @State private var showAudioEffects = false

    @State private var showLogin = false
    @State private var showLogoutConfirm = false
    @State private var showFavourites = false
    @State private var showMyProgress = false
    @State private var showPlaylists = false
    @State private var showStatistics = false
    @State private var showCachedWorks = false
    @State private var showPreferences = false
    @State private var showExternalSources = false
    @State private var showSubtitles = false
    @State private var showAbout = false
    @State private var photosItem: PhotosPickerItem?
    @State private var showPhotosPicker = false
    @State private var photoPickerDidDismiss = true
    @State private var cropCandidate: CropCandidate?
    @State private var showCrop = false
    @State private var avatarError: String?
    /// 每次选图递增，使旧任务无法建立或保存裁切候选。
    @State private var selectionGeneration: Int = 0

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                profileHeader
                ContinueListeningSection()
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
                VStack(alignment: .leading, spacing: 10) {
                    Text("播放设置")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .padding(.horizontal, 4)
                    VStack(spacing: 0) {
                        preferencesRow
                        Divider().padding(.leading, 54)
                        externalSourcesRow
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
                        aboutRow
                    }
                    .neiroCardSurface(cornerRadius: 12)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, TransparentHeaderStyle.primary.slotHeight)
            .miniPlayerContentPadding()
        }
        .scrollBounceBehavior(.basedOnSize)
        .transparentHeader(.primary, NeiroLocalization.string("设置"), onBack: isPresentedInSheet ? nil : { dismiss() })
        .accessibilityAction(.escape) { dismiss() }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .sheet(isPresented: $showLogin) {
            LoginView()
        }
        .sheet(isPresented: $showSleepTimer) {
            SleepTimerView()
                .presentationBackground(NeiroTheme.background)
        }
        .sheet(isPresented: $showAudioEffects) {
            AudioEffectsView()
                .presentationBackground(NeiroTheme.background)
        }
        .sheet(isPresented: $showCrop, onDismiss: clearCropCandidate) {
            if let candidate = cropCandidate {
                AvatarCropView(
                    image: candidate.image,
                    onCrop: { cropped in
                        handleCropped(cropped, generation: candidate.generation, token: candidate.token)
                    },
                    onCancel: {
                        clearCropCandidate()
                    }
                )
            }
        }
        .sheet(isPresented: $showPhotosPicker, onDismiss: photoSelectionDidDismiss) {
            AvatarPhotoPickerView(selection: $photosItem)
        }
        .onChange(of: photosItem) { _, item in
            if let item {
                selectionGeneration += 1
                let gen = selectionGeneration
                showPhotosPicker = false
                Task { await handlePickedItem(item, generation: gen) }
            }
        }
        .onChange(of: accountIdentity) { _, _ in
            selectionGeneration += 1
            photosItem = nil
            cropCandidate = nil
            showCrop = false
            showPhotosPicker = false
            avatarError = nil
        }
        .navigationDestination(isPresented: $showFavourites) {
            FavouritesView()
        }
        .navigationDestination(isPresented: $showMyProgress) {
            MyProgressView()
        }
        .navigationDestination(isPresented: $showPlaylists) {
            PlaylistsView()
        }
        .navigationDestination(isPresented: $showAbout) {
            AboutView()
        }
        .navigationDestination(isPresented: $showStatistics) {
            ListeningStatisticsView()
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
        .floatingConfirmation(NeiroLocalization.string("退出登录"), isPresented: $showLogoutConfirm,
            message: "确认退出当前 ASMR.ONE 账户？", confirmTitle: "退出登录",
            onConfirm: { auth.logout() }
        )
    }


    @ViewBuilder
    private var profileHeader: some View {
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

    private var restoringHeader: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle().fill(NeiroTheme.surface)
                ProgressView()
            }
            .frame(width: 56, height: 56)

            VStack(alignment: .leading, spacing: 8) {
                Text("正在验证账户…")
                    .font(.headline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                Text(auth.isOffline ? "暂时无法验证，Token 已保留" : "正在连接 ASMR.ONE…")
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textSecondary)
            }
            Spacer()
            if auth.isOffline {
                Button("重试") {
                    Task { await auth.restoreSession() }
                }
                .buttonStyle(NeiroTextActionStyle())
            }
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 16)
    }

    private var loggedOutHeader: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle().fill(NeiroTheme.surface)
                Image(systemName: "person.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(NeiroTheme.textSecondary)
            }
            .frame(width: 56, height: 56)

            VStack(alignment: .leading, spacing: 8) {
                Text("未登录")
                    .font(.headline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                Text(auth.state == .expired ? "登录已过期，请重新登录" : "登录后可同步收藏与作品状态")
                    .font(.caption)
                    .foregroundStyle(auth.state == .expired ? NeiroTheme.dangerText : NeiroTheme.textSecondary)
            }
            Spacer()
            Button {
                showLogin = true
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
            ZStack {
                Circle().fill(NeiroTheme.surface)
                ProgressView()
            }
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
                    AvatarView(
                        image: avatarStore.currentAvatar,
                        size: 52,
                        strokeWidth: 0.5,
                        strokeColor: NeiroTheme.hairline,
                        shadowColor: .clear,
                        shadowRadius: 0,
                        shadowY: 0,
                        defaultBackground: NeiroTheme.accentCrimson,
                        defaultIconColor: .white
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(avatarStore.currentAvatar != nil ? "头像，已自定义" : "头像，默认")
                .accessibilityHint("点按管理头像")

                VStack(alignment: .leading, spacing: 8) {
                    Text(user?.name ?? NeiroLocalization.string("已登录"))
                        .font(.headline)
                        .foregroundStyle(NeiroTheme.textPrimary)
                    Text("已连接 ASMR.ONE 账户")
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
                Spacer()
                Button {
                    showLogoutConfirm = true
                } label: {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(NeiroTheme.accentText)
                        .frame(width: 32, height: 32)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("退出登录")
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

    /// 用于失效账户相关临时状态，区分同为已登录状态的不同账户；不删除磁盘头像。
    private var accountIdentity: String {
        let name = auth.user?.name ?? ""
        let uuid = auth.user?.recommenderUuid ?? ""
        return "\(auth.state)|\(name)|\(uuid)"
    }

    /// 开始新一轮选图并清除前次错误与裁切状态。
    private func startPhotoSelection() {
        guard auth.state == .authenticated else { return }
        selectionGeneration += 1
        cropCandidate = nil
        photosItem = nil
        avatarError = nil
        photoPickerDidDismiss = false
        showPhotosPicker = true
    }

    private func presentAvatarMenu() {
        let identity = accountIdentity
        floatingPanel.present(
            CompactFormPanel(title: NeiroLocalization.string("头像"), onClose: { floatingPanel.dismiss() }) {
                HStack(spacing: 12) {
                    Button {
                        floatingPanel.dismiss(onDismiss: {
                            guard accountIdentity == identity else { return }
                            startPhotoSelection()
                        })
                    } label: {
                        Text("上传头像").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(CompactPrimaryActionStyle())
                    .frame(maxWidth: .infinity)
                    if avatarStore.currentAvatar != nil {
                        Button {
                            floatingPanel.dismiss(onDismiss: {
                                guard accountIdentity == identity else { return }
                                removeAvatarWithFeedback()
                            })
                        } label: {
                            Text("恢复默认").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(CompactSecondaryActionStyle())
                        .frame(maxWidth: .infinity)
                    }
                }
            },
            dismissOnOutsideTap: true
        )
    }

    /// 明确等待选图 Sheet 的消失完成，再呈现裁剪，避免两个模态同时过渡。
    private func photoSelectionDidDismiss() {
        photoPickerDidDismiss = true
        if let candidate = cropCandidate,
           candidate.generation == selectionGeneration {
            showCrop = true
        }
    }

    /// 解码选图并携带账户标识与请求代次进入裁切流程，确认后再保存。
    @MainActor
    private func handlePickedItem(_ item: PhotosPickerItem?, generation: Int) async {
        guard let item else { return }
        guard generation == selectionGeneration else { return }
        avatarError = nil
        // 解码前捕获账户标识，保存时由头像服务核对。
        let token = avatarStore.accountToken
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
            cropCandidate = CropCandidate(image: image, token: token, generation: generation)
            if photoPickerDidDismiss { showCrop = true }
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
        let result = avatarStore.saveAvatar(cropped, expectedToken: token)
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

    private func clearCropCandidate() {
        cropCandidate = nil
        showCrop = false
    }

    /// 仅当当前 photosItem 仍是本次处理的 item 且 generation 最新时才清空。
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
        cropCandidate = nil
        let result = avatarStore.removeAvatar()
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
                Text(SettingsSymbol.externalSources.title)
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
        .accessibilityHint("打开外部音源并自动加载作品")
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
            showSleepTimer = true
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
            showAudioEffects = true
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

    /// 仅在账户与系统收藏列表均就绪时允许进入，避免缺少列表标识时发起无效请求。
    private var favouritesRow: some View {
        let enabled = auth.state == .authenticated && library.likedPlaylistId != nil
        return Button {
            if auth.state == .authenticated {
                if library.likedPlaylistId == nil {
                    Task { await library.ensureSynced() }
                } else {
                    showFavourites = true
                }
            } else {
                showLogin = true
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "heart")
                    .font(.system(size: 20))
                    .foregroundStyle(enabled ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 8) {
                    Text("我的收藏")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                    if auth.state == .authenticated, case .notFound = library.discoverState {
                        Text("系统收藏列表不可用")
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.textTertiary)
                    } else if auth.state == .authenticated, case .error = library.discoverState {
                        Text("点击重试")
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.accentText)
                    }
                }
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
        .accessibilityValue(enabled ? "可进入" : "暂不可用")
    }

    /// 评价进度由云端同步，独立于本地播放位置。
    private var myProgressRow: some View {
        let enabled = auth.state == .authenticated
        return Button {
            if enabled {
                showMyProgress = true
            } else {
                showLogin = true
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
        let enabled = auth.state == .authenticated
        return Button {
            if enabled {
                showPlaylists = true
            } else {
                showLogin = true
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
        .accessibilityValue(enabled ? "可进入" : "暂不可用")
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
    private struct CropCandidate {
        let image: UIImage
        let token: String?
        let generation: Int
    }
}
