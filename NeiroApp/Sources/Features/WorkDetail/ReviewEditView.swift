import SwiftUI

/// 编辑评价正文，保留原评分与进度；仅接受完整快照和加载草稿时的登录会话。
/// 空正文清除评论，保存失败保留草稿，取消不写入。
struct ReviewEditView: View {
    let workID: Int
    let workTitle: String

    @Environment(UserReviewService.self) private var review
    @Environment(AuthSession.self) private var auth
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel

    @State private var draft = ReviewEditorDraft()
    @State private var draftLoadGeneration: UInt64 = 0

    var body: some View {
        CompactFormPanel(title: NeiroLocalization.string("编辑评论"), onClose: { floatingPanel.dismiss() }, footer: footer) {
            contentView
                .padding(.top, 4)
        }
        .task(id: taskKey) { await loadDraft(retry: false) }
    }

    private var taskKey: String { "\(workID)|\(auth.sessionRevision)|\(auth.state)" }
    private var hasLoadedDraft: Bool { draft.sessionRevision != nil }

    /// 在登录会话仍有效时，用完整评价快照初始化草稿。
    private func loadDraft(retry: Bool) async {
        draftLoadGeneration &+= 1
        let generation = draftLoadGeneration
        let revision = auth.sessionRevision
        draft.reset()
        guard auth.state == .authenticated else { return }
        if retry {
            await review.retryCompleteReview(for: workID)
        } else {
            await review.ensureCompleteReview(for: workID)
        }
        guard !Task.isCancelled, generation == draftLoadGeneration,
              auth.state == .authenticated, auth.sessionRevision == revision else { return }
        draft.load(snapshot: snap, sessionRevision: revision)
    }

    private var snap: ReviewSnapshot? { review.snapshot(for: workID) }
    private var isLoading: Bool { review.loadingWorks.contains(workID) }
    private var isWriting: Bool { review.writingWorks.contains(workID) }
    private var loadError: String? { review.errors[workID] }

    private var footer: AnyView? {
        guard auth.state == .authenticated, !isLoading, hasLoadedDraft,
              snap?.completeness == .complete else { return nil }
        return AnyView(saveButton)
    }

    // MARK: - 内容分支

    @ViewBuilder
    private var contentView: some View {
        switch auth.state {
        case .restoring, .authenticating:
            statusView("验证中…")
        case .loggedOut, .expired:
            statusView("登录后可评价")
        case .authenticated:
            authenticatedContent
        }
    }

    @ViewBuilder
    private var authenticatedContent: some View {
        if isLoading {
            ProgressView()
                .tint(FloatingPanelTheme.primaryText)
                .frame(maxWidth: .infinity, minHeight: 100)
        } else if hasLoadedDraft, snap?.completeness == .complete {
            editForm
        } else {
            // 部分或缺失快照只允许重试，不展示可编辑默认值。
            errorRetryView
        }
    }

    /// `key` 用 `LocalizedStringKey`：`Text(String)` 是原样显示的重载，不会查语言表。
    private func statusView(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.subheadline)
            .foregroundStyle(FloatingPanelTheme.secondaryText)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 100)
    }

    private var errorRetryView: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.title2)
                .foregroundStyle(FloatingPanelTheme.tertiaryText)
            Text((loadError ?? "加载失败").neiroLocalized)
                .font(.subheadline)
                .foregroundStyle(FloatingPanelTheme.secondaryText)
                .multilineTextAlignment(.center)
            Button("重试") {
                Task {
                    await loadDraft(retry: true)
                }
            }
            .buttonStyle(NeiroTextActionStyle())
        }
        .frame(maxWidth: .infinity, minHeight: 120)
    }

    // MARK: - 评论编辑表单

    private var editForm: some View {
        VStack(spacing: 16) {
            textSection
            if let err = loadError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(FloatingPanelTheme.accent)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    // MARK: - 评论文本

    private var textSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if !draft.reviewText.isEmpty {
                    Button("清空") {
                        draft.reviewText = ""
                    }
                    .buttonStyle(NeiroTextActionStyle())
                    .disabled(isWriting)
                }
                Spacer()
            }
            TextEditor(text: $draft.reviewText)
                .frame(height: 96)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(FloatingPanelTheme.secondaryButtonFill))
                .foregroundStyle(FloatingPanelTheme.primaryText)
                .scrollContentBackground(.hidden)
                .disabled(isWriting)
                .overlay(alignment: .topLeading) {
                    if draft.reviewText.isEmpty {
                        // 占位文字与输入文本对齐，避免和光标重叠。
                        Text("说点什么吧…")
                            .font(.subheadline)
                            .foregroundStyle(FloatingPanelTheme.tertiaryText)
                            .padding(.leading, 14)
                            .padding(.top, 14)
                            .allowsHitTesting(false)
                    }
                }
        }
    }

    // MARK: - 保存

    private var saveButton: some View {
        Button {
            guard let presentationID = floatingPanel.currentPresentationID else { return }
            Task {
                guard floatingPanel.currentPresentationID == presentationID,
                      let revision = draft.sessionRevision,
                      auth.state == .authenticated,
                      revision == auth.sessionRevision,
                      snap?.completeness == .complete else {
                    return
                }
                let ok = await review.saveReview(
                    workID: workID,
                    rating: snap?.rating ?? 0,
                    reviewText: draft.reviewText,
                    progress: snap?.progress
                )
                if ok, auth.state == .authenticated, auth.sessionRevision == revision {
                    floatingPanel.dismiss(ifCurrent: presentationID)
                }
            }
        } label: {
            if isWriting {
                ProgressView().tint(NeiroTheme.textTertiary)
            } else {
                Text("保存")
            }
        }
        .buttonStyle(CompactPrimaryActionStyle(width: 112))
        .disabled(isWriting)
        .frame(maxWidth: .infinity)
    }
}

/// 可编辑草稿只在完整快照与会话身份同时就绪时成立。
struct ReviewEditorDraft {
    var reviewText = ""
    private(set) var sessionRevision: UInt64?

    mutating func load(snapshot: ReviewSnapshot?, sessionRevision: UInt64) {
        guard let snapshot, snapshot.completeness == .complete else {
            reset()
            return
        }
        reviewText = snapshot.reviewText ?? ""
        self.sessionRevision = sessionRevision
    }

    mutating func reset() {
        reviewText = ""
        sessionRevision = nil
    }
}
