import SwiftUI

/// 编辑评价正文，保留原评分与进度；仅接受完整快照和加载草稿时的登录会话。
/// 空正文清除评论，保存失败保留草稿，取消不写入。
struct ReviewEditView: View {
    let workID: Int
    let workTitle: String
    var detachedController: CrossSiteWorkAccountController? = nil

    @Environment(UserReviewService.self) private var review
    @Environment(AuthSession.self) private var auth
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(\.asmrAPI) private var api

    @State private var draft = ReviewEditorDraft()
    @State private var draftLoadGeneration: UInt64 = 0

    private var isOriginAuthenticated: Bool {
        if let detachedController {
            return detachedController.isOriginAuthenticated(auth: auth)
        }
        return auth.isCloudAuthenticated
    }

    private var originSessionKey: String {
        if let detachedController {
            return detachedController.sessionIdentity(auth: auth)
        }
        return "\(auth.isCloudAuthenticated)|\(auth.effectiveCloudSessionRevision)"
    }

    var body: some View {
        let canEdit = isOriginAuthenticated && !isLoading && hasLoadedDraft
            && snap?.completeness == .complete
        ScrollView {
            contentView
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 12)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .background(NeiroTheme.background)
        .neiroSheetHeader(
            title: NeiroLocalization.string("编辑评论"),
            leading: {
                if canEdit && !draft.reviewText.isEmpty {
                    Button("清空") {
                        draft.reviewText = ""
                    }
                    .buttonStyle(NeiroTextActionStyle())
                    .disabled(isWriting)
                }
            },
            trailing: {
                if canEdit {
                    saveButton
                }
            }
        )
        .task(id: taskKey) { await loadDraft(retry: false) }
    }

    private var taskKey: String { "\(workID)|\(originSessionKey)" }
    private var hasLoadedDraft: Bool { draft.sessionKey != nil }

    /// 在登录或自建服会话仍有效时，用完整评价快照初始化草稿。
    private func loadDraft(retry: Bool) async {
        draftLoadGeneration &+= 1
        let generation = draftLoadGeneration
        let capturedKey = originSessionKey
        draft.reset()
        guard isOriginAuthenticated else { return }
        if let detachedController {
            guard let api else { return }
            await detachedController.ensureCompleteReview(workID: workID, api: api, auth: auth, forceRefresh: retry)
        } else if retry {
            await review.retryCompleteReview(for: workID)
        } else {
            await review.ensureCompleteReview(for: workID)
        }
        guard !Task.isCancelled, generation == draftLoadGeneration,
              isOriginAuthenticated, originSessionKey == capturedKey else { return }
        draft.load(snapshot: snap, sessionKey: capturedKey)
    }

    private var snap: ReviewSnapshot? {
        if let detachedController { return detachedController.reviewSnapshot }
        return review.snapshot(for: workID)
    }
    private var isLoading: Bool {
        if let detachedController { return detachedController.reviewLoading }
        return review.loadingWorks.contains(workID)
    }
    private var isWriting: Bool {
        if let detachedController { return detachedController.isWritingAnyReview }
        return review.writingWorks.contains(workID)
    }
    private var loadError: String? {
        if let detachedController { return detachedController.reviewError }
        return review.errors[workID]
    }

    // MARK: - 内容分支

    @ViewBuilder
    private var contentView: some View {
        if let detachedController {
            if detachedController.isOriginAuthenticated(auth: auth) {
                authenticatedContent
            } else if detachedController.isSelfHosted {
                statusView("请登录当前自建服务器")
            } else if detachedController.isVerifyingOrigin(auth: auth) {
                statusView("验证中…")
            } else {
                statusView("登录后可评价")
            }
        } else if auth.isSelfHostedCloudSession {
            if auth.isCloudAuthenticated {
                authenticatedContent
            } else {
                statusView("请登录当前自建服务器")
            }
        } else {
            switch auth.state {
            case .restoring, .authenticating:
                statusView("验证中…")
            case .loggedOut, .expired:
                statusView("登录后可评价")
            case .authenticated:
                authenticatedContent
            }
        }
    }

    @ViewBuilder
    private var authenticatedContent: some View {
        if isLoading {
            VStack(alignment: .leading, spacing: 12) {
                NeiroSkeletonBlock(cornerRadius: 5)
                    .frame(width: 140, height: 22)
                NeiroSkeletonBlock(cornerRadius: 10)
                    .frame(height: 76)
            }
            .frame(maxWidth: .infinity, minHeight: 100, alignment: .topLeading)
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
        TextField("写下对作品的评价…", text: $draft.reviewText, axis: .vertical)
            .lineLimit(3...4)
            .font(.subheadline)
            .textFieldStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minHeight: 74, alignment: .topLeading)
            .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
            }
            .foregroundStyle(NeiroTheme.textPrimary)
            .disabled(isWriting)
    }

    // MARK: - 保存

    private var saveButton: some View {
        Button {
            guard let presentationID = floatingPanel.currentPresentationID else { return }
            Task {
                guard floatingPanel.currentPresentationID == presentationID,
                      let savedKey = draft.sessionKey,
                      isOriginAuthenticated,
                      savedKey == originSessionKey,
                      snap?.completeness == .complete else {
                    return
                }
                let ok: Bool
                if let detachedController, let api {
                    ok = await detachedController.saveReview(
                        workID: workID,
                        rating: snap?.rating ?? 0,
                        reviewText: draft.reviewText,
                        progress: snap?.progress,
                        api: api,
                        auth: auth
                    )
                } else {
                    ok = await review.saveReview(
                        workID: workID,
                        rating: snap?.rating ?? 0,
                        reviewText: draft.reviewText,
                        progress: snap?.progress
                    )
                }
                if ok, isOriginAuthenticated, originSessionKey == savedKey {
                    floatingPanel.dismiss(ifCurrent: presentationID)
                }
            }
        } label: {
            if isWriting {
                ProgressView().scaleEffect(0.85)
            } else {
                Text("保存")
            }
        }
        .buttonStyle(NeiroTextActionStyle())
        .disabled(isWriting)
    }
}

/// 可编辑草稿只在完整快照与会话身份同时就绪时成立。
struct ReviewEditorDraft {
    var reviewText = ""
    private(set) var sessionKey: String?

    mutating func load(snapshot: ReviewSnapshot?, sessionKey: String) {
        guard let snapshot, snapshot.completeness == .complete else {
            reset()
            return
        }
        reviewText = snapshot.reviewText ?? ""
        self.sessionKey = sessionKey
    }

    mutating func reset() {
        reviewText = ""
        sessionKey = nil
    }
}
