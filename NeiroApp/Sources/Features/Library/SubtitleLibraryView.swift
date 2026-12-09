import SwiftUI

struct SubtitleLibraryView: View {
    var pickerOptions = SubtitleArchivePicker.Options()
    @Environment(SubtitleLibraryStore.self) private var library
    @Environment(\.asmrAPI) private var api
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var activeSheet: ActiveSheet?
    @State private var openedGroups: Set<String>?
    @State private var searchQuery = ""
    @State private var associationFilter: SubtitleWorkAssociationFilter = .all
    @State private var selectedPackageID: String?
    @State private var batchesExpanded = false
    @State private var page = 1
    @State private var pageSize = 20

    @State private var isManaging = false
    @State private var selection = SubtitleWorkSelection()
    @State private var pendingRemoval: RemovalRequest?
    @State private var showRemoveConfirmation = false
    @State private var showStorageRepairConfirmation = false
    @State private var openSwipeID: String?
    @State private var errorMessage: String?
    @State private var repairNotice: String?
    @State private var queryCache = BrowseQueryCache()

    private enum ActiveSheet: Identifiable {
        case importer
        case associate(groupIDs: Set<String>, query: String?)
        case diagnostics([SubtitleImportDiagnostic])

        var id: String {
            switch self {
            case .importer: return "importer"
            case .associate(let groupIDs, _): return "associate:" + groupIDs.sorted().joined(separator: ",")
            case .diagnostics(let items): return "diagnostics:\(items.count)"
            }
        }
    }

    private enum RemovalRequest {
        case package(SubtitleImportPackage)
        case works(SubtitleWorkRemovalScope)
    }

    private var importOperation: SubtitleImportCoordinator { library.importCoordinator }
    private var isBusy: Bool {
        importOperation.isRunning || library.isLoading || library.isRemoving || library.isHydrating
    }

    var body: some View {
        let projection = library.browseProjection
        let counts = projection.scopeCounts(packageID: selectedPackageID)
        let results = queryCache.folders(in: projection,
                                         revision: library.revision,
                                         query: searchQuery,
                                         association: associationFilter,
                                         packageID: selectedPackageID)
        let pagination = SubtitleWorkPage(itemCount: results.count, page: page, pageSize: pageSize)
        let visible = Array(results[pagination.range])

        PagedScrollView(page: "\(pagination.number):\(pageSize):\(associationFilter.rawValue):\(selectedPackageID ?? "")") {
            LazyVStack(alignment: .leading, spacing: 12) {
                searchBar
                overviewCard(projection: projection)
                if batchesExpanded && !importOperation.isRunning && !library.snapshot.packages.isEmpty {
                    batchesSection(projection: projection)
                }
                statusStrip(projection: projection)
                if library.isStorageUnavailable {
                    storageRepairCard
                }
                filterSegmentedBar(allCount: counts.all,
                                   pendingCount: counts.pending,
                                   associatedCount: counts.associated)
                if isManaging {
                    managementBar(visible: visible, results: results, all: projection.folders)
                }
                if results.isEmpty && !importOperation.isRunning {
                    if library.isHydrating {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("准备中")
                                .font(.caption)
                                .foregroundStyle(NeiroTheme.textSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 24)
                    } else {
                        InlineEmptyState(title: emptyStateTitle, systemImage: "tray")
                    }
                } else {
                    ForEach(visible) { folder in
                        workRow(folder)
                    }
                    if !results.isEmpty {
                        NumericPaginationBar(page: $page,
                                             totalPages: pagination.totalPages,
                                             pageSize: $pageSize,
                                             totalCount: results.count)
                            .accessibilityIdentifier("subtitles.works.pagination")
                    }
                }
            }
            .foregroundStyle(NeiroTheme.textPrimary)
            .padding(.horizontal, 20)
            .padding(.top, TransparentHeaderStyle.secondary.slotHeight)
            .miniPlayerContentPadding()
        }
        .background(NeiroTheme.background)
        .transparentHeader(.secondary, NeiroLocalization.string("本地字幕"), onBack: { dismiss() }) {
            TransparentHeaderManageButton(isManaging: isManaging) {
                openSwipeID = nil
                isManaging.toggle()
                if !isManaging { selection.clear() }
            }
            .disabled(projection.folders.isEmpty || isBusy)
            .accessibilityIdentifier("subtitles.works.manage")
        }
        .navigationDestination(item: $openedGroups) { groupIDs in
            SubtitleFilesView(groupIDs: groupIDs)
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .importer:
                SubtitleArchivePicker(onPick: { url in
                    activeSheet = nil
                    importArchive(url)
                }, onCancel: {
                    activeSheet = nil
                }, options: pickerOptions)
                .tint(.blue)
            case .associate(let groupIDs, let query):
                SubtitleWorkGroupView(groupIDs: groupIDs, initialQuery: query)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .neiroSheetSurface()
            case .diagnostics(let diagnostics):
                SubtitleImportDiagnosticsView(diagnostics: diagnostics, onOpenWorkByRJ: { rj in
                    if let folder = library.browseProjection.folders.first(where: { $0.sourceID == rj }) {
                        activeSheet = nil
                        openedGroups = folder.groupIDs
                    }
                }, onAssociateRJ: { rj in
                    if let folder = library.browseProjection.folders.first(where: { $0.sourceID == rj }) {
                        activeSheet = .associate(groupIDs: folder.groupIDs, query: folder.sourceID)
                    }
                })
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .neiroSheetSurface()
            }
        }
        .onChange(of: library.pendingImportNoticeID, initial: true) { _, noticeID in
            if let noticeID {
                library.dismissImportNotice(id: noticeID)
            }
        }
        .onChange(of: library.revision) { _, _ in
            reconcileState()
        }
        .floatingConfirmation(removalConfirmationTitle, isPresented: $showRemoveConfirmation,
                              message: removalConfirmationMessage,
                              confirmTitle: "删除") {
            confirmRemoval()
        }
        .floatingConfirmation("修复字幕库", isPresented: $showStorageRepairConfirmation,
                              message: "损坏的索引文件会改名保留在 Index 目录（library.json.unreadable-<时间>），不会被删除；Assets 与导入暂存也不受影响。已导入的字幕可能需要重新导入压缩包。",
                              confirmTitle: "修复") {
            do {
                let preserved = try library.discardUnreadableLibrary()
                errorMessage = nil
                repairNotice = preserved.map {
                    String(format: NeiroLocalization.string("已重新开始记录字幕库，原索引保留为 %@。请重新导入字幕压缩包。"),
                           $0.lastPathComponent)
                } ?? NeiroLocalization.string("已重新开始记录字幕库。请重新导入字幕压缩包。")
            } catch {
                errorMessage = NetworkErrorText.message(for: error, fallback: "本地文件操作失败，请重试")
            }
        }
    }

    // MARK: - 顶部原生位置搜索栏

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14))
                .foregroundStyle(NeiroTheme.textTertiary)
                .accessibilityHidden(true)
            TextField(NeiroLocalization.string("搜索 RJ 或作品标题"), text: $searchQuery)
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onChange(of: searchQuery) { _, _ in
                    page = 1
                    openSwipeID = nil
                }
                .accessibilityIdentifier("subtitles.works.query")
            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                    page = 1
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除")
                .accessibilityIdentifier("subtitles.works.clear-search")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(NeiroTheme.controlFill,
                    in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
        }
    }

    // MARK: - 概览、流式进度与原地批次入口

    private func overviewCard(projection: SubtitleLibraryBrowseProjection) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                SubtitleListIcon(role: .library)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(projection.folders.count) 部作品")
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .accessibilityIdentifier("subtitles.works.count")
                    Text("\(library.snapshot.assets.count) 份 · 已解压 \(ByteCountFormatter.string(fromByteCount: library.assetByteCount, countStyle: .file))")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(NeiroTheme.textSecondary)
                }
                Spacer(minLength: 8)
                if importOperation.isRunning {
                    Button("停止") {
                        importOperation.cancel()
                    }
                    .buttonStyle(SubtitleSecondaryActionStyle())
                    .accessibilityIdentifier("subtitles.import.stop")
                } else {
                    Button("导入") {
                        activeSheet = .importer
                    }
                    .buttonStyle(SubtitleCompactActionStyle())
                    .disabled(library.isRemoving)
                    .accessibilityIdentifier("subtitles.import")
                }
            }

            if importOperation.isRunning {
                Divider()
                streamingProgressSection(workCount: projection.folders.count)
            } else if !library.snapshot.packages.isEmpty {
                Divider()
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                        batchesExpanded.toggle()
                        openSwipeID = nil
                    }
                } label: {
                    HStack(spacing: 8) {
                        if let pkgTitle = selectedBatchTitle {
                            HStack(spacing: 0) {
                                Text("批次：")
                                    .foregroundStyle(NeiroTheme.textSecondary)
                                Text(pkgTitle)
                                    .fontWeight(.semibold)
                                    .foregroundStyle(NeiroTheme.textPrimary)
                            }
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        } else {
                            Text(String(format: NeiroLocalization.string("导入批次 · %lld 个"),
                                        library.snapshot.packages.count))
                                .font(.caption.weight(.medium))
                                .monospacedDigit()
                                .foregroundStyle(NeiroTheme.textSecondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: batchesExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textTertiary)
                    }
                    .frame(minHeight: 26)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("subtitles.batches.toggle")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .neiroCardSurface(cornerRadius: 14)
    }

    private var selectedBatchTitle: String? {
        guard let selectedPackageID else { return nil }
        return library.snapshot.packages.first(where: { $0.id == selectedPackageID })?.fileName
    }

    private func streamingProgressSection(workCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(NeiroTheme.accentText)
                    .frame(width: 6, height: 6)
                Text(phaseDisplayTitle)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer(minLength: 8)
                if let fraction = importOperation.progressFraction {
                    Text("\(Int((fraction * 100).rounded()))%")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(NeiroTheme.textSecondary)
                }
            }
            if let fraction = importOperation.progressFraction {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(NeiroTheme.controlFill)
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(NeiroTheme.accentCrimson)
                            .frame(width: max(4, proxy.size.width * fraction))
                    }
                }
                .frame(height: 4)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(NeiroTheme.accentCrimson)
            }
            HStack {
                Text(importOperation.progress ?? "")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text("已入库 \(workCount) 部")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(NeiroTheme.textSecondary)
            }
        }
    }

    private var phaseDisplayTitle: LocalizedStringKey {
        switch importOperation.phase {
        case .extracting: return "提取字幕"
        case .processing: return "入库中"
        case .matching: return "匹配作品"
        case nil: return "准备中"
        }
    }

    // MARK: - 原地展开的独立批次卡片（仅保留主题色描边高亮，单行不折行）

    private func batchesSection(projection: SubtitleLibraryBrowseProjection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(library.snapshot.packages.sorted { $0.importedAt > $1.importedAt }) { package in
                let packageWorks = projection.scopeCounts(packageID: package.id).all
                let isSelected = selectedPackageID == package.id
                SubtitleSwipeDeleteRow(
                    id: package.id,
                    openID: $openSwipeID,
                    enabled: !isBusy && !isManaging,
                    accessibilityLabel: String(format: NeiroLocalization.string("移除字幕包 %@"), package.fileName),
                    onDelete: {
                        pendingRemoval = .package(package)
                        showRemoveConfirmation = true
                    }
                ) {
                    HStack(spacing: 10) {
                        Button {
                            selectedPackageID = isSelected ? nil : package.id
                            page = 1
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(package.fileName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(NeiroTheme.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(verbatim: "\(String(format: NeiroLocalization.string("%lld 部"), packageWorks)) · \(String(format: NeiroLocalization.string("原包 %@"), ByteCountFormatter.string(fromByteCount: package.byteCount, countStyle: .file))) · \(package.importedAt.formatted(.dateTime.month(.abbreviated).day()))")
                                    .font(.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(NeiroTheme.textSecondary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if !package.diagnostics.isEmpty {
                            Button {
                                activeSheet = .diagnostics(package.diagnostics)
                            } label: {
                                Text(String(format: NeiroLocalization.string("%lld 说明"), package.diagnostics.count))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(NeiroTheme.textSecondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .neiroCardSurface(cornerRadius: 14)
                    .overlay {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(NeiroTheme.accentCrimson, lineWidth: 1.5)
                        }
                    }
                }
            }
        }
        .padding(.leading, 8)
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(NeiroTheme.hairline)
                .frame(width: 2)
        }
    }

    // MARK: - 独立无框左竖线状态条（冷启动持久入口 / 限流暂停 / 报错 / 说明）

    @ViewBuilder
    private func statusStrip(projection: SubtitleLibraryBrowseProjection) -> some View {
        if !importOperation.isRunning {
            if let message = errorMessage ?? importOperation.errorMessage ?? library.error {
                let diagnostics = library.lastImportReport?.diagnostics
                compactStrip(barColor: NeiroTheme.dangerText,
                             prefix: "",
                             highlight: message.neiroLocalized,
                             highlightColor: NeiroTheme.dangerText) {
                    if let diagnostics, !diagnostics.isEmpty {
                        Button("查看") {
                            activeSheet = .diagnostics(diagnostics)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(NeiroTheme.dangerText)
                        .buttonStyle(.plain)
                    }
                }
            } else if importOperation.isRateLimitedPaused, let api, projection.pendingLookupGroupCount > 0 {
                compactStrip(barColor: NeiroTheme.warningText,
                             prefix: "",
                             highlight: String(format: NeiroLocalization.string("限流暂停 · 剩 %lld 部"),
                                               projection.pendingLookupGroupCount),
                             highlightColor: NeiroTheme.warningText) {
                    resumeLookupButton(api: api)
                }
            } else if importOperation.isCancelledPaused, let api, projection.pendingLookupGroupCount > 0 {
                compactStrip(barColor: NeiroTheme.warningText,
                             prefix: "",
                             highlight: String(format: NeiroLocalization.string("已暂停 · 剩 %lld 部"),
                                               projection.pendingLookupGroupCount),
                             highlightColor: NeiroTheme.warningText) {
                    resumeLookupButton(api: api)
                }
            } else if let lookupMessage = importOperation.statusMessage {
                compactStrip(barColor: NeiroTheme.warningText,
                             prefix: "",
                             highlight: lookupMessage.neiroLocalized,
                             highlightColor: NeiroTheme.warningText) {
                    if let api, projection.pendingLookupGroupCount > 0 {
                        resumeLookupButton(api: api)
                    }
                }
            } else if let repairNotice {
                compactStrip(barColor: NeiroTheme.successText,
                             prefix: "",
                             highlight: repairNotice.neiroLocalized,
                             highlightColor: NeiroTheme.successText) {
                    EmptyView()
                }
            } else if let api, projection.pendingLookupGroupCount > 0 {
                // 不依赖内存态 lastImportReport：冷启动重开只要仍有未识别标题组，常驻显示续配入口。
                compactStrip(barColor: NeiroTheme.textTertiary,
                             prefix: "",
                             highlight: String(format: NeiroLocalization.string("%lld 部待补全标题"),
                                               projection.pendingLookupGroupCount),
                             highlightColor: NeiroTheme.textPrimary) {
                    resumeLookupButton(api: api)
                }
            } else if let api, projection.lookupMissedGroupCount > 0 {
                compactStrip(barColor: NeiroTheme.accentText,
                             prefix: "",
                             highlight: String(format: NeiroLocalization.string("%lld 部暂未收录"),
                                               projection.lookupMissedGroupCount),
                             highlightColor: NeiroTheme.textPrimary) {
                    Button("重试") {
                        Task {
                            do {
                                try await library.resetLookupMisses()
                                importOperation.resumeLookup(api: api)
                            } catch {
                                errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
                            }
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(NeiroTheme.accentText)
                    .buttonStyle(.plain)
                    .disabled(library.isRemoving)
                    .accessibilityIdentifier("subtitles.lookup.retry-missed")
                }
            } else if let report = library.lastImportReport {
                let summaryText = report.wasPartial
                    ? String(format: NeiroLocalization.string("已保留 %lld 部"), projection.folders.count)
                    : (report.wasAlreadyImported && report.addedEntries == 0
                       ? NeiroLocalization.string("字幕包已导入")
                       : String(format: NeiroLocalization.string("导入完成 · 新增 %lld 部"), projection.folders.count))
                compactStrip(barColor: report.wasPartial ? NeiroTheme.warningText : NeiroTheme.successText,
                             prefix: "",
                             highlight: summaryText,
                             highlightColor: report.wasPartial ? NeiroTheme.warningText : NeiroTheme.successText) {
                    if !report.diagnostics.isEmpty {
                        Button(String(format: NeiroLocalization.string("%lld 条说明"), report.diagnostics.count)) {
                            activeSheet = .diagnostics(report.diagnostics)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(NeiroTheme.accentText)
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("subtitles.import.diagnostics")
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("subtitles.import.success")
            }
        }
    }

    private func resumeLookupButton(api: AsmrAPI) -> some View {
        Button("继续匹配") {
            importOperation.resumeLookup(api: api)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(NeiroTheme.accentText)
        .buttonStyle(.plain)
        .accessibilityIdentifier("subtitles.lookup.resume")
    }

    private func compactStrip<Action: View>(
        barColor: Color,
        prefix: String,
        highlight: String,
        highlightColor: Color,
        @ViewBuilder action: () -> Action
    ) -> some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 1.25, style: .continuous)
                .fill(barColor)
                .frame(width: 2.5, height: 14)
            HStack(spacing: 0) {
                if !prefix.isEmpty {
                    Text(prefix).foregroundStyle(NeiroTheme.textSecondary)
                }
                Text(highlight)
                    .fontWeight(.semibold)
                    .foregroundStyle(highlightColor)
            }
            .font(.caption)
            .monospacedDigit()
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
            action()
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
    }

    // MARK: - 作品三态筛选与管理栏

    private func filterSegmentedBar(allCount: Int, pendingCount: Int, associatedCount: Int) -> some View {
        HStack(spacing: 3) {
            ForEach(SubtitleWorkAssociationFilter.allCases) { filter in
                let isSelected = associationFilter == filter
                let count: Int = {
                    switch filter {
                    case .all: return allCount
                    case .unassociated: return pendingCount
                    case .associated: return associatedCount
                    }
                }()
                Button {
                    associationFilter = filter
                    page = 1
                    openSwipeID = nil
                } label: {
                    HStack(spacing: 4) {
                        Text(filter.title)
                        Text("\(count)")
                            .monospacedDigit()
                    }
                    .font(.caption.weight(isSelected ? .bold : .semibold))
                    .foregroundStyle(NeiroTheme.selectionForeground(isSelected))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(
                        isSelected ? NeiroTheme.accentCrimson : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("subtitles.works.filter.\(filter.rawValue)")
            }
        }
        .padding(3)
        .background(NeiroTheme.controlFill,
                    in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))
    }

    private func managementBar(visible: [SubtitleWorkFolder],
                               results: [SubtitleWorkFolder],
                               all: [SubtitleWorkFolder]) -> some View {
        let count = selection.workCount(in: all)
        let allVisibleSelected = !visible.isEmpty && visible.allSatisfy { selection.isSelected($0) }
        return HStack(spacing: 8) {
            Text("已选 \(count) 部")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .accessibilityIdentifier("subtitles.works.selected-count")
            Spacer(minLength: 8)
            Button(allVisibleSelected ? "取消全选" : "全选") {
                if allVisibleSelected {
                    for folder in visible where selection.isSelected(folder) { selection.toggle(folder) }
                } else {
                    selection.select(visible)
                }
            }
            .buttonStyle(SubtitleSecondaryActionStyle())
            .disabled(visible.isEmpty || isBusy)
            .accessibilityIdentifier("subtitles.works.selection-menu")

            Button("删除") {
                let scope = library.browseProjection.removalScope(in: selection.groupIDs)
                guard !scope.entryIDs.isEmpty else { return }
                pendingRemoval = .works(scope)
                showRemoveConfirmation = true
            }
            .buttonStyle(SubtitleCompactActionStyle())
            .disabled(count == 0 || isBusy)
            .accessibilityIdentifier("subtitles.works.delete-selected")
        }
    }

    // MARK: - 独立作品行（支持双圆点左滑删除）

    private func workRow(_ folder: SubtitleWorkFolder) -> some View {
        SubtitleSwipeDeleteRow(
            id: folder.id,
            openID: $openSwipeID,
            enabled: !isManaging && !isBusy,
            accessibilityLabel: String(format: NeiroLocalization.string("删除作品字幕 %@"), folder.title),
            onDelete: {
                let scope = library.browseProjection.removalScope(in: folder.groupIDs)
                guard !scope.entryIDs.isEmpty else { return }
                pendingRemoval = .works(scope)
                showRemoveConfirmation = true
            }
        ) {
            HStack(spacing: 12) {
                Button {
                    guard !isBusy else { return }
                    if isManaging { selection.toggle(folder) }
                    else { openedGroups = folder.groupIDs }
                } label: {
                    HStack(spacing: 12) {
                        if isManaging {
                            if selection.isPartiallySelected(folder) {
                                Image(systemName: "minus.circle.fill")
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, NeiroTheme.destructiveAccent)
                                    .font(.system(size: 22))
                                    .frame(width: 22, height: 22)
                                    .accessibilityHidden(true)
                            } else {
                                SubtitleSelectionMark(isSelected: selection.isSelected(folder))
                            }
                        } else {
                            SubtitleListIcon(role: .work)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(folder.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            HStack(spacing: 5) {
                                if let sourceID = folder.sourceID {
                                    Text(sourceID)
                                }
                                if folder.sourceID != nil { Text("·") }
                                Text(String(format: NeiroLocalization.string("%lld 份"), folder.fileCount))
                                if !folder.isFullyAssociated {
                                    Text("·")
                                    Text("待关联").foregroundStyle(NeiroTheme.warningText)
                                }
                            }
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(folder.title)
                .accessibilityValue(isManaging
                                    ? (selection.isSelected(folder) ? NeiroLocalization.string("已选择") : NeiroLocalization.string("未选择"))
                                    : String(format: NeiroLocalization.string("%lld 份字幕，%@"),
                                             folder.fileCount, folder.localizedAssociationSummary))
                .accessibilityIdentifier(isManaging ? "subtitles.work.select.\(folder.id)" : "subtitles.work.\(folder.id)")

                if !isManaging && !folder.isFullyAssociated {
                    Button("匹配") {
                        activeSheet = .associate(groupIDs: folder.groupIDs, query: folder.sourceID)
                    }
                    .buttonStyle(SubtitleCompactActionStyle())
                    .fixedSize()
                    .accessibilityIdentifier("subtitles.work.match.\(folder.id)")
                } else if !isManaging {
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .neiroCardSurface(cornerRadius: 14)
        }
        .disabled(isBusy)
    }

    private var emptyStateTitle: LocalizedStringKey {
        if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "无匹配作品"
        }
        switch associationFilter {
        case .unassociated: return "暂无待关联作品"
        case .associated: return "暂无已关联作品"
        case .all: return "暂无本地字幕"
        }
    }

    // MARK: - 索引修复卡与动作方法

    private var storageRepairCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                SubtitleListIcon(role: .library, tint: NeiroTheme.warningText)
                Text("字幕索引无法读取")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
            }
            Text("损坏的 Index/library.json 会被改名保留在 Index 目录，不会被删除，可随时手动取回；Assets 与导入暂存也不受影响。已导入的字幕需要重新导入压缩包才能再次使用。")
                .font(.caption)
                .foregroundStyle(NeiroTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("修复字幕库") { showStorageRepairConfirmation = true }
                .buttonStyle(SubtitleCompactActionStyle())
                .accessibilityIdentifier("subtitles.storage.repair")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .neiroCardSurface(cornerRadius: 14)
    }

    private func importArchive(_ url: URL) {
        errorMessage = nil
        repairNotice = nil
        // 导入阶段只做本地解包与建表，不自动联网批查；播放时按需就地匹配，需要批量补全标题时由用户手动触发「继续匹配」。
        let operation = importOperation.startImport(url: url, api: nil)
        discardOwnedPickerCopy(url, after: operation)
    }

    private func discardOwnedPickerCopy(_ url: URL, after operation: Task<Void, Never>?) {
        guard pickerOptions.deliversOwnedTemporaryCopy else { return }
        guard let operation else {
            SubtitleArchivePickerTemporaryCopy.discard(url)
            return
        }
        Task { @MainActor in
            await operation.value
            SubtitleArchivePickerTemporaryCopy.discard(url)
        }
    }

    private var removalConfirmationTitle: String {
        switch pendingRemoval {
        case .package: return NeiroLocalization.string("移除字幕包")
        case .works, nil: return NeiroLocalization.string("删除作品字幕")
        }
    }

    private var removalConfirmationMessage: String {
        switch pendingRemoval {
        case .package:
            return NeiroLocalization.string("移除这个导入批次及其关联；其他字幕包仍在使用的内容会保留。")
        case .works(let scope):
            return String(format: NeiroLocalization.string("删除已选 %lld 个作品的 %lld 份字幕\n其他来源仍在使用的内容会保留"),
                          scope.workCount, scope.fileCount)
        case nil:
            return ""
        }
    }

    private func confirmRemoval() {
        guard let pendingRemoval else { return }
        self.pendingRemoval = nil
        switch pendingRemoval {
        case .package(let package):
            do {
                try library.removePackage(id: package.id)
                if selectedPackageID == package.id { selectedPackageID = nil }
                errorMessage = nil
            } catch {
                errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
            }
        case .works(let scope):
            Task {
                do {
                    try await library.removeEntriesInBackground(ids: scope.entryIDs)
                    selection.remove(scope.groupIDs)
                    errorMessage = nil
                    reconcileState()
                } catch {
                    errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
                }
            }
        }
    }

    private func reconcileState() {
        let projection = library.browseProjection
        selection.reconcile(with: projection.folders)
        if let selectedPackageID, !library.snapshot.packages.contains(where: { $0.id == selectedPackageID }) {
            self.selectedPackageID = nil
        }
        if let openSwipeID,
           !projection.folders.contains(where: { $0.id == openSwipeID }),
           !library.snapshot.packages.contains(where: { $0.id == openSwipeID }) {
            self.openSwipeID = nil
        }
        let filtered = projection.folders(matchingQuery: searchQuery,
                                          association: associationFilter,
                                          packageID: selectedPackageID)
        page = SubtitleWorkPage(itemCount: filtered.count, page: page, pageSize: pageSize).number
        if projection.folders.isEmpty { isManaging = false }
    }
}

/// 缓存最近一次字幕列表检索结果，避免翻页、展开批次或播放进度刷新重绘 `body` 时重扫全库。
@MainActor
private final class BrowseQueryCache {
    private var key: Key?
    private var results: [SubtitleWorkFolder] = []

    private struct Key: Equatable {
        let revision: UInt64
        let query: String
        let association: SubtitleWorkAssociationFilter
        let packageID: String?
    }

    func folders(in projection: SubtitleLibraryBrowseProjection,
                 revision: UInt64,
                 query: String,
                 association: SubtitleWorkAssociationFilter,
                 packageID: String?) -> [SubtitleWorkFolder] {
        let nextKey = Key(revision: revision, query: query, association: association, packageID: packageID)
        if key == nextKey { return results }
        let computed = projection.folders(matchingQuery: query, association: association, packageID: packageID)
        key = nextKey
        results = computed
        return computed
    }
}
