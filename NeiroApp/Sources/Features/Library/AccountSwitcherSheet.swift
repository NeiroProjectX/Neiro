import SwiftUI
import PhotosUI
import UIKit

/// 多账号切换与管理半屏：支持点击切换、拖动排序、弹窗确认删除、单账号独立头像定制，
/// 以及添加新账号直切和临时退出到访客态。
struct AccountSwitcherSheet: View {
    @Environment(AuthSession.self) private var auth
    @Environment(AccountRegistryStore.self) private var registry
    @Environment(AvatarStore.self) private var avatarStore
    @Environment(PlaylistService.self) private var playlists
    @Environment(\.playbackPersistenceStore) private var persistenceStore
    @Environment(\.dismiss) private var dismiss

    @State private var sheetFloatingPanel = FloatingPanelCoordinator()
    @State private var avatarPanelPresenter = WindowFloatingConfirmationPresenter()
    @State private var isManaging = false
    @State private var pendingDeleteAccount: AccountRegistryStore.AccountProfile?
    @State private var showLogoutConfirm = false
    @State private var showAddAccount = false
    @State private var reauthUsername: String?

    @State private var avatarTargetKey: String?
    @State private var showPhotosPicker = false
    @State private var photoPickerDidDismiss = true
    @State private var photosItem: PhotosPickerItem?
    @State private var cropCandidate: AvatarCropCandidate?
    @State private var showCrop = false
    @State private var avatarSelectionGeneration: Int = 0
    @State private var avatarError: String?

    // 纯 SwiftUI 拖拽重排状态（避免 UIKit List 拖拽提升时出现方形灰色底框）。
    @State private var draggingAccountKey: String?
    @State private var dragStartIndex: Int = 0
    @State private var dragRowStride: CGFloat = 78
    @State private var currentDragTranslationY: CGFloat = 0
    @State private var rowFrames: [String: CGRect] = [:]
    @State private var lastSwapTimestamp: TimeInterval = 0
    @GestureState private var isReorderGestureActive = false

    private struct AvatarCropCandidate: Identifiable {
        let id = UUID()
        let image: UIImage
        let accountKey: String
        let generation: Int
    }

    private var activeKey: String? {
        auth.storageAccountKey ?? registry.activeAccountKey
    }

    var body: some View {
        VStack(spacing: 0) {
            if registry.accounts.isEmpty {
                emptyContent
            } else {
                accountListContent
            }
        }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .neiroSheetHeader(title: NeiroLocalization.string("切换账户")) {
            if !registry.accounts.isEmpty {
                Button(NeiroLocalization.string(isManaging ? "完成" : "管理")) {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isManaging.toggle()
                    }
                }
                .buttonStyle(NeiroTextActionStyle())
            }
        }
        .allowsHitTesting(!sheetFloatingPanel.isPresented)
        .accessibilityHidden(sheetFloatingPanel.isPresented)
        .windowFloatingConfirmation(
            removeConfirmationTitle,
            isPresented: Binding(
                get: { pendingDeleteAccount != nil },
                set: { if !$0 { pendingDeleteAccount = nil } }
            ),
            message: NeiroLocalization.string("将清除本机登录凭据，本地统计与头像仍会保留。"),
            confirmTitle: NeiroLocalization.string("移除"),
            onConfirm: {
                guard let target = pendingDeleteAccount else { return }
                pendingDeleteAccount = nil
                auth.removeSavedAccount(target.accountKey)
                if registry.accounts.isEmpty {
                    isManaging = false
                    dismiss()
                }
            }
        )
        .windowFloatingConfirmation(
            NeiroLocalization.string("退出当前账号？"),
            isPresented: $showLogoutConfirm,
            message: NeiroLocalization.string("将切回未登录访客态，已保存账号与统计均保留。"),
            confirmTitle: NeiroLocalization.string("退出登录"),
            onConfirm: {
                auth.logoutToGuest()
                dismiss()
            }
        )
        // 确认弹窗与头像选项均通过独立顶层窗口呈递；保留本地 FloatingPanelHost 宿主环境供外部面板复用。
        .overlay { FloatingPanelHost() }
        .environment(sheetFloatingPanel)
        .environment(\.neiroSheetOverlayCoordinator, sheetFloatingPanel)
        .interactiveDismissDisabled(sheetFloatingPanel.isPresented)
        .neiroSheetSurface()
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .task {
            await syncAllAccountsStats()
        }
        .sheet(isPresented: $showAddAccount) {
            LoginView(isAddingAccount: true) {
                dismiss()
            }
        }
        .sheet(item: Binding(
            get: { reauthUsername.map { ReauthTarget(name: $0) } },
            set: { reauthUsername = $0?.name }
        )) { target in
            LoginView(isAddingAccount: true, initialUsername: target.name) {
                dismiss()
            }
        }
        .photosPicker(isPresented: $showPhotosPicker, selection: $photosItem, matching: .images)
        .onChange(of: showPhotosPicker) { wasPresented, isPresented in
            if wasPresented && !isPresented {
                photoSelectionDidDismiss()
            }
        }
        .onDisappear {
            avatarPanelPresenter.dismissCurrent()
        }
        .sheet(isPresented: $showCrop, onDismiss: { cropCandidate = nil }) {
            if let candidate = cropCandidate {
                AvatarCropView(
                    image: candidate.image,
                    onCrop: { cropped in
                        if candidate.generation == avatarSelectionGeneration {
                            let result = avatarStore.saveAvatar(cropped, forAccountKey: candidate.accountKey)
                            avatarError = result == .success ? nil : NeiroLocalization.string("保存头像失败，请重试")
                        }
                        cropCandidate = nil
                        showCrop = false
                    },
                    onCancel: {
                        cropCandidate = nil
                        showCrop = false
                    }
                )
            }
        }
        .onChange(of: photosItem) { _, item in
            guard let item, let key = avatarTargetKey else { return }
            let gen = avatarSelectionGeneration
            showPhotosPicker = false
            Task { await loadPickedImage(item, accountKey: key, generation: gen) }
        }
    }

    private struct ReauthTarget: Identifiable {
        let name: String
        var id: String { name }
    }

    private var removeConfirmationTitle: String {
        guard let target = pendingDeleteAccount else { return "" }
        return String(format: NeiroLocalization.string("移除「%@」？"), target.resolvedDisplayName)
    }

    private var accountListContent: some View {
        ScrollView {
            VStack(spacing: 10) {
                ForEach(registry.accounts) { profile in
                    reorderableAccountRow(profile)
                }

                if let avatarError {
                    Text(avatarError)
                        .font(.caption2)
                        .foregroundStyle(NeiroTheme.dangerText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 2)
                        .padding(.top, 2)
                }

                footerActions
                    .padding(.top, 10)
            }
            .coordinateSpace(name: Self.reorderCoordinateSpace)
            .onPreferenceChange(AccountRowFramePreferenceKey.self) { frames in
                rowFrames.merge(frames) { _, new in new }
            }
            .padding(.horizontal, 20)
            .padding(.top, 6)
            .padding(.bottom, 20)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .scrollDisabled(draggingAccountKey != nil)
        .onChange(of: isReorderGestureActive) { _, isActive in
            if !isActive {
                resetDragState()
            }
        }
        .onChange(of: isManaging) { _, _ in
            resetDragState()
        }
        .onDisappear {
            resetDragState()
        }
    }

    private static let reorderCoordinateSpace = "neiro.accountSwitcher.reorderArea"

    private func reorderableAccountRow(_ profile: AccountRegistryStore.AccountProfile) -> some View {
        let isDragging = draggingAccountKey == profile.accountKey
        let currentIndex = registry.accounts.firstIndex(where: { $0.accountKey == profile.accountKey }) ?? dragStartIndex
        let shiftedSlots = isDragging ? (currentIndex - dragStartIndex) : 0
        let visualOffsetY = isDragging ? (currentDragTranslationY - CGFloat(shiftedSlots) * dragRowStride) : 0

        return accountRow(profile, isDragging: isDragging)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: AccountRowFramePreferenceKey.self,
                        value: [profile.accountKey: proxy.frame(in: .named(Self.reorderCoordinateSpace))]
                    )
                }
            }
            .scaleEffect(isDragging ? 1.02 : 1.0)
            .shadow(
                color: isDragging ? Color.black.opacity(0.20) : .clear,
                radius: isDragging ? 12 : 0,
                x: 0,
                y: isDragging ? 6 : 0
            )
            .offset(y: visualOffsetY)
            .zIndex(isDragging ? 100 : 0)
            .animation(.spring(response: 0.24, dampingFraction: 0.86), value: registry.accounts.map(\.accountKey))
            .animation(.easeOut(duration: 0.16), value: isDragging)
            .gesture(longPressReorderGesture(for: profile.accountKey))
    }

    private func longPressReorderGesture(for accountKey: String) -> some Gesture {
        LongPressGesture(minimumDuration: 0.26)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.reorderCoordinateSpace)))
            .updating($isReorderGestureActive) { _, active, _ in
                active = true
            }
            .onChanged { value in
                guard case .second(true, let dragValue) = value else { return }
                beginDragIfNeeded(for: accountKey)
                if let dragValue {
                    updateDragTranslation(dragValue.translation.height, for: accountKey)
                }
            }
            .onEnded { _ in
                resetDragState()
            }
    }

    private func handleDragGesture(for accountKey: String) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.reorderCoordinateSpace))
            .updating($isReorderGestureActive) { _, active, _ in
                active = true
            }
            .onChanged { dragValue in
                beginDragIfNeeded(for: accountKey)
                updateDragTranslation(dragValue.translation.height, for: accountKey)
            }
            .onEnded { _ in
                resetDragState()
            }
    }

    private func beginDragIfNeeded(for accountKey: String) {
        guard draggingAccountKey != accountKey else { return }
        guard registry.accounts.count > 1 else { return }
        guard let startIdx = registry.accounts.firstIndex(where: { $0.accountKey == accountKey }) else { return }
        draggingAccountKey = accountKey
        dragStartIndex = startIdx
        let rowHeight = rowFrames[accountKey]?.height ?? 68
        dragRowStride = rowHeight + 10
        currentDragTranslationY = 0
        let haptic = UIImpactFeedbackGenerator(style: .medium)
        haptic.prepare()
        haptic.impactOccurred()
    }

    private func updateDragTranslation(_ translationY: CGFloat, for accountKey: String) {
        guard draggingAccountKey == accountKey else { return }
        currentDragTranslationY = translationY
        guard let currentIndex = registry.accounts.firstIndex(where: { $0.accountKey == accountKey }) else { return }

        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSwapTimestamp >= 0.08 else { return }

        let desiredOffsetSlots = Int((translationY / max(dragRowStride, 44)).rounded())
        let targetIndex = min(max(0, dragStartIndex + desiredOffsetSlots), registry.accounts.count - 1)
        guard targetIndex != currentIndex else { return }

        lastSwapTimestamp = now
        let destinationOffset = targetIndex > currentIndex ? targetIndex + 1 : targetIndex
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            registry.moveAccounts(
                fromOffsets: IndexSet(integer: currentIndex),
                toOffset: destinationOffset
            )
        }
        let tick = UIImpactFeedbackGenerator(style: .light)
        tick.impactOccurred()
    }

    private func resetDragState() {
        guard draggingAccountKey != nil else { return }
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            draggingAccountKey = nil
            currentDragTranslationY = 0
            dragStartIndex = 0
        }
    }

    private var emptyContent: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 16)
            Image(systemName: "person")
                .symbolVariant(.none)
                .font(.system(size: 38, weight: .regular))
                .foregroundStyle(NeiroTheme.textSecondary)
            Text("暂无已保存账号")
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textSecondary)
            footerActions
                .padding(.horizontal, 20)
            Spacer(minLength: 16)
        }
    }

    private func accountRow(_ profile: AccountRegistryStore.AccountProfile, isDragging: Bool) -> some View {
        let _ = avatarStore.avatarRevision
        let isActive = auth.state == .authenticated && activeKey == profile.accountKey
        let avatarImage = avatarStore.avatar(forAccountKey: profile.accountKey)

        return HStack(spacing: 12) {
            if isManaging {
                Button {
                    pendingDeleteAccount = profile
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, NeiroTheme.destructiveAccent)
                        .font(.system(size: 20))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(format: NeiroLocalization.string("移除%@"), profile.resolvedDisplayName))
            }

            Button {
                presentAvatarOptions(for: profile)
            } label: {
                if let avatarImage {
                    AvatarView(
                        image: avatarImage,
                        size: 44,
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
                        .font(.system(size: 26, weight: .regular))
                        .foregroundStyle(isActive ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(format: NeiroLocalization.string("更换%@的头像"), profile.resolvedDisplayName))

            VStack(alignment: .leading, spacing: 4) {
                Text(profile.resolvedDisplayName)
                    .font(.headline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)
                Text(AccountSummaryFormatter.compactSubtitle(
                    seconds: profile.totalListeningSeconds,
                    ownedPlaylistCount: profile.ownedPlaylistCount
                ))
                .font(.caption)
                .foregroundStyle(NeiroTheme.textSecondary)
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isManaging, registry.accounts.count > 1 {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(isDragging ? NeiroTheme.accentText : NeiroTheme.textTertiary)
                    .frame(width: 32, height: 36)
                    .contentShape(Rectangle())
                    .highPriorityGesture(handleDragGesture(for: profile.accountKey))
            } else if !isManaging, isActive {
                Image(systemName: "checkmark.seal")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(NeiroTheme.accentText)
                    .accessibilityLabel("当前")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .neiroCardSurface(cornerRadius: 14)
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isDragging
                        ? NeiroTheme.accentCrimson.opacity(0.65)
                        : (isActive ? NeiroTheme.accentCrimson.opacity(0.9) : Color.clear),
                    lineWidth: 1.5
                )
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture {
            guard !isManaging, draggingAccountKey == nil else { return }
            handleSelectAccount(profile)
        }
    }

    private var footerActions: some View {
        Group {
            if auth.state == .authenticated || auth.state == .restoring {
                HStack(spacing: 10) {
                    Button {
                        showLogoutConfirm = true
                    } label: {
                        Text("退出当前账号")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(NeiroTheme.dangerText)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .neiroCardSurface(cornerRadius: 10)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        showAddAccount = true
                    } label: {
                        Text("添加账号")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(
                                NeiroTheme.accentCrimson,
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Button {
                    showAddAccount = true
                } label: {
                    Text("添加账号")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(
                            NeiroTheme.accentCrimson,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func handleSelectAccount(_ profile: AccountRegistryStore.AccountProfile) {
        let switched = auth.switchAccount(to: profile.accountKey)
        if switched {
            dismiss()
        } else {
            reauthUsername = profile.user.name
        }
    }

    // MARK: - 单账号头像编辑

    private func presentAvatarOptions(for profile: AccountRegistryStore.AccountProfile) {
        let key = profile.accountKey
        let hasCustomAvatar = avatarStore.avatar(forAccountKey: key) != nil
        let presenter = avatarPanelPresenter
        presenter.presentPanel(dismissOnOutsideTap: true) {
            CompactFormPanel(title: NeiroLocalization.string("头像"), onClose: { presenter.dismissCurrent() }) {
                HStack(spacing: 10) {
                    if hasCustomAvatar {
                        Button {
                            presenter.dismissCurrent {
                                let result = avatarStore.removeAvatar(forAccountKey: key)
                                avatarError = result == .failure ? NeiroLocalization.string("移除头像失败，请重试") : nil
                            }
                        } label: {
                            Text("恢复默认")
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(CompactSecondaryActionStyle())
                    }
                    Button {
                        presenter.dismissCurrent {
                            beginPhotoSelection(forAccountKey: key)
                        }
                    } label: {
                        Text("上传头像")
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(CompactPrimaryActionStyle())
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func beginPhotoSelection(forAccountKey key: String) {
        avatarSelectionGeneration += 1
        avatarTargetKey = key
        cropCandidate = nil
        photosItem = nil
        avatarError = nil
        photoPickerDidDismiss = false
        showPhotosPicker = true
    }

    private func photoSelectionDidDismiss() {
        let expectedGeneration = avatarSelectionGeneration
        Task { @MainActor in
            // 原生 PHPicker 收起动画约 0.35 秒；避开退场窗口后再呈递半屏裁切。
            try? await Task.sleep(for: .milliseconds(350))
            guard expectedGeneration == avatarSelectionGeneration, !showPhotosPicker else { return }
            photoPickerDidDismiss = true
            if let candidate = cropCandidate,
               candidate.generation == expectedGeneration {
                showCrop = true
            }
        }
    }

    private func loadPickedImage(_ item: PhotosPickerItem, accountKey: String, generation: Int) async {
        do {
            guard let data = try await item.loadTransferable(type: Data.self),
                  let image = UIImage(data: data) else {
                guard generation == avatarSelectionGeneration else { return }
                avatarError = NeiroLocalization.string("无法读取所选图片")
                photosItem = nil
                return
            }
            guard generation == avatarSelectionGeneration else { return }
            cropCandidate = AvatarCropCandidate(image: image, accountKey: accountKey, generation: generation)
            if photoPickerDidDismiss {
                showCrop = true
            }
        } catch {
            guard generation == avatarSelectionGeneration else { return }
            avatarError = NeiroLocalization.string("选择图片失败，请重试")
        }
        if generation == avatarSelectionGeneration {
            photosItem = nil
        }
    }

    // MARK: - 收听时长与歌单汇总刷新

    private func syncAllAccountsStats() async {
        if let currentKey = activeKey {
            let liveSeconds = await persistenceStore?.totalListeningSeconds()
            if auth.state == .authenticated, playlists.partition(for: .owned).state == .idle {
                await playlists.loadList(filter: .owned, page: 1, pageSize: 20)
            }
            if activeKey == currentKey, auth.state == .authenticated {
                let ownedPart = playlists.partition(for: .owned)
                let ownedCount = ownedPart.state == .loaded ? ownedPart.totalCount : nil
                registry.updateStats(forAccountKey: currentKey, listeningSeconds: liveSeconds, ownedPlaylistCount: ownedCount)
            }
        }

        let missingSecondsKeys = registry.accounts
            .filter { $0.accountKey != activeKey && $0.totalListeningSeconds == nil }
            .map(\.accountKey)
        for key in missingSecondsKeys {
            guard !Task.isCancelled else { return }
            if let url = AccountStorageScope.playbackStoreURL(forAccountKey: key),
               FileManager.default.fileExists(atPath: url.path) {
                let sec: Double? = await Task.detached(priority: .utility) {
                    let bootstrap = PlaybackContainerBootstrap.make(url: url)
                    guard let container = bootstrap.container else { return nil }
                    let tempStore = PlaybackPersistenceStore(container: container)
                    return await tempStore.totalListeningSeconds()
                }.value
                if let sec {
                    registry.updateStats(forAccountKey: key, listeningSeconds: sec)
                }
            } else {
                registry.updateStats(forAccountKey: key, listeningSeconds: 0)
            }
        }
    }
}

private struct AccountRowFramePreferenceKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}
