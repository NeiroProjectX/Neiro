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
        ScrollView {
            contentView
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .background(NeiroTheme.background)
        .neiroSheetHeader(title: NeiroLocalization.string("标记进度"))
        .task(id: taskKey) {
            // 写入要求完整草稿，以免覆盖尚未加载的评分与评论。
            if isCurrentSession {
                await review.ensureCompleteReview(for: workID)
            }
        }
    }

    private var taskKey: String {
        "\(workID)|\(accountKey)|\(auth.isCloudAuthenticated)|\(auth.effectiveCloudSessionRevision)"
    }

    private var isCurrentSession: Bool {
        auth.isCloudAuthenticated && auth.effectiveCloudSessionRevision == sessionRevision
    }

    @ViewBuilder
    private var contentView: some View {
        if auth.isSelfHostedCloudSession {
            if !auth.isCloudAuthenticated {
                VStack(spacing: 12) {
                    Image(systemName: "person.crop.circle.badge.exclamationmark")
                        .font(.system(size: 32))
                        .foregroundStyle(FloatingPanelTheme.tertiaryText)
                    Text("请登录当前自建服务器")
                        .font(.subheadline)
                        .foregroundStyle(FloatingPanelTheme.secondaryText)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, minHeight: 140)
                .padding(.horizontal, 16)
            } else if isCurrentSession {
                authenticatedContent
            } else {
                Text("账户已变化，请重新打开菜单")
                    .foregroundStyle(FloatingPanelTheme.secondaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding()
            }
        } else {
            switch auth.state {
            case .restoring, .authenticating:
                // 未知状态展示骨架占位，加载完成前不展示未确认选项。
                skeletonRows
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
            skeletonRows
        } else {
            rows(knownProgress: knownProgress, canWrite: canWrite, isWriting: isWriting, isComplete: isComplete)
        }
    }

    private var skeletonRows: some View {
        let labelWidths: [CGFloat] = [68, 56, 72, 56, 56, 72]
        return VStack(spacing: 6) {
            ForEach(0..<labelWidths.count, id: \.self) { index in
                HStack(spacing: 12) {
                    NeiroSkeletonBlock(cornerRadius: 6)
                        .frame(width: 22, height: 22)
                    NeiroSkeletonBlock(cornerRadius: 6)
                        .frame(width: labelWidths[index], height: 15)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 46)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(NeiroTheme.surface)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(NeiroTheme.hairline, lineWidth: 0.6)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(NeiroLocalization.string("加载中…"))
    }

    /// 部分快照可高亮已知进度；只有完整快照才能确认“未标记”。
    @ViewBuilder
    private func rows(knownProgress: ReviewProgress?, canWrite: Bool, isWriting: Bool, isComplete: Bool) -> some View {
        VStack(spacing: 6) {
            progressRow(nil, label: "未标记", icon: "circle",
                        selected: isComplete && knownProgress == nil,
                        isComplete: isComplete, isWriting: isWriting, canWrite: canWrite)
            ForEach(ReviewProgress.allCases) { p in
                progressRow(p, label: p.localizedKey, icon: p.iconName,
                            selected: knownProgress == p,
                            isComplete: isComplete, isWriting: isWriting, canWrite: canWrite)
            }
            if let err = review.errors[workID] {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.dangerText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
        }
    }

    private func progressRow(_ progress: ReviewProgress?, label: LocalizedStringKey, icon: String,
                             selected: Bool, isComplete: Bool, isWriting: Bool, canWrite: Bool) -> some View {
        Button {
            guard canWrite, let presentationID = floatingPanel.currentPresentationID else { return }
            Task { await mark(progress, presentationID: presentationID) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .symbolVariant(.none)
                    .font(.body.weight(selected ? .semibold : .regular))
                    .frame(width: 22)
                Text(label)
                    .font(.body.weight(selected ? .bold : .medium))
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.bold))
                }
            }
            .foregroundStyle(selected ? NeiroTheme.accentText : NeiroTheme.textPrimary)
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? Color.clear : NeiroTheme.surface)
            )
            .overlay {
                if isWriting && selected {
                    ProgressRowSyncOverlay(cornerRadius: 10)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        selected ? NeiroTheme.accentText : NeiroTheme.hairline,
                        lineWidth: selected ? 1.5 : 0.6
                    )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // 提交中仅禁止命中而不置灰，避免其余选项整体变暗。
        .disabled(!isComplete)
        .allowsHitTesting(canWrite)
        .accessibilityLabel(Text(label))
        .accessibilityValue(NeiroLocalization.string(isWriting ? "更新中" : (selected ? "已选中" : "")))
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

/// 标记提交期间在当前选中项上呈现轻柔扫光，替代会致整页变暗的菊花转圈。
private struct ProgressRowSyncOverlay: View {
    let cornerRadius: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if !reduceMotion {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            let highlightColor = (colorScheme == .dark ? Color.white : NeiroTheme.accentCrimson)
                .opacity(colorScheme == .dark ? 0.12 : 0.14)
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: false)) { timeline in
                let progress = NeiroSkeletonClock.normalizedProgress(
                    at: timeline.date.timeIntervalSinceReferenceDate,
                    duration: 1.05
                )
                let phase = CGFloat(-0.65 + progress * 1.80)

                Canvas { context, size in
                    guard size.width > 0, size.height > 0 else { return }
                    let rect = CGRect(origin: .zero, size: size)
                    context.clip(to: shape.path(in: rect))

                    let width = max(size.width, 80)
                    let height = max(size.height, 44)
                    let bandW = width * 0.45
                    let bandH = height * 2.2
                    context.translateBy(x: 0.5 * size.width + phase * width * 1.4, y: 0.5 * size.height - height * 0.6)
                    context.rotate(by: .degrees(20))
                    let bandRect = CGRect(x: -0.5 * bandW, y: -0.5 * bandH, width: bandW, height: bandH)
                    context.fill(
                        Path(bandRect),
                        with: .linearGradient(
                            Gradient(colors: [.clear, highlightColor, .clear]),
                            startPoint: CGPoint(x: bandRect.minX, y: bandRect.midY),
                            endPoint: CGPoint(x: bandRect.maxX, y: bandRect.midY)
                        )
                    )
                }
            }
            .allowsHitTesting(false)
        }
    }
}
