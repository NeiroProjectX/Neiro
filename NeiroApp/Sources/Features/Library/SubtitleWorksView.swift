import SwiftUI

struct SubtitleWorksView: View {
    @Environment(SubtitleLibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var page = 1
    @State private var pageSize = 40
    @State private var query = ""
    @State private var queryFilter = SubtitleWorkFilter.all
    @State private var associationFilter = SubtitleWorkAssociationFilter.all
    @State private var isManaging = false
    @State private var selection = SubtitleWorkSelection()
    @State private var showSelectionMenu = false
    @State private var isRemoving = false
    @State private var openSwipeID: String?
    @State private var openedGroups: Set<String>?
    @State private var associationDestination: AssociationDestination?
    @State private var pendingRemoval: SubtitleWorkRemovalScope?
    @State private var showRemoval = false
    @State private var errorMessage: String?

    private struct AssociationDestination: Identifiable {
        let id = UUID()
        let groupIDs: Set<String>
        let query: String?
    }

    private struct ScrollContext: Equatable {
        let page: Int
        let pageSize: Int
        let query: SubtitleWorkFilter
        let association: SubtitleWorkAssociationFilter
    }

    private var isBusy: Bool { library.isLoading || library.isRemoving || isRemoving }
    private var isFiltered: Bool { queryFilter != .all || associationFilter != .all }

    var body: some View {
        let projection = library.browseProjection
        let results = projection.folders(matching: queryFilter, association: associationFilter)
        let pagination = SubtitleWorkPage(itemCount: results.count, page: page, pageSize: pageSize)
        let visible = Array(results[pagination.range])
        PagedScrollView(page: ScrollContext(page: pagination.number, pageSize: pageSize,
                                           query: queryFilter, association: associationFilter)) {
            LazyVStack(alignment: .leading, spacing: 14) {
                searchControls
                HStack(alignment: .center, spacing: 12) {
                    if queryFilter != .all {
                        Button("清除") { query = ""; applySearch() }
                            .buttonStyle(SubtitleCompactActionStyle(font: .caption.weight(.semibold)))
                            .accessibilityIdentifier("subtitles.works.clear-search")
                    }
                    Text(isFiltered ? "找到 \(results.count) 个作品 · 全部 \(projection.folders.count) 个"
                                    : "\(projection.folders.count) 个作品")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, alignment: queryFilter != .all ? .trailing : .leading)
                        .accessibilityIdentifier("subtitles.works.count")
                }
                if isManaging { managementControls(all: projection.folders, results: results, visible: visible) }
                if library.isRemoving || isRemoving { ProgressView("正在删除字幕…").frame(maxWidth: .infinity) }
                if let message = errorMessage ?? library.error {
                    Text(message.neiroLocalized).font(.subheadline).foregroundStyle(NeiroTheme.dangerText)
                }
                ForEach(visible) { workRow($0) }
                if results.isEmpty {
                    Text(isFiltered ? "暂无符合筛选条件的字幕作品" : "暂无字幕作品")
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 36)
                } else {
                    // 筛选用的是本地投影，条数就在手边：传真实条数，避免"每页调大后分页栏消失"。
                    NumericPaginationBar(page: $page, totalPages: pagination.totalPages, pageSize: $pageSize,
                                         totalCount: results.count)
                        .accessibilityIdentifier("subtitles.works.pagination")
                }
            }
            .foregroundStyle(NeiroTheme.textPrimary)
            .padding(.horizontal, 20)
            .padding(.top, TransparentHeaderStyle.secondary.slotHeight)
            .miniPlayerContentPadding()
        }
        .background(NeiroTheme.background)
        .transparentHeader(.secondary, NeiroLocalization.string("字幕作品"), onBack: { dismiss() }) {
            Button(isManaging ? "完成" : "管理") {
                openSwipeID = nil
                isManaging.toggle()
                if !isManaging { selection.clear() }
            }
            .buttonStyle(NeiroTextActionStyle())
            .disabled(projection.folders.isEmpty || isBusy)
            .accessibilityIdentifier("subtitles.works.manage")
        }
        .navigationDestination(item: $openedGroups) { groupIDs in
            SubtitleFilesView(groupIDs: groupIDs)
        }
        .sheet(item: $associationDestination) { destination in
            SubtitleWorkGroupView(groupIDs: destination.groupIDs, initialQuery: destination.query).neiroSheetSurface()
        }
        .floatingConfirmation(NeiroLocalization.string("删除作品字幕"), isPresented: $showRemoval,
                              message: removalMessage,
                              confirmTitle: "删除", onConfirm: removePending)
        .onChange(of: page) { _, _ in openSwipeID = nil }
        .onChange(of: pageSize) { _, _ in openSwipeID = nil }
        .onChange(of: library.revision) { _, _ in reconcileLibrary() }
    }

    private var searchControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(NeiroTheme.textSecondary)
                    TextField("按 RJ 编号检索", text: $query)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .submitLabel(.search).onSubmit(applySearch)
                        .accessibilityIdentifier("subtitles.works.query")
                }
                .padding(12)
                .background(NeiroTheme.controlFill,
                            in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius))
                Button("检索", action: applySearch)
                    .buttonStyle(SubtitleCompactActionStyle(font: .caption.weight(.semibold)))
                    .accessibilityIdentifier("subtitles.works.search")
            }
            HStack(spacing: 8) {
                ForEach(SubtitleWorkAssociationFilter.allCases) { filter in
                    Button {
                        associationFilter = filter
                        page = 1
                        openSwipeID = nil
                    } label: {
                        Text(filter.title)
                            .neiroSelection(isSelected: associationFilter == filter)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(associationFilter == filter ? .isSelected : [])
                    .accessibilityIdentifier("subtitles.works.filter.\(filter.rawValue)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
            if queryFilter == .invalid {
                Text("请输入完整 RJ 编号，例如 RJ123456 或 RJ01234567。")
                    .font(.caption).foregroundStyle(NeiroTheme.dangerText)
            }
        }
    }

    private func managementControls(all: [SubtitleWorkFolder], results: [SubtitleWorkFolder],
                                    visible: [SubtitleWorkFolder]) -> some View {
        let count = selection.workCount(in: all)
        let hidden = count - selection.workCount(in: results)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("已选 \(count) 个作品").font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("subtitles.works.selected-count")
                Spacer(minLength: 8)
                Button {
                    showSelectionMenu = true
                } label: {
                    Text("选择")
                        .neiroSelection(isSelected: true)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                    // 与筛选行同构后不再有 style 自带的禁用变暗，按禁用条件补回。
                    .opacity(isBusy ? 0.45 : 1)
                    .accessibilityIdentifier("subtitles.works.selection-menu")
                    .neiroCompactPopover(isPresented: $showSelectionMenu) {
                        NeiroMenuButton("全选本页（\(visible.count) 个）") { selection.select(visible) }
                        if isFiltered {
                            NeiroMenuButton("全选筛选结果（\(results.count) 个）") { selection.select(results) }
                        }
                        NeiroMenuButton("全选全部作品（\(all.count) 个）") { selection.select(all) }
                        NeiroMenuButton("取消全选") { selection.clear() }
                    }
                Button {
                    prepareRemoval(groupIDs: selection.groupIDs)
                } label: {
                    Text("删除")
                        .neiroSelection(isSelected: true)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                    .buttonStyle(.plain)
                    .disabled(count == 0 || isBusy)
                    .opacity(count == 0 || isBusy ? 0.45 : 1)
                    .accessibilityIdentifier("subtitles.works.delete-selected")
            }
            if hidden > 0 {
                Text("其中 \(hidden) 个已选作品不在当前筛选结果中")
                    .font(.caption).foregroundStyle(NeiroTheme.textSecondary)
            }
        }
    }

    private func workRow(_ folder: SubtitleWorkFolder) -> some View {
        SubtitleSwipeDeleteRow(id: folder.id, openID: $openSwipeID, enabled: !isManaging && !isBusy,
                               accessibilityLabel: String(format: NeiroLocalization.string("删除作品字幕 %@"),
                                                          folder.title),
                               onDelete: { prepareRemoval(groupIDs: folder.groupIDs) }) {
            HStack(spacing: 12) {
                Button { open(folder) } label: {
                    HStack(spacing: 14) {
                        if isManaging {
                            if selection.isPartiallySelected(folder) {
                                Image(systemName: "minus.circle.fill").symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, NeiroTheme.destructiveAccent)
                                    .font(.system(size: 22)).frame(width: 22, height: 22).accessibilityHidden(true)
                            } else { SubtitleSelectionMark(isSelected: selection.isSelected(folder)) }
                        } else { SubtitleListIcon(role: .work) }
                        VStack(alignment: .leading, spacing: 6) {
                            Text(folder.title).font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.tail)
                            Text([folder.sourceID,
                                  String(format: NeiroLocalization.string("%lld 份字幕"), folder.fileCount),
                                  folder.localizedAssociationSummary]
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(NeiroTheme.textSecondary).lineLimit(2)
                            if isManaging && selection.isPartiallySelected(folder) {
                                Text("部分来源已选").font(.caption).foregroundStyle(NeiroTheme.textSecondary)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(folder.title)
                .accessibilityValue(isManaging
                                    ? selectionDescription(folder).neiroLocalized
                                    : String(format: NeiroLocalization.string("%lld 份字幕，%@"),
                                             folder.fileCount, folder.localizedAssociationSummary))
                .accessibilityIdentifier(isManaging ? "subtitles.work.select.\(folder.id)" : "subtitles.work.\(folder.id)")
                if !isManaging {
                    Button("匹配") {
                        associationDestination = AssociationDestination(groupIDs: folder.groupIDs,
                            query: queryFilter.sourceID ?? folder.sourceID)
                    }
                    .buttonStyle(SubtitleCompactActionStyle(font: .caption.weight(.semibold))).fixedSize()
                    .accessibilityIdentifier("subtitles.work.match.\(folder.id)")
                }
            }
            .padding(16).neiroCardSurface(cornerRadius: 14)
        }
        .disabled(isBusy)
    }

    private func selectionDescription(_ folder: SubtitleWorkFolder) -> String {
        if selection.isPartiallySelected(folder) { return "部分来源已选择" }
        return selection.isSelected(folder) ? "已选择" : "未选择"
    }

    private func applySearch() {
        queryFilter = SubtitleWorkFilter(query: query)
        page = 1
        openSwipeID = nil
    }

    private func open(_ folder: SubtitleWorkFolder) {
        guard !isBusy else { return }
        if isManaging { selection.toggle(folder) }
        else { openedGroups = folder.groupIDs }
    }

    /// 删除确认正文：`floatingConfirmation` 只接受 `String`，插值后的整句不是语言表的键，
    /// 因此保留 `%lld` 模式并用当前语言重新组装。
    private var removalMessage: String {
        guard let pendingRemoval else { return "" }
        return String(format: NeiroLocalization.string("删除已选 %lld 个作品的 %lld 份字幕\n其他来源仍在使用的内容会保留"),
                      pendingRemoval.workCount, pendingRemoval.fileCount)
    }

    private func prepareRemoval(groupIDs: Set<String>) {
        guard !isBusy else { return }
        let scope = library.browseProjection.removalScope(in: groupIDs)
        guard !scope.entryIDs.isEmpty else { return }
        pendingRemoval = scope
        showRemoval = true
    }

    private func removePending() {
        guard let pendingRemoval, !isBusy else { return }
        isRemoving = true
        Task {
            defer { isRemoving = false }
            do {
                try await library.removeEntriesInBackground(ids: pendingRemoval.entryIDs)
                selection.remove(pendingRemoval.groupIDs)
                errorMessage = nil
                reconcileLibrary()
            } catch {
                errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
            }
            self.pendingRemoval = nil
        }
    }

    private func reconcileLibrary() {
        let projection = library.browseProjection
        selection.reconcile(with: projection.folders)
        let results = projection.folders(matching: queryFilter, association: associationFilter)
        page = SubtitleWorkPage(itemCount: results.count, page: page, pageSize: pageSize).number
        if let openSwipeID, !projection.folders.contains(where: { $0.id == openSwipeID }) { self.openSwipeID = nil }
        if projection.folders.isEmpty { isManaging = false }
    }
}
