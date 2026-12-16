import SwiftUI

/// 本地音频导入统一半屏面板（居中留白聚焦）：在同一弹窗内承接来源选取、解包进度、加密密码、异常受阻与 DLsite 匹配确认。
struct LocalAudioImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var coordinator = LocalAudioImportCoordinator.shared
    @State private var archivePassword = ""
    @State private var pendingInboxCount = 0
    @State private var selectedDetent: PresentationDetent = .height(238)
    var onNavigateToStorage: (() -> Void)? = nil
    var onCommittedWork: ((Work) -> Void)? = nil

    private static let compactDetent: PresentationDetent = .height(238)

    var body: some View {
        ScrollView {
            VStack(alignment: .center, spacing: 12) {
                stageContent
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 18)
            .padding(.top, 6)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .top, spacing: 0) {
            sheetGradientHeader
        }
        .background(NeiroTheme.background)
        .toolbar(.hidden, for: .navigationBar)
        .neiroSheetSurface()
        .presentationDetents([Self.compactDetent, .medium, .large], selection: $selectedDetent)
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(coordinator.isExtracting)
        .onAppear {
            syncDetent(for: coordinator.stage)
            Task { await refreshPendingInboxCount() }
        }
        .onChange(of: stageDetentKey) { _, _ in
            syncDetent(for: coordinator.stage)
            Task { await refreshPendingInboxCount() }
        }
    }

    private func refreshPendingInboxCount() async {
        pendingInboxCount = await LocalAudioLibraryStore.shared.pendingInboxItemsAsync().count
    }

    /// 粗粒度阶段标识，避免解包 90ms 进度刷新或 RJ 输入逐字改动触发反复扫盘和回弹半屏高度。
    private var stageDetentKey: String {
        switch coordinator.stage {
        case .idle: return "idle"
        case .extracting: return "extracting"
        case .cancelled: return "cancelled"
        case .blocked(let failure):
            if case .encrypted = failure { return "blocked-encrypted" }
            return "blocked-other"
        case .confirming(let candidates):
            return candidates.count > 1 ? "confirming-many" : "confirming-single"
        }
    }

    private func syncDetent(for stage: LocalAudioImportCoordinator.Stage) {
        switch stage {
        case .idle, .extracting, .cancelled:
            selectedDetent = Self.compactDetent
        case .blocked(let failure):
            if case .encrypted = failure {
                selectedDetent = .medium
            } else {
                selectedDetent = Self.compactDetent
            }
        case .confirming(let candidates):
            selectedDetent = candidates.count > 1 ? .large : .medium
        }
    }

    // MARK: - 顶部固定标题与纯文字动作

    private var sheetGradientHeader: some View {
        CenteredHeaderRow(sideWidth: 68, height: 44) {
            headerLeadingButton
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 4)
        } title: {
            TransparentHeaderTitle(style: .compact, title: NeiroLocalization.string("导入本地音频"))
        } trailing: {
            headerTrailingButton
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.trailing, 4)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 6)
        .background(NeiroTopFadeGradient(tailPadding: 12))
    }

    @ViewBuilder
    private var headerLeadingButton: some View {
        if case .confirming = coordinator.stage {
            Button("清空") {
                coordinator.resetToIdle()
            }
            .buttonStyle(NeiroTextActionStyle(tint: NeiroTheme.textSecondary))
            .disabled(coordinator.isCommitting)
        }
    }

    @ViewBuilder
    private var headerTrailingButton: some View {
        switch coordinator.stage {
        case .idle, .cancelled, .blocked:
            Button("取消") {
                coordinator.dismissAndCleanup()
                dismiss()
            }
            .buttonStyle(NeiroTextActionStyle())
        case .extracting:
            Button("停止") {
                coordinator.cancelActiveImport()
            }
            .buttonStyle(NeiroTextActionStyle())
        case .confirming:
            Button("导入") {
                Task {
                    if let record = await coordinator.commitAllCandidates() {
                        onCommittedWork?(record.toWork())
                    }
                    dismiss()
                }
            }
            .buttonStyle(NeiroTextActionStyle())
            .disabled(coordinator.isCommitting)
        }
    }

    // MARK: - 分阶段主体内容

    @ViewBuilder
    private var stageContent: some View {
        switch coordinator.stage {
        case .idle:
            idleStageView
        case .extracting(let progress):
            extractingCard(progress)
        case .cancelled(let fileName):
            cancelledStageView(fileName)
        case .blocked(let failure):
            blockedStageView(failure)
        case .confirming(let candidates):
            confirmingStageView(candidates)
        }
    }

    // MARK: - 初始待选

    private var idleStageView: some View {
        VStack(spacing: 14) {
            Text("ZIP · RAR · 7z · 分卷 · 音频")
                .font(.system(size: 12.5))
                .foregroundStyle(NeiroTheme.textTertiary)
                .lineLimit(1)

            primaryCompactButton(titleKey: "选取压缩包或音频") {
                presentFileAndArchivePicker()
            }

            dlsiteCheckboxRow

            if pendingInboxCount > 0 {
                HStack(spacing: 6) {
                    Text(String(format: NeiroLocalization.string("导入目录有 %lld 项待处理"), Int64(pendingInboxCount)))
                        .font(.system(size: 12.5).monospacedDigit())
                        .foregroundStyle(NeiroTheme.textSecondary)
                    Text("·")
                        .font(.system(size: 12.5))
                        .foregroundStyle(NeiroTheme.textTertiary)
                    Button("立即导入") {
                        coordinator.importInboxItems()
                    }
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(NeiroTheme.accentText)
                    .buttonStyle(.plain)
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 10)
        .padding(.bottom, 4)
    }

    /// 复用首次使用须知同款无底板方形勾选框，居中对齐。
    private var dlsiteCheckboxRow: some View {
        let isOffline = APIClient.isPureOfflineMode
        let isChecked = !isOffline && coordinator.fetchDLsiteEnabled

        return Button {
            guard !isOffline else { return }
            coordinator.fetchDLsiteEnabled.toggle()
            NeiroHaptics.impact(.light)
        } label: {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(isChecked ? NeiroTheme.accentCrimson : Color.clear)
                    .frame(width: 17, height: 17)
                    .overlay {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(
                                isChecked
                                    ? NeiroTheme.accentCrimson
                                    : NeiroTheme.textTertiary.opacity(0.42),
                                lineWidth: 1.5
                            )
                    }
                    .overlay {
                        if isChecked {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }

                Text("自动拉取 DLsite 作品信息")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isOffline ? NeiroTheme.textTertiary : (isChecked ? NeiroTheme.textPrimary : NeiroTheme.textSecondary))
                    .lineLimit(1)
            }
            .padding(.horizontal, 6)
            .frame(minHeight: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isOffline)
        .accessibilityAddTraits(isChecked ? [.isSelected] : [])
    }

    // MARK: - 解包与分卷合并

    private func extractingCard(_ progress: LocalAudioImportProgress) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center, spacing: 10) {
                Text(progress.itemName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if progress.queueTotal > 1 {
                        Text("\(progress.queueIndex)/\(progress.queueTotal)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(NeiroTheme.textTertiary)
                    }
                    if let fraction = progress.fraction {
                        Text("\(Int((fraction * 100).rounded()))%")
                            .font(.footnote.weight(.bold).monospacedDigit())
                            .foregroundStyle(NeiroTheme.accentText)
                    }
                }
            }

            if let fraction = progress.fraction {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(NeiroTheme.controlFill)
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(NeiroTheme.accentCrimson)
                            .frame(width: max(6, proxy.size.width * fraction))
                    }
                }
                .frame(height: 3.5)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(NeiroTheme.accentCrimson)
            }

            Text(progress.currentMemberPath)
                .font(.caption.monospacedDigit())
                .foregroundStyle(NeiroTheme.textTertiary)
                .lineLimit(1)
                .truncationMode(.middle)

            Divider()

            HStack(spacing: 8) {
                Text(String(format: NeiroLocalization.string("%lld 音轨 · %lld 字幕 · 已过滤 %lld 项"),
                            Int64(progress.audioCount),
                            Int64(progress.subtitleCount),
                            Int64(progress.filteredCount)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if progress.availableFreeBytes > 0 {
                    Text(String(format: NeiroLocalization.string("剩余 %@"),
                                ByteFormatter.humanReadable(progress.availableFreeBytes)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .neiroCardSurface(cornerRadius: 12)
    }

    // MARK: - 中断、加密与异常受阻

    private func cancelledStageView(_ fileName: String) -> some View {
        centeredFailureView(
            title: "\(NeiroLocalization.string("已中断")) · \(fileName)",
            subtitle: NeiroLocalization.string("已停止解包并清理临时文件"),
            actionTitleKey: "重新选取"
        ) {
            presentFileAndArchivePicker()
        }
    }

    @ViewBuilder
    private func blockedStageView(_ failure: LocalAudioImportFailure) -> some View {
        switch failure {
        case .encrypted(let sourceURL, let displayName, let fromInbox, let wrongPassword):
            encryptedCard(
                sourceURL: sourceURL,
                displayName: displayName,
                fromInbox: fromInbox,
                wrongPassword: wrongPassword
            )

        case .multivolume(let missingName):
            let detail = missingName.isEmpty
                ? NeiroLocalization.string("请补选全部同组分卷后重试")
                : String(format: NeiroLocalization.string("请补选完整分卷（缺少 %@）"), missingName)
            centeredFailureView(
                title: NeiroLocalization.string("缺少分卷文件"),
                subtitle: detail,
                actionTitleKey: "重新选取"
            ) {
                presentFileAndArchivePicker()
            }

        case .corrupt(let displayName):
            let heading = displayName.isEmpty
                ? NeiroLocalization.string("压缩包已损坏")
                : "\(NeiroLocalization.string("压缩包已损坏")) · \(displayName)"
            centeredFailureView(
                title: heading,
                subtitle: NeiroLocalization.string("校验失败，请重新下载"),
                actionTitleKey: "重新选取"
            ) {
                presentFileAndArchivePicker()
            }

        case .insufficientSpace(let req):
            let subtitle = String(format: NeiroLocalization.string("至少需要 %@ 可用空间"), req)
            if let onNavigateToStorage {
                centeredFailureView(
                    title: NeiroLocalization.string("存储空间不足"),
                    subtitle: subtitle,
                    actionTitleKey: "前往清理"
                ) {
                    coordinator.dismissAndCleanup()
                    dismiss()
                    onNavigateToStorage()
                }
            } else {
                centeredFailureView(
                    title: NeiroLocalization.string("存储空间不足"),
                    subtitle: subtitle,
                    actionTitleKey: "重新选取"
                ) {
                    presentFileAndArchivePicker()
                }
            }

        case .noPlayableAudio(let displayName):
            let heading = displayName.isEmpty
                ? NeiroLocalization.string("未找到可播音轨")
                : "\(NeiroLocalization.string("未找到可播音轨")) · \(displayName)"
            centeredFailureView(
                title: heading,
                subtitle: NeiroLocalization.string("支持 WAV、FLAC、MP3、M4A 等格式"),
                actionTitleKey: "重新选取"
            ) {
                presentFileAndArchivePicker()
            }

        case .ioError(let msg):
            centeredFailureView(
                title: NeiroLocalization.string("导入失败"),
                subtitle: msg,
                actionTitleKey: "重新选取"
            ) {
                presentFileAndArchivePicker()
            }
        }
    }

    private func centeredFailureView(title: String,
                                     subtitle: String,
                                     actionTitleKey: String,
                                     action: @escaping () -> Void) -> some View {
        VStack(spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity)

            Text(subtitle)
                .font(.footnote)
                .foregroundStyle(NeiroTheme.textSecondary)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            primaryCompactButton(titleKey: actionTitleKey, action: action)
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 8)
        .padding(.top, 10)
        .padding(.bottom, 4)
    }

    private func encryptedCard(sourceURL: URL,
                               displayName: String,
                               fromInbox: Bool,
                               wrongPassword: Bool) -> some View {
        let submitPassword = {
            guard !archivePassword.isEmpty else { return }
            let pw = archivePassword
            archivePassword = ""
            coordinator.retryEncryptedArchive(sourceURL: sourceURL, fromInbox: fromInbox, passphrase: pw)
        }

        return VStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 9) {
                Text("\(NeiroLocalization.string("需要解压密码")) · \(displayName)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(NeiroLocalization.string(wrongPassword ? "密码错误，请重新输入" : "输入密码后继续解包"))
                    .font(.caption)
                    .foregroundStyle(wrongPassword ? NeiroTheme.dangerText : NeiroTheme.textSecondary)
                    .lineLimit(2)

                HStack(spacing: 8) {
                    SecureField("输入解压密码", text: $archivePassword)
                        .tint(NeiroTheme.accentCrimson)
                        .font(.subheadline)
                        .submitLabel(.go)
                        .onSubmit(submitPassword)
                        .padding(.horizontal, 10)
                        .frame(height: 34)
                        .background(NeiroTheme.background,
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.6)
                        }

                    slimActionButton(
                        titleKey: "解包",
                        isDisabled: archivePassword.isEmpty,
                        action: submitPassword
                    )
                }
                .padding(.top, 1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .neiroCardSurface(cornerRadius: 12)

            Button("重新选取文件") {
                archivePassword = ""
                presentFileAndArchivePicker()
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(NeiroTheme.textSecondary)
            .buttonStyle(.plain)
            .padding(.top, 2)
        }
    }

    // MARK: - 匹配确认

    private func confirmingStageView(_ candidates: [LocalImportCandidate]) -> some View {
        VStack(spacing: 10) {
            if !coordinator.skippedItemSummaries.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(format: NeiroLocalization.string("已跳过 %lld 项异常文件"),
                                Int64(coordinator.skippedItemSummaries.count)))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                    ForEach(Array(coordinator.skippedItemSummaries.prefix(3).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption2)
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .neiroCardSurface(cornerRadius: 10)
            }

            ForEach(candidates) { item in
                confirmCandidateCard(item, totalCount: candidates.count)
            }

            Button("重新选取文件") {
                presentFileAndArchivePicker()
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(NeiroTheme.accentText)
            .buttonStyle(.plain)
            .disabled(coordinator.isCommitting)
            .padding(.top, 4)
        }
    }

    private func confirmCandidateCard(_ item: LocalImportCandidate, totalCount: Int) -> some View {
        let meta = item.matchedMetadata
        let displayTitle = meta?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleText = (displayTitle?.isEmpty == false ? displayTitle! : item.fallbackTitle)
        let rjText = meta?.rjCode ?? LocalWorkMetadataResolver.extractRJCode(from: item.rjInput)
        let tags = meta?.tagNames ?? []
        let sourceLabel = meta != nil ? "DLsite" : NeiroLocalization.string("本地作品")
        let trackSummary = String(
            format: NeiroLocalization.string("%lld 轨 · %lld 字幕"),
            Int64(item.scanSummary.audioTrackCount),
            Int64(item.scanSummary.subtitleCount)
        )
        let sizeSummary = item.scanSummary.totalBytes > 0
            ? " · \(ByteFormatter.humanReadable(item.scanSummary.totalBytes))"
            : ""
        let triggerLookup = {
            guard !item.isQuerying, !APIClient.isPureOfflineMode else { return }
            Task { await coordinator.rematchCandidate(id: item.id) }
        }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 11) {
                candidateCover(item: item)
                    .frame(width: 82, height: 62)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    Text(titleText)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(2)
                        .truncationMode(.tail)

                    if let circle = meta?.circleName, !circle.isEmpty {
                        HStack(spacing: 0) {
                            Text(circle)
                                .foregroundStyle(NeiroTheme.infoText)
                            if let firstVA = meta?.voiceActors.first {
                                Text(" ｜ ")
                                    .foregroundStyle(NeiroTheme.textTertiary)
                                Text(firstVA)
                                    .foregroundStyle(NeiroTheme.accentText)
                            }
                        }
                        .font(.caption)
                        .lineLimit(1)
                    } else {
                        Text(rjText ?? NeiroLocalization.string("本地作品"))
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .lineLimit(1)
                    }

                    Text("\(sourceLabel) · \(trackSummary)\(sizeSummary)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            if !tags.isEmpty {
                let visibleTags = Array(tags.prefix(5))
                let overflow = max(0, tags.count - visibleTags.count)
                FlowLayout(spacing: 5) {
                    ForEach(visibleTags, id: \.self) { tag in
                        Text(tag)
                            .font(.system(size: 11))
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                NeiroTheme.controlFill,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                    }
                    if overflow > 0 {
                        Text("+\(overflow)")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                NeiroTheme.controlFill,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                    }
                }
            }

            Divider()

            HStack(spacing: 8) {
                TextField("输入 RJ / VJ / BJ 编号", text: bindingForRJInput(id: item.id))
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit(triggerLookup)
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .background(NeiroTheme.background,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(NeiroTheme.hairline, lineWidth: 0.6)
                    }

                slimActionButton(
                    titleKey: meta != nil ? "重查" : "查询",
                    isLoading: item.isQuerying,
                    isDisabled: item.isQuerying
                        || APIClient.isPureOfflineMode
                        || LocalWorkMetadataResolver.extractRJCode(from: item.rjInput) == nil,
                    action: triggerLookup
                )
            }

            let showSkipAction = totalCount > 1 || item.duplicateKind != .none
            if item.queryFailedNotFound || item.willMergeIntoExisting || item.duplicateKind == .sameContent || item.scanSummary.skippedUnsupportedAudioCount > 0 || showSkipAction {
                HStack(alignment: .center, spacing: 8) {
                    Group {
                        if item.queryFailedNotFound {
                            Text("未找到对应 DLsite 作品信息")
                                .foregroundStyle(NeiroTheme.dangerText)
                        } else if item.willMergeIntoExisting {
                            Text("将合并至已有的同番号本地作品目录")
                                .foregroundStyle(NeiroTheme.textSecondary)
                        } else if item.duplicateKind == .sameContent {
                            Text("本地库已存在相同作品")
                                .foregroundStyle(NeiroTheme.accentText)
                        } else if item.scanSummary.skippedUnsupportedAudioCount > 0 {
                            Text(String(format: NeiroLocalization.string("已跳过 %lld 个系统不支持的音频格式"),
                                        Int64(item.scanSummary.skippedUnsupportedAudioCount)))
                                .foregroundStyle(NeiroTheme.textSecondary)
                        } else {
                            EmptyView()
                        }
                    }
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)

                    Spacer(minLength: 4)

                    if showSkipAction {
                        Button("跳过此项") {
                            coordinator.removeCandidate(id: item.id)
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .buttonStyle(.plain)
                        .disabled(coordinator.isCommitting)
                    }
                }
            }
        }
        .padding(13)
        .neiroCardSurface(cornerRadius: 12)
    }

    // MARK: - 通用紧凑按钮与封面

    private func primaryCompactButton(titleKey: String,
                                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(LocalizedStringKey(titleKey))
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .padding(.horizontal, 24)
                .frame(height: 40)
                .background(
                    NeiroTheme.accentCrimson,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func slimActionButton(titleKey: String,
                                  isLoading: Bool = false,
                                  isDisabled: Bool,
                                  action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if isLoading {
                    ProgressView()
                        .tint(.white)
                        .controlSize(.small)
                } else {
                    Text(LocalizedStringKey(titleKey))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background(
                NeiroTheme.accentCrimson,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isDisabled ? 0.45 : 1)
        .disabled(isDisabled)
    }

    private func presentFileAndArchivePicker() {
        LocalAudioDocumentPickerPresenter.shared.presentFilesAndArchives(
            onPick: { urls in
                coordinator.importURLs(urls, fromInbox: false, ownsTemporaryCopies: true)
            },
            onCancel: {}
        )
    }

    @ViewBuilder
    private func candidateCover(item: LocalImportCandidate) -> some View {
        if let data = item.matchedMetadata?.downloadedCoverData,
           let uiImage = UIImage(data: data) {
            Image(uiImage: uiImage)
                .resizable()
                .scaledToFill()
        } else if let rel = item.scanSummary.bestLocalCoverRelativePath {
            let trimmedRel = rel.hasPrefix("/") ? String(rel.dropFirst()) : rel
            let url = item.stagedWorkDirectoryURL.appendingPathComponent(trimmedRel, isDirectory: false)
            RemoteImage(url: url, contentMode: .fill)
        } else if let logo = ExternalFallbackArtwork.image(for: nil) {
            Image(uiImage: logo)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
        } else {
            ZStack {
                NeiroTheme.controlFill
                Image(systemName: "music.note.house")
                    .font(.title3)
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
        }
    }

    private func bindingForRJInput(id: UUID) -> Binding<String> {
        Binding(
            get: {
                guard case .confirming(let list) = coordinator.stage,
                      let item = list.first(where: { $0.id == id }) else { return "" }
                return item.rjInput
            },
            set: { newValue in
                guard case .confirming(var list) = coordinator.stage,
                      let idx = list.firstIndex(where: { $0.id == id }) else { return }
                list[idx].rjInput = newValue
                list[idx].queryFailedNotFound = false
                let newExtracted = LocalWorkMetadataResolver.extractRJCode(from: newValue)
                let matchedCode = list[idx].matchedMetadata?.rjCode
                if matchedCode?.uppercased() != newExtracted?.uppercased() {
                    list[idx].matchedMetadata = nil
                    if let code = newExtracted,
                       LocalAudioLibraryStore.shared.existingRecord(forRJCode: code) != nil {
                        list[idx].willMergeIntoExisting = true
                        list[idx].duplicateKind = .sameRJ
                    } else {
                        list[idx].willMergeIntoExisting = false
                        if newExtracted == nil,
                           LocalAudioLibraryStore.shared.existingDuplicateRecord(
                            fallbackTitle: list[idx].fallbackTitle,
                            audioTrackCount: list[idx].scanSummary.audioTrackCount,
                            totalBytes: list[idx].scanSummary.totalBytes
                           ) != nil {
                            list[idx].duplicateKind = .sameContent
                        } else {
                            list[idx].duplicateKind = .none
                        }
                    }
                }
                coordinator.stage = .confirming(list)
            }
        )
    }
}
