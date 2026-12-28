import SwiftUI

/// 先创建空列表，再确认作品加入结果；失败后复用已创建的列表重试。
/// 提交期间禁止重复操作，失败时保留输入并显示错误。
struct CreatePlaylistView: View {
    @Environment(PlaylistService.self) private var playlists
    @Environment(AuthSession.self) private var auth
    @Environment(WorkPlaylistMembershipService.self) private var membership
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(\.asmrAPI) private var api

    /// 创建成功后待加入的初始作品；与 `autoAddWorkIDs` 均为空时只创建空列表。
    var autoAddWorkID: Int? = nil
    var autoAddWorkIDs: [Int] = []
    var originRoute: APIOriginRoute? = nil
    /// 成功后由呈现入口决定关闭面板还是返回上一级列表。
    var onCreateSuccess: (() -> Void)? = nil
    var leadingAccessory: AnyView? = nil

    @State private var name: String = ""
    @State private var privacy: Int = 0
    @State private var description: String = ""
    @State private var errorMessage: String?
    @State private var presentationContext: PresentationContext?
    @State private var isVisible = false
    @State private var createdPlaylistID: String?
    @State private var isSubmitting = false

    private struct PresentationContext {
        let accountKey: String?
        let panelID: Int?
    }

    private var isSelfHostedMode: Bool {
        switch originRoute {
        case .official: return false
        case .selfHosted: return true
        case nil: return auth.isSelfHostedCloudSession
        }
    }

    private var liveOriginRoute: APIOriginRoute? {
        guard let originRoute else { return nil }
        if case .selfHosted(let override) = originRoute {
            return .selfHosted(SelfHostedServerStore.shared.routeOverride(forServerID: override.serverID) ?? override)
        }
        return .official
    }

    private var activeOriginAccountKey: String? {
        switch originRoute {
        case .official:
            return auth.state == .authenticated ? auth.authenticatedSessionKey : nil
        case .selfHosted(let override):
            guard SelfHostedServerStore.shared.isAuthenticated(forServerID: override.serverID) else { return nil }
            let trimmed = (SelfHostedServerStore.shared.server(forID: override.serverID)?.username ?? override.username ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let owner = trimmed.isEmpty ? "admin" : trimmed
            return "selfhosted|\(override.serverID.uuidString)|\(owner)|\(SelfHostedServerStore.shared.tokenRevision)"
        case nil:
            return auth.effectiveCloudSessionKey
        }
    }

    private var accountError: String? {
        guard let presentationContext else { return nil }
        guard let accountKey = presentationContext.accountKey,
              let currentAccountKey = activeOriginAccountKey else {
            return "登录已失效，请重新登录后打开新建播放列表。"
        }
        guard currentAccountKey == accountKey else {
            return "账户已切换，请重新打开新建播放列表。"
        }
        return nil
    }

    private var isCurrentPresentation: Bool {
        guard isVisible, let panelID = presentationContext?.panelID else { return false }
        return floatingPanel.currentPresentationID == panelID
    }

    var body: some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let busy = isSubmitting || (originRoute == nil && playlists.isCreating)
        let canSubmit = !trimmed.isEmpty && !busy
            && isCurrentPresentation && accountError == nil
        ScrollView {
            Group {
                if let accountError {
                    Text(accountError)
                        .font(.callout)
                        .foregroundStyle(NeiroTheme.dangerText)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                } else {
                    form.disabled(isSubmitting || createdPlaylistID != nil)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .background(NeiroTheme.background)
        .neiroSheetHeader(
            title: NeiroLocalization.string("新建播放列表"),
            leading: {
                if let leadingAccessory {
                    leadingAccessory
                }
            },
            trailing: {
                Button {
                    submit(trimmed: trimmed)
                } label: {
                    if isSubmitting || (originRoute == nil && playlists.isCreating) {
                        ProgressView().scaleEffect(0.85)
                    } else {
                        Text(createdPlaylistID == nil ? "创建" : "重试")
                    }
                }
                .buttonStyle(NeiroTextActionStyle())
                .disabled(!canSubmit)
            }
        )
        .onAppear {
            if presentationContext == nil {
                presentationContext = PresentationContext(accountKey: activeOriginAccountKey,
                                                          panelID: floatingPanel.currentPresentationID)
            }
            isVisible = true
            errorMessage = nil
        }
        .onDisappear { isVisible = false }
    }

    // MARK: - 表单

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text("名称")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                TextField("输入播放列表名称", text: $name)
                    .textFieldStyle(.plain)
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
                    }
                    .onChange(of: name) { _, _ in errorMessage = nil }
            }

            if !isSelfHostedMode {
                VStack(alignment: .leading, spacing: 8) {
                    Text("隐私")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textSecondary)
                    HStack(spacing: 8) {
                        ForEach(Array([LocalizedStringKey("私享"), "不公开", "公开"].enumerated()), id: \.offset) { value, title in
                            let isSelected = privacy == value
                            Button { privacy = value } label: {
                                Text(title)
                                    .font(.subheadline.weight(isSelected ? .bold : .semibold))
                                    .foregroundStyle(isSelected ? Color.white : NeiroTheme.textPrimary)
                                    .frame(maxWidth: .infinity)
                                    .frame(minHeight: 38)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(isSelected ? NeiroTheme.accentCrimson : NeiroTheme.surface)
                                    )
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(isSelected ? NeiroTheme.accentCrimson : NeiroTheme.hairline, lineWidth: 0.8)
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    .accessibilityLabel("隐私")
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("描述")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                TextField("描述", text: $description, axis: .vertical)
                    .lineLimit(2...3)
                    .textFieldStyle(.plain)
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(minHeight: 52, alignment: .topLeading)
                    .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
                    }
            }
            if let err = errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.dangerText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 4)
            }
        }
    }

    private func submit(trimmed: String) {
        Task { @MainActor in
            guard isCurrentPresentation, !isSubmitting else { return }
            if let accountError {
                errorMessage = accountError
                return
            }
            errorMessage = nil
            isSubmitting = true
            defer { isSubmitting = false }
            let desc = description.trimmingCharacters(in: .whitespacesAndNewlines)
            let initialWorks = Array(Set(autoAddWorkIDs + (autoAddWorkID.map { [$0] } ?? []))).sorted()
            if let liveRoute = liveOriginRoute {
                guard let api else {
                    errorMessage = "创建失败，请稍后重试"
                    return
                }
                do {
                    if createdPlaylistID == nil {
                        let resp = try await api.createPlaylist(
                            name: trimmed,
                            privacy: privacy,
                            locale: "zh-CN",
                            description: desc.isEmpty ? nil : desc,
                            works: [],
                            originRoute: liveRoute
                        )
                        guard isCurrentPresentation, accountError == nil else { return }
                        guard !resp.id.isEmpty else {
                            errorMessage = "创建失败，服务器未返回有效列表标识"
                            return
                        }
                        createdPlaylistID = resp.id
                    }
                    if let id = createdPlaylistID, !initialWorks.isEmpty {
                        try await api.addWorksToPlaylist(playlistID: id, works: initialWorks, originRoute: liveRoute)
                        guard isCurrentPresentation, accountError == nil else { return }
                    }
                    onCreateSuccess?()
                } catch {
                    guard isCurrentPresentation, accountError == nil else { return }
                    errorMessage = error.localizedDescription
                }
                return
            }
            if createdPlaylistID == nil {
                createdPlaylistID = await playlists.createPlaylist(
                    name: trimmed, privacy: privacy, locale: "zh-CN",
                    description: desc.isEmpty ? nil : desc, works: [])
            }
            guard isCurrentPresentation else { return }
            if let accountError {
                errorMessage = accountError
                return
            }
            if let id = createdPlaylistID, !id.isEmpty {
                if !initialWorks.isEmpty, playlists.detail(for: id).metadata == nil {
                    await playlists.loadDetail(playlistID: id, page: 1, pageSize: 100)
                    guard isCurrentPresentation, accountError == nil else { return }
                    guard playlists.detail(for: id).metadata != nil else {
                        errorMessage = NeiroLocalization.string("列表已创建，暂时无法确认列表信息。点击右上角重试添加。")
                        return
                    }
                }
                let missing = initialWorks.filter { membership.isInPlaylist(workID: $0, playlistID: id) != true }
                if !missing.isEmpty {
                    let added = await playlists.addWorks(playlistID: id, workIDs: missing)
                    guard isCurrentPresentation, accountError == nil else { return }
                    guard added else {
                        errorMessage = NeiroLocalization.string("列表已创建，部分作品未确认加入。点击右上角重试，不会重复创建列表。")
                        return
                    }
                }
                onCreateSuccess?()
            } else if let err = playlists.errors["create"] {
                errorMessage = err
            } else {
                errorMessage = "创建失败，请稍后重试"
            }
        }
    }
}
