import SwiftUI

/// 页面与删除范围固定在来源组，重新关联作品不会丢失当前文件列表。
struct SubtitleFilesView: View {
    let groupIDs: Set<String>
    @Environment(SubtitleLibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var isManaging = false
    @State private var selectedIDs: Set<String> = []
    @State private var pendingEntryIDs: Set<String> = []
    @State private var pendingCount = 0
    @State private var showRemoval = false
    @State private var showAssociation = false
    @State private var errorMessage: String?
    @State private var openSwipeID: String?
    @State private var openedFile: FileDestination?

    private struct FileDestination: Hashable {
        let assetID: String
        let title: String
    }

    private var projection: SubtitleLibraryBrowseProjection { library.browseProjection }
    private var rows: [SubtitleFileItem] { projection.files(in: groupIDs) }
    private var folder: SubtitleWorkFolder? { projection.folder(containing: groupIDs) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if let folder { associationSummary(folder) }
                managementControls
                if let message = errorMessage ?? library.error {
                    Text(message.neiroLocalized).font(.subheadline).foregroundStyle(NeiroTheme.dangerText)
                }
                if rows.isEmpty {
                    Text("暂无字幕文件").foregroundStyle(NeiroTheme.textSecondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 36)
                }
                ForEach(rows) { row in
                    SubtitleSwipeDeleteRow(id: row.id, openID: $openSwipeID,
                                           enabled: !isManaging && !library.isLoading,
                                           accessibilityLabel: String(format: NeiroLocalization.string("删除字幕 %@"),
                                                                      row.title),
                                           onDelete: { prepareRemoval(rows: [row]) },
                                           onOpen: { openFile(row) }) {
                        fileRow(row)
                    }
                    .disabled(library.isLoading)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, TransparentHeaderStyle.secondary.slotHeight)
            .miniPlayerContentPadding()
        }
        .background(NeiroTheme.background)
        .transparentHeader(.secondary, NeiroLocalization.string("字幕文件"), onBack: { dismiss() }) {
            Button(isManaging ? "完成" : "管理") {
                openSwipeID = nil
                isManaging.toggle()
                if !isManaging { selectedIDs.removeAll() }
            }
            .buttonStyle(NeiroTextActionStyle())
            .disabled(rows.isEmpty || library.isLoading)
            .accessibilityIdentifier("subtitles.files.manage")
        }
        .sheet(isPresented: $showAssociation) {
            if let folder {
                SubtitleWorkGroupView(groupIDs: folder.groupIDs).neiroSheetSurface()
            }
        }
        .navigationDestination(item: $openedFile) { file in
            SubtitleAssetView(assetID: file.assetID, title: file.title)
        }
        .floatingConfirmation(NeiroLocalization.string("删除字幕"), isPresented: $showRemoval,
                              message: String(format: NeiroLocalization.string("删除本作品内的 %lld 份字幕\n其他作品仍在使用的内容会保留"),
                                              pendingCount),
                              confirmTitle: "删除", onConfirm: removePending)
        .onChange(of: library.revision) { _, _ in
            // 来源被拆到不同作品后，回到作品列表重新确定管理范围。
            if folder == nil, !rows.isEmpty { dismiss(); return }
            let ids = Set(rows.map(\.id))
            selectedIDs.formIntersection(ids)
            if let openSwipeID, !ids.contains(openSwipeID) { self.openSwipeID = nil }
            if rows.isEmpty { isManaging = false }
        }
    }

    private func associationSummary(_ folder: SubtitleWorkFolder) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(folder.title).font(.subheadline.weight(.semibold))
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(folder.localizedAssociationSummary).font(.caption).foregroundStyle(NeiroTheme.textSecondary)
            }
            Button(folder.isFullyAssociated ? "修改" : "关联") { showAssociation = true }
                .buttonStyle(SubtitleCompactActionStyle(font: .caption.weight(.semibold))).fixedSize()
                .disabled(isManaging || library.isLoading)
                .accessibilityIdentifier("subtitles.files.associate")
        }
        .foregroundStyle(NeiroTheme.textPrimary)
        .padding(.leading, 10)
        // 竖条挂在已成形的行高上，避免形状在滚动容器内退化为理想尺寸。
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(NeiroTheme.accentCrimson)
                .frame(width: 2)
        }
        .padding(14)
        .neiroPanelSurface(cornerRadius: 12)
    }

    private var managementControls: some View {
        HStack {
            Text(isManaging ? "已选 \(selectedIDs.count) 份" : "\(rows.count) 份字幕")
                .font(.subheadline.weight(.semibold)).foregroundStyle(NeiroTheme.textPrimary)
            Spacer(minLength: 8)
            if isManaging {
                let all = Set(rows.map(\.id))
                Button(selectedIDs == all ? "取消全选" : "全选") { selectedIDs = selectedIDs == all ? [] : all }
                    .buttonStyle(NeiroTextActionStyle()).disabled(library.isLoading)
                    .accessibilityIdentifier("subtitles.files.select-all")
                Button("删除") { prepareRemoval(rows: rows.filter { selectedIDs.contains($0.id) }) }
                    .buttonStyle(NeiroTextActionStyle())
                    .disabled(selectedIDs.isEmpty || library.isLoading)
                    .accessibilityIdentifier("subtitles.files.delete-selected")
            }
        }
    }

    private func fileRow(_ row: SubtitleFileItem) -> some View {
        HStack(spacing: 12) {
            if isManaging {
                SubtitleSelectionMark(isSelected: selectedIDs.contains(row.id))
            } else {
                SubtitleListIcon(role: .file)
            }
            fileInformation(row)
        }
        .padding(14).neiroCardSurface(cornerRadius: 12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(row.title)
        .accessibilityValue(isManaging
                            ? (selectedIDs.contains(row.id)
                               ? NeiroLocalization.string("已选择") : NeiroLocalization.string("未选择"))
                            : row.localizedMatchSummary)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { openFile(row) }
        .accessibilityIdentifier(isManaging ? "subtitles.file.select.\(row.id)" : "subtitles.file.\(row.id)")
    }

    private func openFile(_ row: SubtitleFileItem) {
        guard !library.isLoading else { return }
        if isManaging {
            if !selectedIDs.insert(row.id).inserted { selectedIDs.remove(row.id) }
        } else {
            openedFile = FileDestination(assetID: row.assetID, title: row.title)
        }
    }

    private func fileInformation(_ row: SubtitleFileItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(row.title).font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary).lineLimit(2)
            Text(row.localizedMatchSummary).font(.caption).foregroundStyle(NeiroTheme.textSecondary).lineLimit(2)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func prepareRemoval(rows: [SubtitleFileItem]) {
        guard !rows.isEmpty, !library.isLoading else { return }
        pendingEntryIDs = Set(rows.flatMap(\.entryIDs))
        pendingCount = rows.count
        showRemoval = true
    }

    private func removePending() {
        do {
            try library.removeEntries(ids: pendingEntryIDs)
            selectedIDs.formIntersection(Set(rows.map(\.id)))
            errorMessage = nil
        } catch {
            errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
        }
        pendingEntryIDs.removeAll()
    }
}

struct SubtitleSelectionMark: View {
    let isSelected: Bool

    var body: some View {
        ZStack {
            if isSelected {
                Circle().fill(NeiroTheme.destructiveAccent)
                Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
            } else {
                Circle().strokeBorder(NeiroTheme.textTertiary, lineWidth: 1.5)
            }
        }
        .frame(width: 22, height: 22).accessibilityHidden(true)
    }
}
