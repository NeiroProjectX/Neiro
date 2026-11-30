import SwiftUI

/// 作品进度菜单；完整草稿加载后才允许写入，失败时保留菜单供重试。
struct WorkContextProgressView: View {
    let workID: Int
    let workSnapshot: Work
    /// 保留宿主传入的内容身份；写入资格由权威 sessionRevision 判断。
    let accountKey: String
    let sessionRevision: UInt64

    @Environment(UserReviewService.self) private var review
    @Environment(AuthSession.self) private var auth
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel

    var onCompleted: (() -> Void)? = nil

    init(workID: Int, workSnapshot: Work, accountKey: String, sessionRevision: UInt64, onCompleted: (() -> Void)? = nil) {
        self.workID = workID
        self.workSnapshot = workSnapshot
        self.accountKey = accountKey
        self.sessionRevision = sessionRevision
        self.onCompleted = onCompleted
    }

    var body: some View {
        NativeActionMenu(minimumWidth: 280) {
            contentView
        }
        .task(id: taskKey) {
            // 写入要求完整草稿，以免覆盖尚未加载的评分与评论。
            if isCurrentSession {
                await review.ensureCompleteReview(for: workID)
            }
        }
    }

    private var taskKey: String {
        "\(workID)|\(accountKey)|\(auth.state)|\(auth.sessionRevision)"
    }

    private var isCurrentSession: Bool {
        auth.state == .authenticated && auth.sessionRevision == sessionRevision
    }

    @ViewBuilder
    private var contentView: some View {
        switch auth.state {
        case .restoring, .authenticating:
            // 未知状态不能显示为已确认的“未标记”。
            rowsHeader(loading: true)
            rows(knownProgress: nil, canWrite: false, isWriting: false, isComplete: false)
        case .loggedOut, .expired:
            VStack(spacing: 12) {
                Image(systemName: "person.crop.circle.badge.exclamationmark")
                    .font(.system(size: 32))
                    .foregroundStyle(FloatingPanelTheme.tertiaryText)
                Text("标记作品需要登录 ASMR.ONE 账户")
                    .font(.subheadline)
                    .foregroundStyle(FloatingPanelTheme.secondaryText)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 140)
            .padding(.horizontal, 16)
        case .authenticated:
            if isCurrentSession {
                authenticatedContent
            } else {
                Text("账户已变化，请重新打开菜单")
                    .foregroundStyle(FloatingPanelTheme.secondaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding()
            }
        }
    }

    @ViewBuilder
    private var authenticatedContent: some View {
        let snapshot = review.snapshots[workID]
        let isLoading = review.loadingWorks.contains(workID)
        let isWriting = review.writingWorks.contains(workID)
        let isComplete = snapshot?.completeness == .complete
        let knownProgress = snapshot?.progress
        let canWrite = isComplete && !isWriting
        if isLoading && !isComplete {
            rowsHeader(loading: true)
        }
        rows(knownProgress: knownProgress, canWrite: canWrite, isWriting: isWriting, isComplete: isComplete)
    }

    @ViewBuilder
    private func rowsHeader(loading: Bool) -> some View {
        if loading {
            HStack(spacing: 8) {
                ProgressView().scaleEffect(0.7)
                Text("加载标记状态…")
                    .font(.caption)
                    .foregroundStyle(FloatingPanelTheme.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .frame(minHeight: 34)
        }
    }

    /// 部分快照可高亮已知进度；只有完整快照才能确认“未标记”。
    @ViewBuilder
    private func rows(knownProgress: ReviewProgress?, canWrite: Bool, isWriting: Bool, isComplete: Bool) -> some View {
        VStack(spacing: 0) {
            progressRow(nil, label: "未标记", icon: "circle",
                        selected: isComplete && knownProgress == nil,
                        isWriting: isWriting, canWrite: canWrite)
            ForEach(ReviewProgress.allCases) { p in
                progressRow(p, label: p.localizedKey, icon: p.iconName,
                            selected: knownProgress == p,
                            isWriting: isWriting, canWrite: canWrite)
            }
            if let err = review.errors[workID] {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(FloatingPanelTheme.accent)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
        }
        .padding(.vertical, 6)
    }

    private func progressRow(_ progress: ReviewProgress?, label: LocalizedStringKey, icon: String,
                             selected: Bool, isWriting: Bool, canWrite: Bool) -> some View {
        NeiroMenuButton(label, systemImage: icon, isSelected: selected, isLoading: isWriting && selected) {
            guard let presentationID = floatingPanel.currentPresentationID else { return }
            Task { await mark(progress, presentationID: presentationID) }
        }
        .buttonStyle(.plain)
        .disabled(!canWrite)
        .accessibilityLabel(Text(label))
        .accessibilityValue(isWriting ? "更新中" : (selected ? "已选中" : ""))
    }

    private func mark(_ progress: ReviewProgress?, presentationID: Int) async {
        guard floatingPanel.currentPresentationID == presentationID,
              isCurrentSession, !Task.isCancelled,
              review.snapshots[workID]?.completeness == .complete,
              !review.writingWorks.contains(workID) else { return }
        await review.updateProgress(work: workSnapshot, to: progress)
        guard floatingPanel.currentPresentationID == presentationID,
              isCurrentSession, !Task.isCancelled else { return }
        if review.errors[workID] == nil {
            onCompleted?()
            floatingPanel.dismiss(ifCurrent: presentationID)
        }
    }
}
