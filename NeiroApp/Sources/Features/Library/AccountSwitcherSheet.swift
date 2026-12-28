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
    @Environment(ExternalSourcesSettings.self) private var externalSettings: ExternalSourcesSettings?
    @Environment(\.playbackPersistenceStore) private var persistenceStore
    @Environment(\.dismiss) private var dismiss

    @State private var sheetFloatingPanel = FloatingPanelCoordinator()
    @State private var avatarPanelPresenter = WindowFloatingConfirmationPresenter()
    @State private var selfHostedStore = SelfHostedServerStore.shared
    @State private var isManaging = false
    @State private var pendingDeleteAccount: AccountRegistryStore.AccountProfile?
    @State private var showLogoutConfirm = false
    @State private var showAddAccount = false
    @State private var reauthUsername: String?

    @State private var avatarTargetKey: String?
    @State private var avatarTargetShape: AvatarShape = .circle
    @State private var showPhotosPicker = false
    @State private var photoPickerDidDismiss = true
    @State private var photosItem: PhotosPickerItem?
    @State private var cropCandidate: AvatarCropCandidate?
    @State private var showCrop = false
    @State private var avatarSelectionGeneration: Int = 0
    @State private var avatarError: String?

    private enum ReorderZone: Equatable {
        case official
        case selfHosted
    }

    // 纯 SwiftUI 拖拽重排状态（按分区分隔，避免跨区误换与 UIKit List 灰底框）。
    @State private var draggingZone: ReorderZone?
    @State private var draggingItemKey: String?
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
        let shapeKind: AvatarShape
    }

    private var resolvedExternalSettings: ExternalSourcesSettings {
        externalSettings ?? ExternalSourcesSettings.shared
    }

    private var activeKey: String? {
        auth.storageAccountKey ?? registry.activeAccountKey
    }

    private var canShowManageButton: Bool {
        !registry.accounts.isEmpty
            || (selfHostedStore.isEnabled && selfHostedStore.servers.count > 1)
    }

    var body: some View {
        VStack(spacing: 0) {
            if registry.accounts.isEmpty
                && (!selfHostedStore.isEnabled || selfHostedStore.servers.isEmpty)
                && !resolvedExternalSettings.isHomeEntryAvailable {
                emptyContent
            } else {
                accountListContent
            }
        }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .neiroSheetHeader(title: NeiroLocalization.string("切换账户")) {
            if canShowManageButton {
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
                    shapeKind: candidate.shapeKind,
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
        let officialDragIDs = registry.accounts.map { officialDragID($0.accountKey) }
        let selfHostedDragIDs = selfHostedStore.servers.map { selfHostedDragID($0.id) }

        return ScrollView {
            VStack(spacing: 10) {
                if !registry.accounts.isEmpty {
                    Text(NeiroLocalization.string("主站账号"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 2)

                    ForEach(registry.accounts) { profile in
                        let dragID = officialDragID(profile.accountKey)
                        let isDragging = draggingZone == .official && draggingItemKey == dragID
                        reorderableRow(
                            zone: .official,
                            dragID: dragID,
                            orderedIDs: officialDragIDs,
                            onMove: { from, to in
                                registry.moveAccounts(fromOffsets: from, toOffset: to)
                            }
                        ) {
                            accountRow(profile, isDragging: isDragging, dragID: dragID)
                        }
                    }
                }

                if resolvedExternalSettings.isHomeEntryAvailable {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(NeiroLocalization.string("外源网站"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .padding(.horizontal, 2)
                            .padding(.top, registry.accounts.isEmpty ? 0 : 6)

                        exositeAccountCard
                    }
                }

                if selfHostedStore.isEnabled && !selfHostedStore.servers.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(NeiroLocalization.string("自建音源"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .padding(.horizontal, 2)
                            .padding(.top, (!registry.accounts.isEmpty || resolvedExternalSettings.isHomeEntryAvailable) ? 6 : 0)

                        ForEach(selfHostedStore.servers) { server in
                            let dragID = selfHostedDragID(server.id)
                            let isDragging = draggingZone == .selfHosted && draggingItemKey == dragID
                            reorderableRow(
                                zone: .selfHosted,
                                dragID: dragID,
                                orderedIDs: selfHostedDragIDs,
                                onMove: { from, to in
                                    selfHostedStore.moveServers(fromOffsets: from, toOffset: to)
                                }
                            ) {
                                selfHostedAccountCard(server, isDragging: isDragging, dragID: dragID)
                            }
                        }
                    }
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
        .scrollDisabled(draggingItemKey != nil)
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

    private func officialDragID(_ accountKey: String) -> String { "acc:\(accountKey)" }
    private func selfHostedDragID(_ serverID: UUID) -> String { "sh:\(serverID.uuidString)" }

    private func reorderableRow<Content: View>(
        zone: ReorderZone,
        dragID: String,
        orderedIDs: [String],
        onMove: @escaping (IndexSet, Int) -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let isDragging = draggingZone == zone && draggingItemKey == dragID
        let currentIndex = orderedIDs.firstIndex(of: dragID) ?? dragStartIndex
        let shiftedSlots = isDragging ? (currentIndex - dragStartIndex) : 0
        let visualOffsetY = isDragging ? (currentDragTranslationY - CGFloat(shiftedSlots) * dragRowStride) : 0

        return content()
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: AccountRowFramePreferenceKey.self,
                        value: [dragID: proxy.frame(in: .named(Self.reorderCoordinateSpace))]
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
            .animation(.spring(response: 0.24, dampingFraction: 0.86), value: orderedIDs)
            .animation(.easeOut(duration: 0.16), value: isDragging)
            .scrollSafeLongPressReorder(
                isEnabled: !isManaging && orderedIDs.count > 1,
                minimumPressDuration: 0.25,
                onDragBegan: {
                    beginDragIfNeeded(zone: zone, dragID: dragID, orderedIDs: orderedIDs)
                },
                onDragChanged: { translationY in
                    updateDragTranslation(translationY, zone: zone, dragID: dragID, orderedIDs: orderedIDs, onMove: onMove)
                },
                onDragEnded: {
                    resetDragState()
                }
            )
    }

    private func handleDragGesture(
        zone: ReorderZone,
        dragID: String,
        orderedIDs: [String],
        onMove: @escaping (IndexSet, Int) -> Void
    ) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.reorderCoordinateSpace))
            .updating($isReorderGestureActive) { _, active, _ in
                active = true
            }
            .onChanged { dragValue in
                beginDragIfNeeded(zone: zone, dragID: dragID, orderedIDs: orderedIDs)
                updateDragTranslation(dragValue.translation.height, zone: zone, dragID: dragID, orderedIDs: orderedIDs, onMove: onMove)
            }
            .onEnded { _ in
                resetDragState()
            }
    }

    private func beginDragIfNeeded(zone: ReorderZone, dragID: String, orderedIDs: [String]) {
        guard draggingItemKey != dragID else { return }
        guard orderedIDs.count > 1 else { return }
        guard let startIdx = orderedIDs.firstIndex(of: dragID) else { return }
        draggingZone = zone
        draggingItemKey = dragID
        dragStartIndex = startIdx
        let rowHeight = rowFrames[dragID]?.height ?? 68
        dragRowStride = rowHeight + 10
        currentDragTranslationY = 0
        NeiroHaptics.impact(.medium)
    }

    private func updateDragTranslation(
        _ translationY: CGFloat,
        zone: ReorderZone,
        dragID: String,
        orderedIDs: [String],
        onMove: (IndexSet, Int) -> Void
    ) {
        guard draggingZone == zone, draggingItemKey == dragID else { return }
        currentDragTranslationY = translationY
        guard let currentIndex = orderedIDs.firstIndex(of: dragID) else { return }

        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSwapTimestamp >= 0.08 else { return }

        let desiredOffsetSlots = Int((translationY / max(dragRowStride, 44)).rounded())
        let targetIndex = min(max(0, dragStartIndex + desiredOffsetSlots), orderedIDs.count - 1)
        guard targetIndex != currentIndex else { return }

        lastSwapTimestamp = now
        let destinationOffset = targetIndex > currentIndex ? targetIndex + 1 : targetIndex
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            onMove(IndexSet(integer: currentIndex), destinationOffset)
        }
        NeiroHaptics.impact(.light)
    }

    private func resetDragState() {
        guard draggingItemKey != nil || draggingZone != nil else { return }
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            draggingZone = nil
            draggingItemKey = nil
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

    private func accountRow(_ profile: AccountRegistryStore.AccountProfile, isDragging: Bool, dragID: String) -> some View {
        let _ = avatarStore.avatarRevision
        let isActive = !selfHostedStore.isSelfHostedActive
            && !resolvedExternalSettings.isHomeExternalActive
            && auth.state == .authenticated
            && activeKey == profile.accountKey
        let avatarImage = avatarStore.avatar(forAccountKey: profile.accountKey)
        let officialDragIDs = registry.accounts.map { officialDragID($0.accountKey) }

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
                    .highPriorityGesture(
                        handleDragGesture(
                            zone: .official,
                            dragID: dragID,
                            orderedIDs: officialDragIDs,
                            onMove: { from, to in
                                registry.moveAccounts(fromOffsets: from, toOffset: to)
                            }
                        )
                    )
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
            guard !isManaging, draggingItemKey == nil else { return }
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

    private func selfHostedAccountCard(_ server: SelfHostedServerProfile, isDragging: Bool, dragID: String) -> some View {
        let _ = avatarStore.avatarRevision
        let isActive = selfHostedStore.activeServerID == server.id && !resolvedExternalSettings.isHomeExternalActive
        let avatarImage = avatarStore.avatar(forSelfHostedServerID: server.id)
        let ownedCount: Int? = {
            if isActive {
                let ownedPart = playlists.partition(for: .owned)
                if ownedPart.state == .loaded { return ownedPart.totalCount }
            }
            return selfHostedStore.ownedPlaylistCount(forServerID: server.id)
        }()
        let selfHostedDragIDs = selfHostedStore.servers.map { selfHostedDragID($0.id) }

        return HStack(spacing: 12) {
            Button {
                presentAvatarOptions(
                    forAccountKey: AvatarStore.selfHostedAccountKey(serverID: server.id),
                    shapeKind: .roundedHexagon
                )
            } label: {
                if let avatarImage {
                    AvatarView(
                        image: avatarImage,
                        size: 44,
                        shapeKind: .roundedHexagon,
                        strokeWidth: 0.5,
                        strokeColor: NeiroTheme.hairline,
                        shadowColor: .clear,
                        shadowRadius: 0,
                        shadowY: 0
                    )
                } else {
                    Image(systemName: "server.rack")
                        .font(.system(size: 22, weight: .regular))
                        .foregroundStyle(isActive ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(format: NeiroLocalization.string("更换%@的头像"), server.displayName))

            VStack(alignment: .leading, spacing: 4) {
                Text(server.displayName)
                    .font(.headline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)
                Text(AccountSummaryFormatter.compactSubtitle(
                    seconds: selfHostedStore.listeningSeconds(forServerID: server.id),
                    ownedPlaylistCount: ownedCount
                ))
                .font(.caption)
                .foregroundStyle(NeiroTheme.textSecondary)
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isManaging, selfHostedStore.servers.count > 1 {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(isDragging ? NeiroTheme.accentText : NeiroTheme.textTertiary)
                    .frame(width: 32, height: 36)
                    .contentShape(Rectangle())
                    .highPriorityGesture(
                        handleDragGesture(
                            zone: .selfHosted,
                            dragID: dragID,
                            orderedIDs: selfHostedDragIDs,
                            onMove: { from, to in
                                selfHostedStore.moveServers(fromOffsets: from, toOffset: to)
                            }
                        )
                    )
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
            guard !isManaging, draggingItemKey == nil else { return }
            resolvedExternalSettings.clearHomeSelection()
            selfHostedStore.selectServer(server.id)
            dismiss()
        }
    }

    private var exositeAccountCard: some View {
        let _ = avatarStore.avatarRevision
        let preferredProviderID = [
            resolvedExternalSettings.activeHomeProviderID,
            resolvedExternalSettings.selectedProviderID,
            resolvedExternalSettings.orderedProviderIDs.first
        ]
        .compactMap { $0 }
        .first { ExternalSourceID.allProviderIDs.contains($0) }
        ?? ExternalSourceID.defaultProviderID
        let extStore = ExternalPersonalLibraryStore.shared
        let siteCode = ExternalSourceID.twoLetterCode(for: preferredProviderID)
        let summaryText = AccountSummaryFormatter.compactSubtitle(
            seconds: extStore.totalExternalListeningSeconds,
            ownedPlaylistCount: extStore.playlists(for: .external).count
        )
        let isActive = resolvedExternalSettings.isHomeExternalActive
        let avatarImage = avatarStore.exositeAvatar(preferredLegacyProviderID: preferredProviderID)

        return HStack(spacing: 12) {
            Button {
                presentAvatarOptions(
                    forAccountKey: AvatarStore.exositeAccountKey,
                    shapeKind: .roundedSquare(11)
                )
            } label: {
                if let avatarImage {
                    AvatarView(
                        image: avatarImage,
                        size: 44,
                        cornerRadius: 11,
                        shapeKind: .roundedSquare(11),
                        strokeWidth: 0.5,
                        strokeColor: NeiroTheme.hairline,
                        shadowColor: .clear,
                        shadowRadius: 0,
                        shadowY: 0
                    )
                } else {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 20, weight: .regular))
                        .foregroundStyle(isActive ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(format: NeiroLocalization.string("更换%@的头像"), "Exosite"))

            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "Exosite")
                    .font(.headline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)
                Text(verbatim: "\(siteCode) · \(summaryText)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !isManaging, isActive {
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
                .strokeBorder(isActive ? NeiroTheme.accentCrimson.opacity(0.9) : Color.clear, lineWidth: 1.5)
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture {
            guard !isManaging, draggingItemKey == nil else { return }
            selfHostedStore.selectOfficialCluster()
            resolvedExternalSettings.selectPreferredHomeProvider()
            dismiss()
        }
    }

    private func handleSelectAccount(_ profile: AccountRegistryStore.AccountProfile) {
        resolvedExternalSettings.clearHomeSelection()
        selfHostedStore.selectOfficialCluster()
        let switched = auth.switchAccount(to: profile.accountKey)
        if switched {
            dismiss()
        } else {
            reauthUsername = profile.user.name
        }
    }

    // MARK: - 单账号头像编辑

    private func presentAvatarOptions(for profile: AccountRegistryStore.AccountProfile) {
        presentAvatarOptions(
            forAccountKey: profile.accountKey,
            shapeKind: .circle
        )
    }

    private func presentAvatarOptions(forAccountKey key: String, shapeKind: AvatarShape) {
        let hasCustomAvatar: Bool = {
            if key == AvatarStore.exositeAccountKey {
                return avatarStore.exositeAvatar(preferredLegacyProviderID: resolvedExternalSettings.activeHomeProviderID) != nil
            }
            return avatarStore.avatar(forAccountKey: key) != nil
        }()
        let presenter = avatarPanelPresenter
        presenter.presentPanel(dismissOnOutsideTap: true) {
            CompactFormPanel(title: NeiroLocalization.string("头像"), onClose: { presenter.dismissCurrent() }) {
                HStack(spacing: 10) {
                    if hasCustomAvatar {
                        Button {
                            presenter.dismissCurrent {
                                let result: AvatarStore.RemoveResult = key == AvatarStore.exositeAccountKey
                                    ? avatarStore.removeExositeAvatar()
                                    : avatarStore.removeAvatar(forAccountKey: key)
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
                            beginPhotoSelection(forAccountKey: key, shapeKind: shapeKind)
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

    private func beginPhotoSelection(forAccountKey key: String, shapeKind: AvatarShape = .circle) {
        avatarSelectionGeneration += 1
        avatarTargetKey = key
        avatarTargetShape = shapeKind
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
            let shapeKind = avatarTargetShape
            cropCandidate = AvatarCropCandidate(
                image: image,
                accountKey: accountKey,
                generation: generation,
                shapeKind: shapeKind
            )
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
        if let activeServer = selfHostedStore.activeServer {
            let liveSeconds = await persistenceStore?.totalListeningSeconds()
            if playlists.partition(for: .owned).state == .idle {
                await playlists.ensureSynced()
                await playlists.loadList(filter: .owned, page: 1, pageSize: 20)
            }
            if selfHostedStore.activeServer?.id == activeServer.id {
                selfHostedStore.updateListeningSeconds(liveSeconds ?? 0, forServerID: activeServer.id)
                let ownedPart = playlists.partition(for: .owned)
                if ownedPart.state == .loaded {
                    selfHostedStore.updateOwnedPlaylistCount(ownedPart.totalCount, forServerID: activeServer.id)
                }
            }
        } else if let currentKey = activeKey {
            let liveSeconds = await persistenceStore?.totalListeningSeconds()
            if auth.state == .authenticated, playlists.partition(for: .owned).state == .idle {
                await playlists.loadList(filter: .owned, page: 1, pageSize: 20)
            }
            if !selfHostedStore.isSelfHostedActive, activeKey == currentKey, auth.state == .authenticated {
                let ownedPart = playlists.partition(for: .owned)
                let ownedCount = ownedPart.state == .loaded ? ownedPart.totalCount : nil
                registry.updateStats(forAccountKey: currentKey, listeningSeconds: liveSeconds, ownedPlaylistCount: ownedCount)
            }
        }

        let missingSecondsKeys = registry.accounts
            .filter { ($0.accountKey != activeKey || selfHostedStore.isSelfHostedActive) && $0.totalListeningSeconds == nil }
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

        let activeServerID = selfHostedStore.activeServer?.id
        let missingServerTargets = selfHostedStore.servers
            .filter { $0.id != activeServerID && selfHostedStore.listeningSeconds(forServerID: $0.id) == nil }
        for server in missingServerTargets {
            guard !Task.isCancelled else { return }
            if let url = AccountStorageScope.playbackStoreURL(forAccountKey: server.storageAccountKey),
               FileManager.default.fileExists(atPath: url.path) {
                let sec: Double? = await Task.detached(priority: .utility) {
                    let bootstrap = PlaybackContainerBootstrap.make(url: url)
                    guard let container = bootstrap.container else { return nil }
                    let tempStore = PlaybackPersistenceStore(container: container)
                    return await tempStore.totalListeningSeconds()
                }.value
                if let sec {
                    selfHostedStore.updateListeningSeconds(sec, forServerID: server.id)
                }
            } else {
                selfHostedStore.updateListeningSeconds(0, forServerID: server.id)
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
