import SwiftUI

struct SubtitleLibraryView: View {
    var pickerOptions = SubtitleArchivePicker.Options()
    @Environment(SubtitleLibraryStore.self) private var library
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(\.asmrAPI) private var api
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showImporter = false
    @State private var showDiagnosticsFromCompletion = false
    @State private var errorMessage: String?
    @State private var repairNotice: String?
    @State private var showStorageRepairConfirmation = false
    @State private var packageToRemove: SubtitleImportPackage?
    @State private var showRemoveConfirmation = false
    @State private var openSwipeID: String?
    @State private var displayedImportNoticeID: String?
    private var importOperation: SubtitleImportCoordinator { library.importCoordinator }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                importCard
                if let message = errorMessage ?? importOperation.errorMessage ?? library.error {
                    SubtitleImportDiagnosticRow(
                        diagnostic: .init(path: NeiroLocalization.string("导入错误"), message: message),
                        tint: NeiroTheme.dangerText)
                }
                if let repairNotice {
                    SubtitleImportDiagnosticRow(
                        diagnostic: .init(path: NeiroLocalization.string("字幕库已修复"), message: repairNotice),
                        tint: NeiroTheme.successText)
                }
                if library.isStorageUnavailable {
                    storageRepairCard
                }
                ForEach(library.storageRecoveryWarnings.indices, id: \.self) { index in
                    SubtitleImportDiagnosticRow(
                        diagnostic: .init(path: NeiroLocalization.string("导入暂存"),
                                          message: library.storageRecoveryWarnings[index]),
                        tint: NeiroTheme.warningText)
                }
                if let lookupMessage = importOperation.statusMessage {
                    SubtitleLookupExplanation(message: lookupMessage)
                }
                if let report = library.lastImportReport { importReport(report) }
                if library.snapshot.packages.isEmpty && !library.isLoading {
                    Text("导入后自动识别作品并匹配字幕")
                        .font(.subheadline).foregroundStyle(NeiroTheme.textSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                }
                if !library.snapshot.assets.isEmpty {
                    NavigationLink {
                        SubtitleWorksView()
                    } label: {
                        HStack(spacing: 12) {
                            SubtitleListIcon(role: .manage)
                            Text("管理字幕文件").font(.subheadline.weight(.semibold))
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption)
                                .foregroundStyle(NeiroTheme.textTertiary)
                        }
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .padding(.horizontal, 14).padding(.vertical, 12)
                        .neiroCardSurface(cornerRadius: 14)
                    }.buttonStyle(.plain)
                        .accessibilityIdentifier("subtitles.manage-files")
                }
                ForEach(library.snapshot.packages.sorted { $0.importedAt > $1.importedAt }) { package in
                    SubtitleSwipeDeleteRow(id: package.id, openID: $openSwipeID, enabled: !library.isLoading,
                                           accessibilityLabel: String(format: NeiroLocalization.string("移除字幕包 %@"),
                                                                      package.fileName), onDelete: {
                        packageToRemove = package
                        showRemoveConfirmation = true
                    }) { packageCard(package) }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, TransparentHeaderStyle.secondary.slotHeight)
            .miniPlayerContentPadding()
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(NeiroTheme.background)
        .transparentHeader(.secondary, NeiroLocalization.string("本地字幕")) { dismiss() }
        .sheet(isPresented: $showImporter) {
            SubtitleArchivePicker(onPick: { url in
                showImporter = false
                importArchive(url)
            }, onCancel: { showImporter = false }, options: pickerOptions)
        }
        .task(id: library.pendingImportNoticeID) {
            guard let noticeID = library.pendingImportNoticeID,
                  let report = library.lastImportReport else { return }
            displayedImportNoticeID = noticeID
            floatingPanel.present(SubtitleImportCompletionPanel(
                report: report,
                onDismiss: {
                    floatingPanel.dismiss()
                    library.dismissImportNotice(id: noticeID)
                },
                onViewDiagnostics: {
                    showDiagnosticsFromCompletion = true
                }
            ), dismissOnOutsideTap: true)
        }
        .navigationDestination(isPresented: $showDiagnosticsFromCompletion) {
            if let report = library.lastImportReport {
                SubtitleImportDiagnosticsView(diagnostics: report.diagnostics)
            }
        }
        .onDisappear {
            if let noticeID = displayedImportNoticeID {
                library.dismissImportNotice(id: noticeID)
            }
            displayedImportNoticeID = nil
        }
        .floatingConfirmation(NeiroLocalization.string("移除字幕包"), isPresented: $showRemoveConfirmation,
                              message: "移除这个导入批次及其关联；其他字幕包仍在使用的内容会保留。",
                              confirmTitle: "移除") {
            guard let package = packageToRemove else { return }
            do {
                try library.removePackage(id: package.id)
                errorMessage = nil
            } catch {
                errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
            }
            packageToRemove = nil
        }
        .floatingConfirmation("修复字幕库", isPresented: $showStorageRepairConfirmation,
                              message: "损坏的索引文件会改名保留在 Index 目录（library.json.unreadable-<时间>），不会被删除；Assets 与导入暂存也不受影响。已导入的字幕可能需要重新导入压缩包。",
                              confirmTitle: "修复") {
            do {
                let preserved = try library.discardUnreadableLibrary()
                errorMessage = nil
                // 修复结果经 `String` 通道渲染（诊断行），插值后的整句不是语言表的键。
                repairNotice = preserved.map {
                    String(format: NeiroLocalization.string("已重新开始记录字幕库，原索引保留为 %@。请重新导入字幕压缩包。"),
                           $0.lastPathComponent)
                } ?? NeiroLocalization.string("已重新开始记录字幕库。请重新导入字幕压缩包。")
            } catch {
                errorMessage = NetworkErrorText.message(for: error, fallback: "本地文件操作失败，请重试")
            }
        }
    }

    private var importCard: some View {
        VStack(spacing: 12) {
            HStack {
                SubtitleListIcon(role: .library)
                Text("\(library.browseProjection.folders.count) 个作品")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                Text(ByteCountFormatter.string(
                    fromByteCount: library.assetByteCount,
                    countStyle: .file))
                    .font(.caption).foregroundStyle(NeiroTheme.textSecondary)
            }
            if importOperation.isRunning || library.isLoading {
                HStack(spacing: 12) {
                    ProgressView()
                    Text((importOperation.progress ?? "正在导入…").neiroLocalized).font(.callout.weight(.medium))
                        .monospacedDigit()
                        .lineLimit(2).truncationMode(.middle)
                    Spacer()
                    Button("取消") {
                        importOperation.cancel()
                    }.buttonStyle(NeiroTextActionStyle())
                }
            } else {
                VStack(spacing: 4) {
                    Button { showImporter = true } label: {
                        HStack(spacing: 6) {
                            SubtitleListIcon(role: .importArchive, tint: .white)
                            Text("导入字幕包")
                        }
                    }
                    .buttonStyle(SubtitleCompactActionStyle(font: .system(size: 16, weight: .semibold)))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .accessibilityIdentifier("subtitles.import")
                    .disabled(library.isRemoving)
                    if let api, importOperation.hasPendingWorks {
                        Button("继续匹配作品") { importOperation.resumeLookup(api: api) }
                            .buttonStyle(NeiroTextActionStyle())
                            .disabled(library.isRemoving)
                            .accessibilityIdentifier("subtitles.lookup.resume")
                    }
                    if let api, library.browseProjection.lookupMissedGroupCount > 0 {
                        Button("重试未匹配作品") {
                            Task {
                                do {
                                    try await library.resetLookupMisses()
                                    importOperation.resumeLookup(api: api)
                                } catch {
                                    errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
                                }
                            }
                        }
                        .buttonStyle(NeiroTextActionStyle())
                        .disabled(library.isRemoving)
                        .accessibilityIdentifier("subtitles.lookup.retry-missed")
                    }
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .neiroCardSurface(cornerRadius: 14)
    }

    @ViewBuilder
    private func importReport(_ report: SubtitleImportReport) -> some View {
        Button {
            floatingPanel.present(SubtitleImportCompletionPanel(
                report: report,
                onDismiss: { floatingPanel.dismiss() },
                onViewDiagnostics: { showDiagnosticsFromCompletion = true }
            ), dismissOnOutsideTap: true)
        } label: {
            VStack(spacing: 3) {
                Text(report.wasAlreadyImported && report.addedEntries == 0 ? NeiroLocalization.string("这个字幕包已导入") : NeiroLocalization.string("导入完成"))
                    .font(.subheadline.weight(.semibold)).foregroundStyle(NeiroTheme.textPrimary)
                Text(String(format: NeiroLocalization.string("新增 %lld 份资产 · 复用 %lld 份"), report.addedAssets, report.reusedAssets))
                    .font(.caption).foregroundStyle(NeiroTheme.textSecondary)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .neiroCardSurface(cornerRadius: 14)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("subtitles.import.success")
        .accessibilityHint("查看导入结果")
        .transition(.opacity)

        if !report.diagnostics.isEmpty {
            NavigationLink {
                SubtitleImportDiagnosticsView(diagnostics: report.diagnostics)
            } label: {
                HStack(spacing: 12) {
                    SubtitleListIcon(role: .file)
                    Text(String(format: NeiroLocalization.string("包含 %lld 条处理说明"), report.diagnostics.count))
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption)
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
                .foregroundStyle(NeiroTheme.textPrimary)
                .padding(.horizontal, 14).padding(.vertical, 12)
                .neiroCardSurface(cornerRadius: 14)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("subtitles.import.diagnostics")
        }
    }

    private func packageCard(_ package: SubtitleImportPackage) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(package.fileName).font(.subheadline.weight(.semibold))
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(package.importedAt, style: .date)
                    .font(.caption2).foregroundStyle(NeiroTheme.textSecondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            let packageFolders = library.browseProjection.folders(inPackage: package.id)
            let previewFolders = packageFolders.prefix(3)
            ForEach(previewFolders) { folder in
                NavigationLink {
                    SubtitleFilesView(groupIDs: folder.groupIDs)
                } label: {
                    HStack(spacing: 12) {
                        SubtitleListIcon(role: .work)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(folder.title)
                                .font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.tail)
                            Text([folder.sourceID, folder.localizedAssociationSummary].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(NeiroTheme.textSecondary).lineLimit(1)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption)
                            .foregroundStyle(NeiroTheme.textTertiary)
                    }.padding(.vertical, 6)
                }.buttonStyle(.plain)
            }
            if packageFolders.count > previewFolders.count {
                Text("共 \(packageFolders.count) 个作品，完整列表见管理字幕文件")
                    .font(.caption).foregroundStyle(NeiroTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .foregroundStyle(NeiroTheme.textPrimary)
        .padding(14).neiroCardSurface(cornerRadius: 14)
    }

    /// 索引不可读时的修复引导卡片视图。
    private var storageRepairCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                SubtitleListIcon(role: .library, tint: NeiroTheme.warningText)
                Text("字幕索引无法读取")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(NeiroTheme.textPrimary)
            }
            Text("损坏的 Index/library.json 会被改名保留在 Index 目录，不会被删除，可随时手动取回；Assets 与导入暂存也不受影响。已导入的字幕需要重新导入压缩包才能再次使用。")
                .font(.caption).foregroundStyle(NeiroTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("修复字幕库") { showStorageRepairConfirmation = true }
                .buttonStyle(NeiroTextActionStyle())
                .accessibilityIdentifier("subtitles.storage.repair")
                .accessibilityHint("把无法读取的索引改名保留后重新开始记录字幕库")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14).neiroCardSurface(cornerRadius: 14)
    }

    private func importArchive(_ url: URL) {
        errorMessage = nil
        repairNotice = nil
        let operation = importOperation.startImport(url: url, api: api)
        discardOwnedPickerCopy(url, after: operation)
    }

    /// 在导入任务完成后异步清理文档选择器生成的临时副本。
    private func discardOwnedPickerCopy(_ url: URL, after operation: Task<Void, Never>?) {
        guard pickerOptions.deliversOwnedTemporaryCopy else { return }
        guard let operation else {
            // 协调器拒绝了这个导入（已有导入或删除在跑），没有任何代码读过这个 URL。
            SubtitleArchivePickerTemporaryCopy.discard(url)
            return
        }
        Task { @MainActor in
            await operation.value
            SubtitleArchivePickerTemporaryCopy.discard(url)
        }
    }
}

struct SubtitleImportCompletionPanel: View {
    let report: SubtitleImportReport
    let onDismiss: () -> Void
    let onViewDiagnostics: (() -> Void)?

    var body: some View {
        CompactFormPanel(title: NeiroLocalization.string("导入完成"), onClose: onDismiss) {
            VStack(spacing: 14) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 38))
                    .foregroundStyle(NeiroTheme.successText)

                VStack(spacing: 4) {
                    let summaryKey = report.reviewAssets == 0
                        ? "已导入 %lld 部作品字幕，可直接使用。"
                        : "已导入 %lld 部作品字幕，其中 %lld 份需要检查。"
                    let summary = report.reviewAssets == 0
                        ? String(format: NeiroLocalization.string(summaryKey), report.workGroups)
                        : String(format: NeiroLocalization.string(summaryKey), report.workGroups, report.reviewAssets)
                    Text(summary)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .multilineTextAlignment(.center)

                    Text(String(format: NeiroLocalization.string("新增 %lld 份资产 · 复用 %lld 份"), report.addedAssets, report.reusedAssets))
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textSecondary)
                }

                if !report.diagnostics.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.warningText)
                        Text(String(format: NeiroLocalization.string("包含 %lld 条处理说明"), report.diagnostics.count))
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.warningText)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                Text(NeiroLocalization.string("作品封面与标题正在后台静默更新。"))
                    .font(.caption2)
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .multilineTextAlignment(.center)

                HStack(spacing: 12) {
                    if let onViewDiagnostics, !report.diagnostics.isEmpty {
                        Button {
                            onDismiss()
                            onViewDiagnostics()
                        } label: {
                            Text(NeiroLocalization.string("处理说明"))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(CompactSecondaryActionStyle())
                        .frame(maxWidth: .infinity)
                    }

                    Button(action: onDismiss) {
                        Text(NeiroLocalization.string("好"))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(CompactPrimaryActionStyle())
                    .frame(maxWidth: .infinity)
                }
                .padding(.top, 4)
            }
        }
    }
}
