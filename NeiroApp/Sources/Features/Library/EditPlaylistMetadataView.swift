import SwiftUI
import Observation

/// 编辑表单的呈现身份与提交生命周期；业务授权由播放列表服务负责。
@MainActor @Observable
final class PlaylistMetadataEditSession {
    struct Context: Equatable {
        let accountKey: String?
        let panelID: Int?
    }

    enum Outcome {
        case saved
        case failed(String)
    }

    private var openedContext: Context?
    private var isVisible = false
    private(set) var isSubmitting = false
    private(set) var errorMessage: String?

    func appear(in context: Context) {
        if openedContext == nil { openedContext = context }
        isVisible = true
    }

    func disappear() { isVisible = false }
    func clearError() { errorMessage = nil }

    func accountError(in context: Context) -> String? {
        guard let openedContext else { return nil }
        guard let accountKey = openedContext.accountKey, let currentKey = context.accountKey else {
            return "登录已失效，请重新登录后打开编辑播放列表。"
        }
        return accountKey == currentKey ? nil : "账户已切换，请重新打开编辑播放列表。"
    }

    func canSave(in context: Context) -> Bool {
        !isSubmitting && isCurrentPanel(context) && accountError(in: context) == nil
    }

    func save(context: @MainActor () -> Context,
              mutation: @MainActor () async -> Outcome,
              didSave: @MainActor (Int) -> Void) async {
        guard !isSubmitting, isCurrentPanel(context()) else { return }
        if let message = accountError(in: context()) {
            errorMessage = message
            return
        }
        errorMessage = nil
        isSubmitting = true
        defer { isSubmitting = false }
        let outcome = await mutation()
        let current = context()
        guard isCurrentPanel(current) else { return }
        if let message = accountError(in: current) {
            errorMessage = message
            return
        }
        switch outcome {
        case .saved:
            if let panelID = current.panelID { didSave(panelID) }
        case .failed(let message):
            errorMessage = message
        }
    }

    private func isCurrentPanel(_ context: Context) -> Bool {
        guard isVisible, let panelID = openedContext?.panelID else { return false }
        return context.panelID == panelID
    }
}

/// 编辑自有非系统播放列表的名称、说明与隐私设置。
/// 失败时保留草稿；服务层再次校验所有权与输入。
struct EditPlaylistMetadataView: View {
    @Environment(PlaylistService.self) private var playlists
    @Environment(AuthSession.self) private var auth
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(\.neiroSheetPresented) private var isSheetPresented

    let playlist: PlaylistSummary
    private let accountKeyAtPresentation: String?

    @State private var name: String
    @State private var description: String
    @State private var privacy: Int
    @State private var session = PlaylistMetadataEditSession()

    init(playlist: PlaylistSummary, accountKeyAtPresentation: String?) {
        self.playlist = playlist
        self.accountKeyAtPresentation = accountKeyAtPresentation
        // 隐私缺失时按私享预填，避免无意扩大列表可见范围。
        _name = State(initialValue: playlist.name)
        _description = State(initialValue: playlist.description ?? "")
        _privacy = State(initialValue: playlist.privacy ?? 0)
    }

    var body: some View {
        Group {
            if isSheetPresented {
                sheetBody
            } else {
                CompactFormPanel(title: NeiroLocalization.string("编辑播放列表"), onClose: { floatingPanel.dismiss() },
                                 footer: AnyView(submitButton)) {
                    bodyContent
                }
            }
        }
        .onAppear {
            session.appear(in: .init(accountKey: accountKeyAtPresentation,
                                    panelID: floatingPanel.currentPresentationID))
        }
        .onDisappear { session.disappear() }
    }

    private var sheetBody: some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let canSubmit = !trimmed.isEmpty && session.canSave(in: currentContext)
        return ScrollView {
            bodyContent
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 12)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .background(NeiroTheme.background)
        .neiroSheetHeader(title: NeiroLocalization.string("编辑播放列表")) {
            Button {
                submit(trimmed: trimmed)
            } label: {
                if session.isSubmitting {
                    ProgressView().scaleEffect(0.85)
                } else {
                    Text("保存")
                }
            }
            .buttonStyle(NeiroTextActionStyle())
            .disabled(!canSubmit)
        }
    }

    @ViewBuilder
    private var bodyContent: some View {
        if let message = session.accountError(in: currentContext) {
            Text(message)
                .font(.callout)
                .foregroundStyle(NeiroTheme.dangerText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
        } else {
            form
        }
    }

    @MainActor
    static func present(playlist: PlaylistSummary, accountKey: String?, in panel: FloatingPanelCoordinator) {
        panel.present(
            EditPlaylistMetadataView(playlist: playlist, accountKeyAtPresentation: accountKey)
        )
    }

    private var currentContext: PlaylistMetadataEditSession.Context {
        .init(accountKey: auth.effectiveCloudSessionKey, panelID: floatingPanel.currentPresentationID)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text("名称")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(FloatingPanelTheme.secondaryText)
                TextField("输入播放列表名称", text: $name)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(isSheetPresented ? NeiroTheme.surface : FloatingPanelTheme.fieldFill,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
                    }
                    .onChange(of: name) { _, _ in session.clearError() }
            }

            if !auth.isSelfHostedCloudSession {
                VStack(alignment: .leading, spacing: 8) {
                    Text("隐私")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(FloatingPanelTheme.secondaryText)
                    HStack(spacing: 8) {
                        ForEach(Array([LocalizedStringKey("私享"), "不公开", "公开"].enumerated()), id: \.offset) { value, title in
                            let isSelected = privacy == value
                            Button { privacy = value } label: {
                                Text(title)
                                    .font(.subheadline.weight(isSelected ? .bold : .semibold))
                                    .foregroundStyle(isSelected ? Color.white : NeiroTheme.textPrimary)
                                    .frame(maxWidth: .infinity)
                                    .frame(minHeight: 36)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(isSelected ? NeiroTheme.accentCrimson : (isSheetPresented ? NeiroTheme.surface : FloatingPanelTheme.secondaryActionFill))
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
                    .foregroundStyle(FloatingPanelTheme.secondaryText)
                TextField("描述", text: $description, axis: .vertical)
                    .lineLimit(2...3)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(minHeight: 52, alignment: .topLeading)
                    .background(isSheetPresented ? NeiroTheme.surface : FloatingPanelTheme.fieldFill,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
                    }
            }
            if let message = session.errorMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.dangerText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
        }
        .foregroundStyle(FloatingPanelTheme.primaryText)
        .disabled(session.isSubmitting)
    }


    private var submitButton: some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let canSubmit = !trimmed.isEmpty && session.canSave(in: currentContext)
        return Button {
            submit(trimmed: trimmed)
        } label: {
            HStack(spacing: 6) {
                if session.isSubmitting {
                    ProgressView().tint(NeiroTheme.textSecondary)
                }
                Text("保存")
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(CompactPrimaryActionStyle())
        .disabled(!canSubmit)
    }

    private func submit(trimmed: String) {
        let desc = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedPrivacy = privacy
        Task { @MainActor in
            await session.save(context: { currentContext }, mutation: {
                let ok = await playlists.editMetadata(
                    playlistID: playlist.id,
                    name: trimmed,
                    description: desc.isEmpty ? nil : desc,
                    privacy: savedPrivacy
                )
                if ok { return .saved }
                return .failed(playlists.mutationError(op: "edit", playlistID: playlist.id) ?? "保存失败，请稍后重试")
            }, didSave: { panelID in
                floatingPanel.dismiss(ifCurrent: panelID)
            })
        }
    }
}
