import SwiftUI

/// 先创建空列表，再确认作品加入结果；失败后复用已创建的列表重试。
/// 提交期间禁止重复操作，失败时保留输入并显示错误。
struct CreatePlaylistView: View {
    @Environment(PlaylistService.self) private var playlists
    @Environment(AuthSession.self) private var auth
    @Environment(WorkPlaylistMembershipService.self) private var membership
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel

    /// 创建成功后需要加入的初始作品；nil 表示只创建空列表。
    var autoAddWorkID: Int? = nil
    var autoAddWorkIDs: [Int] = []
    /// 成功后由呈现入口决定关闭面板还是返回上一级列表。
    var onCreateSuccess: (() -> Void)? = nil
    var leadingAccessory: AnyView? = nil
    var onClose: (() -> Void)? = nil

    @State private var name: String = ""
    @State private var privacy: Int = 0
    @State private var locale: String = "zh-CN"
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

    private var accountError: String? {
        guard let presentationContext else { return nil }
        guard let accountKey = presentationContext.accountKey,
              let currentAccountKey = auth.authenticatedSessionKey else {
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
        CompactFormPanel(title: NeiroLocalization.string("新建播放列表"), onClose: { (onClose ?? { floatingPanel.dismiss() })() },
                         leadingAccessory: leadingAccessory, footer: AnyView(submitButton)) {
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
        .onAppear {
            if presentationContext == nil {
                presentationContext = PresentationContext(accountKey: auth.authenticatedSessionKey,
                                                          panelID: floatingPanel.currentPresentationID)
            }
            isVisible = true
            errorMessage = nil
        }
        .onDisappear { isVisible = false }
    }

    // MARK: - 表单

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("名称")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(FloatingPanelTheme.secondaryText)
                TextField("输入播放列表名称", text: $name)
                    .textFieldStyle(.plain)
                    .foregroundStyle(FloatingPanelTheme.primaryText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 14)
                    .background(FloatingPanelTheme.secondaryButtonFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .onChange(of: name) { _, _ in errorMessage = nil }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("隐私")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(FloatingPanelTheme.secondaryText)
                HStack(spacing: 8) {
                    ForEach(Array([LocalizedStringKey("私享"), "不公开", "公开"].enumerated()), id: \.offset) { value, title in
                        Button { privacy = value } label: {
                            Text(title)
                                .frame(maxWidth: .infinity)
                                .neiroSelection(isSelected: privacy == value)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(privacy == value ? .isSelected : [])
                    }
                }
                .accessibilityLabel("隐私")
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("区域")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(FloatingPanelTheme.secondaryText)
                TextField("zh-CN", text: $locale)
                    .textFieldStyle(.plain)
                    .foregroundStyle(FloatingPanelTheme.primaryText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 14)
                    .background(FloatingPanelTheme.secondaryButtonFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("描述（可选）")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(FloatingPanelTheme.secondaryText)
                TextField("描述（可选）", text: $description, axis: .vertical)
                    .lineLimit(1...2)
                    .textFieldStyle(.plain)
                    .foregroundStyle(FloatingPanelTheme.primaryText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                    .frame(minHeight: 44)
                    .background(FloatingPanelTheme.secondaryButtonFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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

    // MARK: - 提交

    private var submitButton: some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let canSubmit = !trimmed.isEmpty && !playlists.isCreating && !isSubmitting
            && isCurrentPresentation && accountError == nil
        return Button {
            submit(trimmed: trimmed)
        } label: {
            HStack(spacing: 6) {
                if playlists.isCreating || isSubmitting {
                    ProgressView().tint(NeiroTheme.textSecondary)
                }
                Text(createdPlaylistID == nil ? "创建" : "重试添加作品")
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(CompactPrimaryActionStyle())
        .disabled(!canSubmit)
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
            if createdPlaylistID == nil {
                createdPlaylistID = await playlists.createPlaylist(
                    name: trimmed, privacy: privacy, locale: locale,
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
                        errorMessage = "列表已创建，暂时无法确认列表信息。点击下方重试添加。"
                        return
                    }
                }
                let missing = initialWorks.filter { membership.isInPlaylist(workID: $0, playlistID: id) != true }
                if !missing.isEmpty {
                    let added = await playlists.addWorks(playlistID: id, workIDs: missing)
                    guard isCurrentPresentation, accountError == nil else { return }
                    guard added else {
                        errorMessage = "列表已创建，部分作品未确认加入。点击下方重试，不会重复创建列表。"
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
