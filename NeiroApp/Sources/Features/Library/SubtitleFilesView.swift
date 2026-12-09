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
    @State private var inspectingBindingsFor: SubtitleFileItem?
    @State private var page = 1
    @State private var pageSize = 40

    private let player = AudioPlayerService.shared

    private struct FileDestination: Hashable, Identifiable {
        var id: String { assetID + "|" + title }
        let assetID: String
        let title: String
    }

    private var projection: SubtitleLibraryBrowseProjection { library.browseProjection }
    private var rows: [SubtitleFileItem] { projection.files(in: groupIDs) }
    private var folder: SubtitleWorkFolder? { projection.folder(containing: groupIDs) }

    private var playingWork: SubtitleWorkReference? {
        guard let context = player.currentTrack?.subtitleContext else { return nil }
        return SubtitleWorkReference(
            catalogueID: context.catalogueID,
            workID: context.workID,
            sourceID: context.sourceID,
            title: player.currentTrack?.album ?? NeiroLocalization.string("当前播放作品")
        )
    }

    var body: some View {
        let pagination = SubtitleWorkPage(itemCount: rows.count, page: page, pageSize: pageSize)
        let visible = Array(rows[pagination.range])

        PagedScrollView(page: "\(pagination.number):\(pageSize)") {
            LazyVStack(alignment: .leading, spacing: 10) {
                if let folder { associationSummary(folder) }
                if isManaging { managementControls }
                if let message = errorMessage ?? library.error {
                    Text(message.neiroLocalized).font(.subheadline).foregroundStyle(NeiroTheme.dangerText)
                }
                if rows.isEmpty {
                    InlineEmptyState(title: "暂无字幕文件", systemImage: "text.alignleft")
                } else {
                    ForEach(visible) { row in
                        SubtitleSwipeDeleteRow(
                            id: row.id,
                            openID: $openSwipeID,
                            enabled: !isManaging && !library.isLoading,
                            accessibilityLabel: String(format: NeiroLocalization.string("删除字幕 %@"), row.title),
                            onDelete: { prepareRemoval(rows: [row]) }
                        ) {
                            fileRow(row)
                        }
                        .contextMenu {
                            if !isManaging && row.boundTrackCount > 0 {
                                Button {
                                    inspectingBindingsFor = row
                                } label: {
                                    Label("解绑音轨", systemImage: "link.badge.minus")
                                }
                            }
                        }
                        .disabled(library.isLoading)
                    }

                    NumericPaginationBar(page: $page,
                                         totalPages: pagination.totalPages,
                                         pageSize: $pageSize,
                                         totalCount: rows.count)
                        .accessibilityIdentifier("subtitles.files.pagination")
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, TransparentHeaderStyle.secondary.slotHeight)
            .miniPlayerContentPadding()
        }
        .background(NeiroTheme.background)
        .transparentHeader(.secondary, NeiroLocalization.string("字幕文件"), onBack: { dismiss() }) {
            TransparentHeaderManageButton(isManaging: isManaging) {
                openSwipeID = nil
                isManaging.toggle()
                if !isManaging { selectedIDs.removeAll() }
            }
            .disabled(rows.isEmpty || library.isLoading)
            .accessibilityIdentifier("subtitles.files.manage")
        }
        .sheet(isPresented: $showAssociation) {
            if let folder {
                SubtitleWorkGroupView(groupIDs: folder.groupIDs, initialQuery: folder.sourceID)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .neiroSheetSurface()
            }
        }
        .sheet(item: $openedFile) { file in
            SubtitleAssetView(assetID: file.assetID, title: file.title, showsSheetHeader: true)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .neiroSheetSurface()
        }
        .sheet(item: $inspectingBindingsFor) { item in
            SubtitleFileBindingsSheet(groupIDs: groupIDs, assetID: item.assetID, title: item.title)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .neiroSheetSurface()
        }
        .floatingConfirmation(NeiroLocalization.string("删除字幕"), isPresented: $showRemoval,
                              message: String(format: NeiroLocalization.string("删除本作品内的 %lld 份字幕\n其他作品仍在使用的内容会保留"),
                                              pendingCount),
                              confirmTitle: "删除", onConfirm: removePending)
        .onChange(of: library.revision) { _, _ in
            if folder == nil, !rows.isEmpty { dismiss(); return }
            let ids = Set(rows.map(\.id))
            selectedIDs.formIntersection(ids)
            if let openSwipeID, !ids.contains(openSwipeID) { self.openSwipeID = nil }
            page = SubtitleWorkPage(itemCount: rows.count, page: page, pageSize: pageSize).number
            if rows.isEmpty { isManaging = false }
        }
    }

    private func associationSummary(_ folder: SubtitleWorkFolder) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(folder.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 5) {
                        if let sourceID = folder.sourceID {
                            Text(sourceID)
                            Text("·")
                        }
                        Text(folder.isFullyAssociated ? "已关联" : "待关联")
                            .foregroundStyle(folder.isFullyAssociated ? NeiroTheme.successText : NeiroTheme.warningText)
                        Text("·")
                        Text(String(format: NeiroLocalization.string("%lld 份"), rows.count))
                    }
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .lineLimit(1)
                }
                .padding(.leading, 10)
                // 竖条挂在已成形的行高上，避免形状在滚动容器内退化为理想尺寸。
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(folder.isFullyAssociated ? NeiroTheme.successText : NeiroTheme.accentCrimson)
                        .frame(width: 2)
                }

                if folder.isFullyAssociated {
                    Button("更换") { showAssociation = true }
                        .buttonStyle(SubtitleSecondaryActionStyle())
                        .fixedSize()
                        .disabled(isManaging || library.isLoading)
                        .accessibilityIdentifier("subtitles.files.associate")
                } else {
                    Button("关联") { showAssociation = true }
                        .buttonStyle(SubtitleCompactActionStyle())
                        .fixedSize()
                        .disabled(isManaging || library.isLoading)
                        .accessibilityIdentifier("subtitles.files.associate")
                }
            }

            if !folder.isFullyAssociated, let playingWork {
                Button {
                    associateWithPlaying(playingWork, scope: folder.groupIDs)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "play.circle")
                            .font(.subheadline)
                            .foregroundStyle(NeiroTheme.accentText)
                        Text(String(format: NeiroLocalization.string("绑定当前播放 · %@"),
                                    playingWork.sourceID ?? playingWork.title))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(NeiroTheme.accentText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text("绑定")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(NeiroTheme.accentText)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(NeiroTheme.controlFill,
                                in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isManaging || library.isLoading)
            }
        }
        .foregroundStyle(NeiroTheme.textPrimary)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .neiroCardSurface(cornerRadius: 14)
    }

    private var managementControls: some View {
        HStack(spacing: 8) {
            Text(String(format: NeiroLocalization.string("已选 %lld 份"), selectedIDs.count))
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(NeiroTheme.textPrimary)
            Spacer(minLength: 8)
            let all = Set(rows.map(\.id))
            Button(NeiroLocalization.string(selectedIDs == all ? "取消全选" : "全选")) {
                selectedIDs = selectedIDs == all ? [] : all
            }
            .buttonStyle(SubtitleSecondaryActionStyle())
            .disabled(library.isLoading)
            .accessibilityIdentifier("subtitles.files.select-all")

            Button("删除") {
                prepareRemoval(rows: rows.filter { selectedIDs.contains($0.id) })
            }
            .buttonStyle(SubtitleCompactActionStyle())
            .disabled(selectedIDs.isEmpty || library.isLoading)
            .accessibilityIdentifier("subtitles.files.delete-selected")
        }
    }

    private func fileRow(_ row: SubtitleFileItem) -> some View {
        HStack(spacing: 12) {
            Button {
                openFile(row)
            } label: {
                HStack(spacing: 12) {
                    if isManaging {
                        SubtitleSelectionMark(isSelected: selectedIDs.contains(row.id))
                    }
                    fileInformation(row)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(row.title)
            .accessibilityValue(isManaging
                                ? (selectedIDs.contains(row.id)
                                   ? NeiroLocalization.string("已选择") : NeiroLocalization.string("未选择"))
                                : row.localizedMatchSummary)
            .accessibilityIdentifier(isManaging ? "subtitles.file.select.\(row.id)" : "subtitles.file.\(row.id)")

            if !isManaging && row.boundTrackCount > 0 {
                Button("解绑") {
                    inspectingBindingsFor = row
                }
                .buttonStyle(SubtitleSecondaryActionStyle())
                .fixedSize()
                .accessibilityIdentifier("subtitles.file.unbind.\(row.id)")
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

    private func openFile(_ row: SubtitleFileItem) {
        guard !library.isLoading else { return }
        if isManaging {
            if !selectedIDs.insert(row.id).inserted { selectedIDs.remove(row.id) }
        } else {
            openedFile = FileDestination(assetID: row.assetID, title: row.title)
        }
    }

    private func fileInformation(_ row: SubtitleFileItem) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(row.title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 5) {
                if !row.format.isEmpty {
                    Text(row.format)
                    Text("·")
                }
                Text(row.encoding.shortDisplayName)
                if row.needsParseReview {
                    Text("·")
                    Text("需检查").foregroundStyle(NeiroTheme.warningText)
                } else if row.boundTrackCount > 0 {
                    Text("·")
                    Text(String(format: NeiroLocalization.string("已绑 %lld 轨"), row.boundTrackCount))
                        .foregroundStyle(NeiroTheme.successText)
                }
            }
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(NeiroTheme.textSecondary)
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func associateWithPlaying(_ work: SubtitleWorkReference, scope: Set<String>) {
        do {
            try library.associateGroups(ids: scope, with: work)
            errorMessage = nil
        } catch {
            errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
        }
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
                Circle().strokeBorder(.white, lineWidth: 1)
                Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
            } else {
                Circle().fill(Color.black.opacity(0.18))
                Circle().strokeBorder(NeiroTheme.textTertiary, lineWidth: 1.5)
            }
        }
        .frame(width: 22, height: 22).accessibilityHidden(true)
    }
}

private struct SubtitleFileBindingsSheet: View {
    let groupIDs: Set<String>
    let assetID: String
    let title: String

    @Environment(SubtitleLibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var errorMessage: String?

    private var bindings: [SubtitleTrackBinding] {
        library.browseProjection.boundTracks(in: groupIDs, assetID: assetID)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let errorMessage {
                    Text(errorMessage.neiroLocalized)
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.dangerText)
                }

                if bindings.isEmpty {
                    InlineEmptyState(title: "暂无已绑定的音轨", systemImage: "link.badge.minus")
                } else {
                    ForEach(bindings) { binding in
                        let folder = binding.context.relativePath.dropLast().joined(separator: " / ")
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(binding.context.fileName)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(NeiroTheme.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Group {
                                    if folder.isEmpty {
                                        Text("作品根目录")
                                    } else {
                                        Text(verbatim: folder)
                                    }
                                }
                                .font(.caption)
                                .foregroundStyle(NeiroTheme.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            Button("解绑") {
                                unbind(ids: [binding.id])
                            }
                            .buttonStyle(SubtitleSecondaryActionStyle())
                            .fixedSize()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .neiroCardSurface(cornerRadius: 12)
                    }
                }
            }
            .foregroundStyle(NeiroTheme.textPrimary)
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .background(NeiroTheme.background)
        .neiroSheetHeader(title: NeiroLocalization.string("已绑音轨")) {
            if !bindings.isEmpty {
                Button("全部解绑") {
                    unbind(ids: Set(bindings.map(\.id)))
                }
                .buttonStyle(NeiroTextActionStyle())
            }
        }
        .onChange(of: bindings.count) { _, newValue in
            if newValue == 0 { dismiss() }
        }
    }

    private func unbind(ids: Set<String>) {
        do {
            try library.clearTrackBindings(ids: ids)
            errorMessage = nil
        } catch {
            errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
        }
    }
}
