import SwiftUI

/// 社区标签提交的规则确认、执行锁与错误状态。
struct TagSubmissionState {
    enum Phase { case picking, confirmingRules, submitting }
    private(set) var phase = Phase.picking
    private(set) var errorMessage: String?

    var isSubmitting: Bool { phase == .submitting }
    var isConfirming: Bool { phase == .confirmingRules }

    mutating func request(rulesConfirmed: Bool) -> Bool {
        guard phase == .picking else { return false }
        errorMessage = nil
        phase = rulesConfirmed ? .submitting : .confirmingRules
        return isSubmitting
    }

    mutating func confirmRules() -> Bool {
        guard phase == .confirmingRules else { return false }
        phase = .submitting
        return true
    }

    mutating func cancelConfirmation() {
        guard isConfirming else { return }
        phase = .picking
    }

    mutating func fail(_ message: String) {
        guard isSubmitting else { return }
        phase = .picking
        errorMessage = message
    }

    mutating func invalidate() {
        phase = .picking
        errorMessage = nil
    }
}

// MARK: - 公开标签索引

/// 共享公开标签索引，避免重复打开弹窗时重新下载；标签列表不随账户变化。
@MainActor
private final class TagIndexHolder {
    static let shared = TagIndexHolder()
    var index: SearchCandidateIndex? = nil
}

/// 选择并提交作品社区标签，成功后刷新详情中的投票状态。
/// 提交绑定打开弹窗时的账户身份与请求代次，切换账户后丢弃旧响应；失败保留选择。
struct AddTagsToWorkView: View {
    let workID: Int
    /// 排除已有标签所依据的作品快照。
    let workSnapshot: Work
    /// 打开面板时的账户身份，提交前后均须与当前身份一致。
    let accountKey: String
    let api: AsmrAPI

    @Environment(AuthSession.self) private var auth
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel

    @State private var candidateIndex: SearchCandidateIndex?
    @State private var queryDraft: String = ""
    @State private var selectedTagIDs: Set<Int> = []
    @State private var submission = TagSubmissionState()
    @AppStorage("neiro.tags.voteRuleConfirmed") private var voteRuleConfirmed: Bool = false
    /// 提交代次，防旧请求成功/失败回写新 UI。
    @State private var operationGeneration: Int = 0
    /// 账户切换后保留提示，要求用户重新打开面板。
    @State private var accountSwitched: Bool = false

    init(workID: Int, workSnapshot: Work, accountKey: String, api: AsmrAPI) {
        self.workID = workID
        self.workSnapshot = workSnapshot
        self.accountKey = accountKey
        self.api = api
    }

    private var existingTagIDs: Set<Int> {
        Set((workSnapshot.tags?.tags ?? []).map { $0.id })
    }

    private var liveAccountKey: String {
        "\(auth.state)|\(auth.user?.name ?? "")|\(auth.user?.recommenderUuid ?? "")"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                fixedHeader
                if let err = submission.errorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.dangerText)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
                scrollContent
            }
            .padding(.top, 10)
            .padding(.bottom, 24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .background(NeiroTheme.background)
        .neiroSheetHeader(title: NeiroLocalization.string("添加标签")) {
            if !accountSwitched && auth.state == .authenticated {
                Button { startSubmit() } label: {
                    if submission.isSubmitting {
                        Text("添加中…")
                    } else if selectedTagIDs.isEmpty {
                        Text("添加")
                    } else {
                        Text("添加 (\(selectedTagIDs.count))")
                    }
                }
                .buttonStyle(NeiroTextActionStyle())
                .disabled(selectedTagIDs.isEmpty || submission.isSubmitting)
            }
        }
        .floatingConfirmation(
            NeiroLocalization.string("投票规则确认"),
            isPresented: Binding(
                get: { submission.isConfirming },
                set: { visible in
                    if !visible && submission.isConfirming {
                        submission.cancelConfirmation()
                    }
                }
            ),
            message: NeiroLocalization.string("仅支持站内已有标签，提交后需网站投票生效。"),
            confirmTitle: NeiroLocalization.string("确认添加"),
            cancelTitle: NeiroLocalization.string("取消"),
            onConfirm: { confirmAndAttach() }
        )
        .task {
            if candidateIndex == nil {
                let idx = TagIndexHolder.shared.index ?? SearchCandidateIndex(api: api)
                TagIndexHolder.shared.index = idx
                candidateIndex = idx
                await idx.ensureLoaded(.tag)
            }
        }
        .onChange(of: liveAccountKey) { _, _ in
            operationGeneration += 1
            submission.invalidate()
            accountSwitched = true
        }
    }

    @ViewBuilder
    private var fixedHeader: some View {
        if !accountSwitched && auth.state == .authenticated {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textTertiary)
                TextField("搜索标签", text: $queryDraft)
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .submitLabel(.search)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
            }
            .padding(.horizontal, 20)
        }
    }

    @ViewBuilder
    private var scrollContent: some View {
        if accountSwitched {
            accountSwitchedView
        } else {
            switch auth.state {
            case .restoring, .authenticating:
                LoadingView(text: "验证账户…", fillsSpace: false)
                    .frame(minHeight: 140)
            case .loggedOut, .expired:
                loginRequiredView
            case .authenticated:
                tagList
            }
        }
    }

    private var accountSwitchedView: some View {
        VStack(spacing: 12) {
            Image(systemName: "person.2.crop.square.stack")
                .font(.system(size: 40))
                .foregroundStyle(FloatingPanelTheme.secondaryText)
            Text("账户已切换，请重新打开")
                .font(.subheadline)
                .foregroundStyle(FloatingPanelTheme.secondaryText)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 160)
    }

    private var loginRequiredView: some View {
        VStack(spacing: 12) {
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .font(.system(size: 40))
                .foregroundStyle(FloatingPanelTheme.secondaryText)
            Text("添加标签需要登录 ASMR.ONE 账户")
                .font(.subheadline)
                .foregroundStyle(FloatingPanelTheme.secondaryText)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 160)
    }

    @ViewBuilder
    private var tagList: some View {
        let idx = candidateIndex
        VStack(spacing: 0) {
            if let idx {
                candidateList(idx)
            } else {
                LoadingView(text: "加载标签库…", fillsSpace: false)
                    .frame(minHeight: 140)
            }
        }
        .padding(.horizontal, 20)
    }

    @ViewBuilder
    private func candidateList(_ idx: SearchCandidateIndex) -> some View {
        let loadState = idx.state(for: .tag)
        switch loadState {
        case .loading:
            LoadingView(text: "加载标签库…", fillsSpace: false)
                .frame(minHeight: 140)
        case .error(let msg):
            VStack(spacing: 8) {
                Text("标签库加载失败")
                    .font(.subheadline)
                    .foregroundStyle(FloatingPanelTheme.secondaryText)
                Text(msg).font(.caption).foregroundStyle(FloatingPanelTheme.tertiaryText)
                Button("重试") { Task { await idx.retry(.tag) } }
                    .buttonStyle(NeiroTextActionStyle())
            }
            .frame(minHeight: 140)
        default:
            let entities = idx.filter(.tag, query: queryDraft, limit: 80)
                .filter { entity in
                    guard let tagID = Int(entity.id) else { return false }
                    return !existingTagIDs.contains(tagID)
                }
            if entities.isEmpty {
                Text(queryDraft.isEmpty ? "暂无可用标签" : "无匹配标签")
                    .font(.caption)
                    .foregroundStyle(FloatingPanelTheme.tertiaryText)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                FlowLayout(spacing: 8) {
                    ForEach(entities) { e in
                        tagChip(e)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func tagChip(_ e: SearchEntity) -> some View {
        let tagID = Int(e.id) ?? -1
        let isSelected = selectedTagIDs.contains(tagID)
        return Button {
            guard tagID > 0 else { return }
            if isSelected { selectedTagIDs.remove(tagID) }
            else { selectedTagIDs.insert(tagID) }
        } label: {
            HStack(spacing: 5) {
                Text(e.name)
                    .font(.caption.weight(isSelected ? .bold : .semibold))
                    .foregroundStyle(isSelected ? Color.white : NeiroTheme.textPrimary)
                    .lineLimit(1)
                Text("\(e.count)")
                    .font(.caption2.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(isSelected ? Color.white.opacity(0.86) : NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(minHeight: 34)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? NeiroTheme.accentCrimson : NeiroTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isSelected ? NeiroTheme.accentCrimson : NeiroTheme.hairline, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(submission.isSubmitting)
        .accessibilityLabel("\(e.name)，\(e.count) 部作品")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - 提交

    private func startSubmit() {
        guard !selectedTagIDs.isEmpty, !accountSwitched else { return }
        // 提交必须绑定打开面板时的账户。
        guard auth.state == .authenticated, liveAccountKey == accountKey else {
            submission.invalidate()
            accountSwitched = true
            return
        }
        if submission.request(rulesConfirmed: voteRuleConfirmed) { attachSelectedTags() }
    }

    private func confirmAndAttach() {
        // 确认规则期间可能切换账户，不能沿用进入确认页时的校验。
        guard !accountSwitched, auth.state == .authenticated, liveAccountKey == accountKey else {
            submission.invalidate()
            accountSwitched = true
            return
        }
        guard submission.confirmRules() else { return }
        voteRuleConfirmed = true
        attachSelectedTags()
    }

    private func attachSelectedTags() {
        guard let presentationID = floatingPanel.currentPresentationID else {
            submission.invalidate()
            return
        }
        let tagIDs = Array(selectedTagIDs)
        // 迟到响应只能更新原作品和原账户的操作状态。
        let capturedGen = operationGeneration
        let capturedLiveKey = liveAccountKey
        let capturedWorkID = workID
        Task { @MainActor in
            guard floatingPanel.currentPresentationID == presentationID else { return }
            guard capturedGen == operationGeneration, capturedLiveKey == liveAccountKey,
                  auth.state == .authenticated, !accountSwitched else {
                submission.invalidate()
                accountSwitched = true
                return
            }
            do {
                try await api.attachTagsToWork(workID: capturedWorkID, tagIDs: tagIDs)
                guard capturedGen == operationGeneration,
                      capturedLiveKey == liveAccountKey,
                      capturedWorkID == workID else { return }
                NotificationCenter.default.post(name: .workTagsChanged, object: capturedWorkID)
                floatingPanel.dismiss(ifCurrent: presentationID)
            } catch {
                guard floatingPanel.currentPresentationID == presentationID,
                      capturedGen == operationGeneration,
                      capturedLiveKey == liveAccountKey,
                      capturedWorkID == workID else { return }
                submission.fail(friendlySubmitError(error))
            }
        }
    }

    /// 仅展示受控错误，不暴露服务端响应正文。
    private func friendlySubmitError(_ error: Error) -> String {
        guard let apiError = error as? AsmrAPIError else {
            return "添加失败，请稍后重试"
        }
        switch apiError {
        case .transport:
            return "网络连接失败，请检查网络后重试"
        case .httpStatus(let code, _):
            // 400/403 未区分邮箱绑定与标签权限，不能推断具体原因。
            if code == 400 || code == 403 {
                return "操作失败，可能需要绑定邮箱或该标签不可添加"
            }
            return "添加失败（HTTP \(code)），请稍后重试"
        case .unauthorized:
            return "未登录或登录已过期"
        default:
            return "添加失败，请稍后重试"
        }
    }
}

// MARK: - 详情刷新通知

extension Notification.Name {
    /// 标签提交成功后的详情刷新通知。
    static let workTagsChanged = Notification.Name("neiro.work.tagsChanged")
}
