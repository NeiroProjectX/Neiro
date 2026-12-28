import SwiftUI

/// 音频拾忆视图，展示并管理已保存的片段或整轨书签。
/// 支持单轨循环播放、删除与备注编辑，支持独立页面与播放器内嵌模式。
struct SoundCapsuleBoxView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.asmrAPI) private var api
    private let player = AudioPlayerService.shared
    @State private var store = SoundBookmarkStore.shared

    var isEmbeddedInPlayer: Bool = false
    @Binding var isManaging: Bool
    @State private var internalManaging: Bool = false

    @State private var selectedCapsuleIDs: Set<UUID> = []
    @State private var editingCapsule: SoundBookmark?
    @State private var pendingDeleteCapsules: [SoundBookmark] = []
    @State private var selectedFilterCategory: SoundBookmarkCategory? = nil

    init(isEmbeddedInPlayer: Bool = false, isManaging: Binding<Bool>? = nil) {
        self.isEmbeddedInPlayer = isEmbeddedInPlayer
        if let isManaging {
            self._isManaging = isManaging
        } else {
            self._isManaging = .constant(false)
        }
    }

    private var effectiveManaging: Bool {
        isEmbeddedInPlayer ? isManaging : internalManaging
    }

    private var deleteConfirmTitle: String {
        pendingDeleteCapsules.count > 1
            ? String(format: NeiroLocalization.string("删除选中的 %d 条音频拾忆？"), pendingDeleteCapsules.count)
            : NeiroLocalization.string("删除该条音频拾忆？")
    }

    private var deleteConfirmMessage: String {
        if pendingDeleteCapsules.count > 1 {
            return NeiroLocalization.string("删除后无法撤销，相关区间打点将被清除。")
        }
        return pendingDeleteCapsules.first.map { "\($0.displayRJ) \($0.trackTitle)" } ?? ""
    }

    private var isDeleteConfirmPresented: Binding<Bool> {
        Binding(get: { !pendingDeleteCapsules.isEmpty },
                set: { if !$0 { pendingDeleteCapsules = [] } })
    }

    var body: some View {
        confirmationOverlay(
            contentView
                .applyHeaderIfNeeded(isEmbedded: isEmbeddedInPlayer, isManaging: $internalManaging) { dismiss() }
                .background(isEmbeddedInPlayer ? Color.clear : NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
                .sheet(item: $editingCapsule) { capsule in
                    CapsuleNoteEditSheet(capsule: capsule) { category, note in
                        store.updateBookmark(id: capsule.id, category: category, note: note)
                        editingCapsule = nil
                    }
                }
                .onChange(of: effectiveManaging) { _, managing in
                    if !managing {
                        selectedCapsuleIDs.removeAll()
                    }
                }
                .onChange(of: selectedFilterCategory) { _, _ in
                    selectedCapsuleIDs.removeAll()
                }
        )
    }

    private var allItems: [SoundBookmark] {
        store.bookmarks.sorted { $0.createdAt > $1.createdAt }
    }

    private var displayedCapsules: [SoundBookmark] {
        if let selectedFilterCategory {
            return allItems.filter { $0.category == selectedFilterCategory }
        }
        return allItems
    }

    private var contentView: some View {
        VStack(spacing: 0) {
            if !isEmbeddedInPlayer {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
            }

            VStack(spacing: 8) {
                categoryFilterBar
                managementBar
            }
            .padding(.top, isEmbeddedInPlayer ? 6 : 0)
            .padding(.bottom, 8)

            ScrollView {
                VStack(spacing: 12) {
                    if allItems.isEmpty {
                        emptyStateView
                    } else if displayedCapsules.isEmpty {
                        emptyFilteredView
                    } else {
                        capsulesList
                    }
                }
                .padding(.top, 4)
                .miniPlayerContentPadding()
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func confirmationOverlay<Content: View>(_ content: Content) -> some View {
        content.floatingConfirmation(
            deleteConfirmTitle,
            isPresented: isDeleteConfirmPresented,
            message: deleteConfirmMessage,
            confirmTitle: "删除"
        ) {
            for capsule in pendingDeleteCapsules {
                store.remove(id: capsule.id)
            }
            selectedCapsuleIDs.subtract(pendingDeleteCapsules.map(\.id))
            pendingDeleteCapsules = []
        }
    }

    /// 顶部分类筛选条，支持按 `SoundBookmarkCategory` 过滤列表。
    private var categoryFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                let isAll = selectedFilterCategory == nil
                Button {
                    selectedFilterCategory = nil
                } label: {
                    Text(NeiroLocalization.string("全部"))
                        .font(.system(size: 11, weight: isAll ? .bold : .medium))
                        .foregroundStyle(isAll ? Color.white : NeiroTheme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(isAll ? NeiroTheme.accentCrimson : NeiroTheme.controlFill)
                        )
                }
                .buttonStyle(.plain)

                ForEach(SoundBookmarkCategory.allCases) { cat in
                    let isSelected = selectedFilterCategory == cat
                    Button {
                        if selectedFilterCategory == cat {
                            selectedFilterCategory = nil
                        } else {
                            selectedFilterCategory = cat
                        }
                    } label: {
                        Text(cat.title)
                            .font(.system(size: 11, weight: isSelected ? .bold : .medium))
                            .foregroundStyle(isSelected ? Color.white : NeiroTheme.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(isSelected ? NeiroTheme.accentCrimson : NeiroTheme.controlFill)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
        }
    }

    /// 管理操作栏：展示已选计数，右侧承载全选与删除按钮。
    @ViewBuilder
    private var managementBar: some View {
        if effectiveManaging {
            let visibleItems = displayedCapsules
            let visibleIDs = Set(visibleItems.map(\.id))
            let selectedVisibleCount = selectedCapsuleIDs.intersection(visibleIDs).count
            let totalCount = visibleItems.count
            let isAllSelected = totalCount > 0 && selectedVisibleCount == totalCount

            HStack(spacing: 10) {
                Text(String(format: NeiroLocalization.string("已选 %d 项"), selectedVisibleCount))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(NeiroTheme.textPrimary)

                Spacer()

                Button(isAllSelected ? NeiroLocalization.string("取消全选") : NeiroLocalization.string("全选")) {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        if isAllSelected {
                            selectedCapsuleIDs.subtract(visibleIDs)
                        } else {
                            selectedCapsuleIDs.formUnion(visibleIDs)
                        }
                    }
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(NeiroTheme.textPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    NeiroTheme.controlFill,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .buttonStyle(.plain)

                Button(NeiroLocalization.string("删除")) {
                    let targets = visibleItems.filter { selectedCapsuleIDs.contains($0.id) }
                    guard !targets.isEmpty else { return }
                    pendingDeleteCapsules = targets
                }
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(selectedVisibleCount > 0 ? Color.white : NeiroTheme.textTertiary)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(
                    selectedVisibleCount > 0 ? NeiroTheme.accentCrimson : NeiroTheme.controlFill,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .buttonStyle(.plain)
                .disabled(selectedVisibleCount == 0)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 4)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private func toggleSelection(for capsule: SoundBookmark) {
        if selectedCapsuleIDs.contains(capsule.id) {
            selectedCapsuleIDs.remove(capsule.id)
        } else {
            selectedCapsuleIDs.insert(capsule.id)
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 14) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 38))
                .foregroundStyle(NeiroTheme.textTertiary)
            Text(NeiroLocalization.string("暂无音频拾忆"))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
            Text(NeiroLocalization.string("在全屏播放器激活切片后长按截取按钮，可收藏片段或整轨至此"))
                .font(.caption)
                .foregroundStyle(NeiroTheme.textTertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 90)
    }

    private var emptyFilteredView: some View {
        VStack(spacing: 12) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.system(size: 32))
                .foregroundStyle(NeiroTheme.textTertiary)
            Text(NeiroLocalization.string("该分类下暂无记录"))
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    /// 全景聚合列表（整轨与片段拾忆共存）。
    private var capsulesList: some View {
        LazyVStack(spacing: 10) {
            ForEach(displayedCapsules) { capsule in
                capsuleRow(capsule)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }

    private func isCurrentPlayingCapsule(_ capsule: SoundBookmark) -> Bool {
        guard player.isPlaying,
              let track = player.currentTrack,
              track.workId == capsule.workID,
              track.hash == capsule.trackHash else {
            return false
        }
        let activeSlice = player.abLoopSlice ?? player.pendingABLoopSlice
        if let slice = capsule.validatedSlice {
            guard let activeSlice else { return false }
            return activeSlice.startMs == slice.startMs && activeSlice.endMs == slice.endMs
        }
        return activeSlice == nil
    }

    private func selectionIndicator(isSelected: Bool) -> some View {
        Group {
            if isSelected {
                ZStack {
                    Circle()
                        .fill(NeiroTheme.accentCrimson)
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                }
            } else {
                Circle()
                    .fill(NeiroTheme.controlFill)
                    .overlay(
                        Circle()
                            .strokeBorder(NeiroTheme.textTertiary.opacity(0.6), lineWidth: 1.5)
                    )
            }
        }
        .frame(width: 20, height: 20)
        .animation(nil, value: isSelected)
    }

    private func capsuleRow(_ capsule: SoundBookmark) -> some View {
        let isPlaying = isCurrentPlayingCapsule(capsule)
        let isSelected = selectedCapsuleIDs.contains(capsule.id)
        let isFull = capsule.endMs == nil || capsule.isFullTrack

        return Group {
            if effectiveManaging {
                Button {
                    toggleSelection(for: capsule)
                } label: {
                    capsuleCardLayout(
                        capsule,
                        isPlaying: isPlaying,
                        isSelected: isSelected,
                        isFull: isFull,
                        interactiveChildren: false
                    )
                }
                .buttonStyle(.plain)
            } else {
                capsuleCardLayout(
                    capsule,
                    isPlaying: isPlaying,
                    isSelected: isSelected,
                    isFull: isFull,
                    interactiveChildren: true
                )
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .neiroCardSurface(cornerRadius: 12)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isPlaying ? NeiroTheme.accentCrimson : Color.clear, lineWidth: isPlaying ? 1.2 : 0)
        )
        .accessibilityAction(named: String(
            format: NeiroLocalization.string("删除音频拾忆 %@"),
            capsule.trackTitle.isEmpty ? capsule.displayRJ : capsule.trackTitle
        )) {
            pendingDeleteCapsules = [capsule]
        }
    }

    private func capsuleCardLayout(
        _ capsule: SoundBookmark,
        isPlaying: Bool,
        isSelected: Bool,
        isFull: Bool,
        interactiveChildren: Bool
    ) -> some View {
        HStack(alignment: .center, spacing: 10) {
            if effectiveManaging {
                selectionIndicator(isSelected: isSelected)
                    .transition(.opacity)
            }

            if let api {
                if interactiveChildren {
                    Button {
                        playCapsule(capsule)
                    } label: {
                        capsuleCover(capsule, api: api, isPlaying: isPlaying)
                    }
                    .buttonStyle(.plain)
                } else {
                    capsuleCover(capsule, api: api, isPlaying: isPlaying)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                if interactiveChildren {
                    Button {
                        playCapsule(capsule)
                    } label: {
                        capsuleHeaderAndTitle(capsule, isFull: isFull)
                    }
                    .buttonStyle(.plain)

                    Button {
                        editingCapsule = capsule
                    } label: {
                        capsuleNoteLabel(capsule)
                    }
                    .buttonStyle(.plain)
                } else {
                    capsuleHeaderAndTitle(capsule, isFull: isFull)
                    capsuleNoteLabel(capsule)
                }
            }
        }
        .contentShape(Rectangle())
    }

    private func capsuleCover(_ capsule: SoundBookmark, api: AsmrAPI, isPlaying: Bool) -> some View {
        RemoteImage(
            url: api.coverURL(workId: capsule.workID, type: "240x240"),
            contentMode: .fill,
            targetPointSize: CGSize(width: 96, height: 96)
        )
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isPlaying ? NeiroTheme.accentCrimson : NeiroTheme.hairline, lineWidth: isPlaying ? 1.2 : 0.5)
        )
        .shadow(color: isPlaying ? NeiroTheme.accentCrimson.opacity(0.6) : .clear, radius: 4)
    }

    private func capsuleHeaderAndTitle(_ capsule: SoundBookmark, isFull: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            // 顶行：番号 + 分类徽标 + 右侧类型微标 / 区间标注
            HStack(alignment: .center, spacing: 6) {
                Text(capsule.displayRJ)
                    .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(NeiroTheme.accentCrimson)

                Text(capsule.category.title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        NeiroTheme.controlFill,
                        in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                    )

                Spacer(minLength: 4)

                // 整轨标「整轨」，切片标「01:23 - 03:45」区间
                if isFull {
                    Text(NeiroLocalization.string("整轨"))
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(
                            NeiroTheme.accentCrimson,
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                } else {
                    Text(timeRangeText(capsule))
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(
                            NeiroTheme.accentCrimson,
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                }
            }

            if !capsule.trackTitle.isEmpty {
                Text(capsule.trackTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func capsuleNoteLabel(_ capsule: SoundBookmark) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "pencil.line")
                .font(.system(size: 11))
                .foregroundStyle(NeiroTheme.textTertiary)

            if !capsule.note.isEmpty {
                Text(capsule.note)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .lineLimit(1)
            } else {
                Text(NeiroLocalization.string("点按添加感想备注…"))
                    .font(.system(size: 11))
                    .foregroundStyle(NeiroTheme.textTertiary.opacity(0.85))
            }
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
            NeiroTheme.controlFill,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
    }

    private func timeRangeText(_ capsule: SoundBookmark) -> String {
        let startSec = Int(capsule.startMs / 1000)
        let endSec = Int((capsule.endMs ?? capsule.startMs) / 1000)
        return String(format: "%02d:%02d - %02d:%02d", startSec / 60, startSec % 60, endSec / 60, endSec % 60)
    }

    private func playCapsule(_ capsule: SoundBookmark) {
        guard let api else { return }
        let baseURL = api.client.effectiveBaseURL
        let parts = capsule.trackHash.split(separator: "/")
        guard parts.count == 2 else { return }
        let streamURL = baseURL
            .appendingPathComponent("api/media/stream")
            .appendingPathComponent(String(parts[0]))
            .appendingPathComponent(String(parts[1]))
        let coverPath = api.coverURL(workId: capsule.workID, type: "main").absoluteString
        let trackDuration = capsule.trackDuration > 0 ? capsule.trackDuration : nil
        let context = capsule.trackTitle.isEmpty
            ? nil
            : SubtitleTrackContext(workID: capsule.workID,
                                   sourceID: capsule.sourceID,
                                   relativePath: [capsule.trackTitle],
                                   trackHash: capsule.trackHash,
                                   duration: trackDuration)

        let preferredRoute = api.client.preferredMediaRoute
        let selfHostedServerID = preferredRoute.isSelfHosted
            ? (SelfHostedServerStore.shared.routeOverride(forURL: baseURL)?.serverID ?? SelfHostedServerStore.shared.activeServer?.id)
            : nil
        let track = AudioTrack(
            id: "\(capsule.workID)-\(capsule.trackHash)",
            title: capsule.trackTitle,
            streamUrl: streamURL.absoluteString,
            artist: capsule.circleName,
            album: capsule.workTitle,
            artworkUrl: coverPath,
            duration: trackDuration,
            lyricUrl: nil,
            workId: capsule.workID,
            sourceId: capsule.sourceID,
            hash: capsule.trackHash,
            sourcePath: nil,
            subtitleWorkDirPath: nil,
            sourceMount: nil,
            mediaRoute: preferredRoute,
            sourceTrackRef: nil,
            subtitleContext: context,
            selfHostedServerID: selfHostedServerID
        )

        player.playQueue([track], from: 0, seekTo: capsule.startSeconds, abLoopSlice: capsule.validatedSlice)
    }
}

// MARK: - 备注与分类编辑半屏面板

private struct CapsuleNoteEditSheet: View {
    let capsule: SoundBookmark
    let onSave: (SoundBookmarkCategory, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedCategory: SoundBookmarkCategory
    @State private var noteText: String

    init(capsule: SoundBookmark, onSave: @escaping (SoundBookmarkCategory, String) -> Void) {
        self.capsule = capsule
        self.onSave = onSave
        _selectedCategory = State(initialValue: capsule.category)
        _noteText = State(initialValue: capsule.note)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(SoundBookmarkCategory.allCases) { cat in
                            let isSelected = cat == selectedCategory
                            Button {
                                selectedCategory = cat
                            } label: {
                                Text(cat.title)
                                    .font(.system(size: 13, weight: isSelected ? .bold : .medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(isSelected ? NeiroTheme.accentCrimson : NeiroTheme.surface)
                                    )
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(isSelected ? NeiroTheme.accentCrimson : NeiroTheme.hairline, lineWidth: 0.8)
                                    }
                                    .foregroundStyle(isSelected ? Color.white : NeiroTheme.textPrimary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .padding(.top, 8)

                VStack(alignment: .leading, spacing: 6) {
                    Text(NeiroLocalization.string("感想备注"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textSecondary)

                    TextField(NeiroLocalization.string("例如：这里的耳语太顶了"), text: $noteText, axis: .vertical)
                        .font(.subheadline)
                        .lineLimit(2...3)
                        .padding(10)
                        .background(
                            NeiroTheme.surface,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
                        }
                }
                .padding(.horizontal, 20)
            }
            .padding(.bottom, 12)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .background(NeiroTheme.background)
        .neiroSheetHeader(
            title: NeiroLocalization.string("编辑备注"),
            leading: {
                Button(NeiroLocalization.string("取消")) { dismiss() }
                    .buttonStyle(NeiroTextActionStyle())
            },
            trailing: {
                Button(NeiroLocalization.string("保存")) {
                    onSave(selectedCategory, noteText.trimmingCharacters(in: .whitespacesAndNewlines))
                    dismiss()
                }
                .buttonStyle(NeiroTextActionStyle())
            }
        )
        .neiroSheetSurface()
        .presentationDetents([.height(225)])
        .presentationDragIndicator(.visible)
    }
}

private extension View {
    @ViewBuilder
    func applyHeaderIfNeeded(isEmbedded: Bool, isManaging: Binding<Bool>, onDismiss: @escaping () -> Void) -> some View {
        if isEmbedded {
            self
        } else {
            self.transparentHeader(.secondary, NeiroLocalization.string("音频拾忆"), onBack: onDismiss) {
                Button(isManaging.wrappedValue ? NeiroLocalization.string("完成") : NeiroLocalization.string("管理")) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isManaging.wrappedValue.toggle()
                    }
                }
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(isManaging.wrappedValue ? NeiroTheme.accentCrimson : NeiroTheme.textPrimary)
                .buttonStyle(.plain)
            }
        }
    }
}
