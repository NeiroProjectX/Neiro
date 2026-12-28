import SwiftUI

/// 自建服务器的通用多级目录视图（支持文件夹嵌套与文件混排，零强制卡片与标签）。
struct SelfHostedDirectorySection: View {
    @Bindable var vm: SelfHostedDirectoryViewModel
    let rootTitle: String
    let onOpenTrack: (SelfHostedDirectoryEntry) -> Void
    var onPlayAudioOnly: ((SelfHostedDirectoryEntry) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.playbackPersistenceStore) private var persistenceStore
    @State private var completedSQLHashesByWorkID: [Int: Set<String>] = [:]
    private let player = AudioPlayerService.shared

    private var directoryWorkIDsKey: [Int] {
        Array(Set(vm.files.compactMap(\.workId).filter { $0 > 0 })).sorted()
    }

    var body: some View {
        VStack(spacing: 0) {
            if !vm.navigationStack.isEmpty {
                breadcrumbBar
                Rectangle()
                    .fill(NeiroTheme.hairline)
                    .frame(height: 0.5)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 2)
            }
            contentBody
        }
        .task(id: directoryWorkIDsKey) {
            await reloadCompletedSQLHashes()
        }
        .onChange(of: player.completedTrackRevision) { _, _ in
            Task { await reloadCompletedSQLHashes() }
        }
        .onChange(of: player.currentTrack) { _, _ in
            Task { await reloadCompletedSQLHashes() }
        }
        .onChange(of: player.isPlaying) { _, _ in
            Task { await reloadCompletedSQLHashes() }
        }
    }

    @MainActor
    private func reloadCompletedSQLHashes() async {
        let workIDs = directoryWorkIDsKey
        guard !workIDs.isEmpty, let persistenceStore else {
            completedSQLHashesByWorkID = [:]
            return
        }
        await player.waitForPendingPersistence()
        guard !Task.isCancelled, directoryWorkIDsKey == workIDs else { return }
        var next: [Int: Set<String>] = [:]
        for wid in workIDs {
            guard !Task.isCancelled, directoryWorkIDsKey == workIDs else { return }
            let hashes = await persistenceStore.fetchListenedTrackHashes(workID: wid)
            if !hashes.isEmpty {
                next[wid] = hashes
            }
        }
        guard !Task.isCancelled, directoryWorkIDsKey == workIDs else { return }
        completedSQLHashesByWorkID = next
    }

    private var breadcrumbBar: some View {
        SelfHostedDirectoryBreadcrumb(
            rootTitle: rootTitle,
            crumbs: vm.navigationStack,
            onSelectRoot: { Task { await vm.goToRoot() } },
            onSelectCrumb: { index in Task { await vm.navigateToCrumb(at: index) } }
        )
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 2)
    }

    @ViewBuilder
    private var contentBody: some View {
        let isSkeleton = !vm.hasLoadedOnce || (vm.isLoading && !vm.isRefreshingFromSnapshot)
        NeiroSkeletonCrossfade(isLoading: isSkeleton) {
            DirectoryRowsSkeleton(count: 6, horizontalPadding: 16)
                .padding(.top, 10)
                .frame(minHeight: 300, alignment: .top)
        } content: {
            if let error = vm.error, vm.items.isEmpty {
                EmptyStateView(
                    title: "加载失败",
                    systemImage: "wifi.exclamationmark",
                    message: LocalizedStringKey(error),
                    actionTitle: "重试",
                    action: { Task { await vm.reload() } }
                )
                .frame(minHeight: 260)
            } else if vm.items.isEmpty {
                EmptyStateView(
                    title: vm.isSearching ? "没有找到作品" : "该目录暂无文件",
                    systemImage: vm.isSearching ? "magnifyingglass" : "folder",
                    message: vm.isSearching ? "换个关键词试试" : ""
                )
                .frame(minHeight: 260)
            } else {
                VStack(spacing: 0) {
                    if !vm.folders.isEmpty {
                        LazyVStack(spacing: 5) {
                            ForEach(vm.folders) { folder in
                                folderRow(folder)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 5)
                    }

                    if !vm.files.isEmpty {
                        LazyVStack(spacing: 5) {
                            ForEach(vm.files) { file in
                                fileRow(file)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, vm.folders.isEmpty ? 6 : 8)
                    }

                    NumericPaginationBar(
                        page: Binding(
                            get: { min(max(1, vm.page), max(1, vm.totalPages)) },
                            set: { vm.page = $0 }
                        ),
                        totalPages: max(1, vm.totalPages),
                        pageSize: $vm.pageSize,
                        totalCount: vm.totalCount,
                        onApply: {
                            let requestedPage = vm.page
                            vm.beginPageTransition(to: requestedPage)
                            Task { await vm.goToPage(requestedPage) }
                        }
                    )
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .disabled(vm.isLoading)
                }
            }
        }
    }

    private func folderRow(_ entry: SelfHostedDirectoryEntry) -> some View {
        Button {
            Task { await vm.openFolder(entry) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(TrackNodeFileStyle.folderColor(colorScheme: colorScheme))
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2.5) {
                    Text(entry.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    folderSubtitle(entry)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .frame(minHeight: 38)
            .neiroCardSurface(cornerRadius: 9)
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.16 : 0.04), radius: 3.5, y: 1.5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("打开文件夹")
    }

    @ViewBuilder
    private func folderSubtitle(_ entry: SelfHostedDirectoryEntry) -> some View {
        if let count = entry.itemCount, count > 0, let modifiedAt = entry.modifiedAt {
            HStack(spacing: 4) {
                Text(String(format: NeiroLocalization.string("%lld 个文件"), count))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .lineLimit(1)
                Text("·")
                    .font(.system(size: 10))
                    .foregroundStyle(NeiroTheme.textTertiary)
                ExternalSourceModificationTime(date: modifiedAt)
            }
        } else if let count = entry.itemCount, count > 0 {
            Text(String(format: NeiroLocalization.string("%lld 个文件"), count))
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(NeiroTheme.textTertiary)
                .lineLimit(1)
        } else if let modifiedAt = entry.modifiedAt {
            ExternalSourceModificationTime(date: modifiedAt)
        }
    }

    private func fileRow(_ entry: SelfHostedDirectoryEntry) -> some View {
        let node = entry.asTrackNode() ?? (try? TrackNode(type: entry.type, title: entry.name, hash: entry.hash ?? entry.path))
        let isPlayableVideo = node?.isNativelyPlayableVideoFile == true
        let isAudioOrVideo = (node?.isAudio == true) || isPlayableVideo
        let trackHash = entry.hash ?? entry.path
        let isPlayingCurrent = isAudioOrVideo && player.currentTrack?.hash == trackHash
        let showsAudioButton = !isPlayingCurrent && isPlayableVideo && onPlayAudioOnly != nil
        let activeServer = SelfHostedServerStore.shared.activeServer
        let resolvedArtwork: String? = {
            guard let raw = entry.artworkUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
                  let base = activeServer?.baseURL else {
                return nil
            }
            return SelfHostedServerStore.resolveURLString(raw, against: base)?.absoluteString
        }()
        let markingCtx: FileTreeTrackMarkingContext? = activeServer.map {
            FileTreeTrackMarkingContext(
                scope: .selfHosted($0.id),
                providerID: "selfhosted",
                instanceID: $0.storageAccountKey,
                twoLetterCode: "自建",
                directoryPath: vm.navigationStack.map(\.name).joined(separator: " / "),
                rawWorkKey: vm.navigationStack.last?.path ?? "root",
                selfHostedWorkID: entry.workId,
                artworkURLString: resolvedArtwork
            )
        }
        let meta = trackMetaText(for: entry, node: node)
        let trackStatus = (markingCtx != nil && node != nil) ? markingCtx!.statusSummary(for: node!) : nil
        let listenedLabel = trackStatus?.listenedLabel
        let isSQLCompleted = entry.workId.flatMap { wid in
            completedSQLHashesByWorkID[wid]?.contains(trackHash) == true
        } ?? false

        let labelContent = HStack(spacing: 10) {
            if let node {
                Image(systemName: TrackNodeFileStyle.iconName(for: node))
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(isPlayingCurrent ? NeiroTheme.accentText : TrackNodeFileStyle.iconColor(for: node, colorScheme: colorScheme))
                    .frame(width: 22)
            } else {
                Image(systemName: "doc")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .frame(width: 22)
            }

            VStack(alignment: .leading, spacing: 2.5) {
                Text(node.map { TrackNodeFileStyle.displayTitle(for: $0) } ?? entry.name)
                    .font(.system(size: 12.5, weight: isPlayingCurrent ? .bold : .regular))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if !meta.isEmpty || trackStatus?.progress != nil || listenedLabel != nil || isSQLCompleted {
                    HStack(spacing: 4) {
                        if !meta.isEmpty {
                            Text(meta)
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(NeiroTheme.textTertiary)
                                .lineLimit(1)
                        }
                        if let listenedLabel {
                            if !meta.isEmpty { Text("·").font(.system(size: 10)).foregroundStyle(NeiroTheme.textTertiary) }
                            Text(verbatim: listenedLabel.text)
                                .font(.system(size: 10, weight: listenedLabel.isCompleted ? .regular : .medium).monospacedDigit())
                                .foregroundStyle(listenedLabel.isCompleted ? NeiroTheme.successText : NeiroTheme.listenedMinutesText)
                                .lineLimit(1)
                                .fixedSize()
                        } else if isSQLCompleted {
                            if !meta.isEmpty { Text("·").font(.system(size: 10)).foregroundStyle(NeiroTheme.textTertiary) }
                            Text(NeiroLocalization.string("已听完"))
                                .font(.system(size: 10))
                                .foregroundStyle(NeiroTheme.successText)
                                .lineLimit(1)
                                .fixedSize()
                        }
                        if let prog = trackStatus?.progress {
                            if !meta.isEmpty || listenedLabel != nil || isSQLCompleted { Text("·").font(.system(size: 10)).foregroundStyle(NeiroTheme.textTertiary) }
                            Text(prog.localizedKey)
                                .font(.system(size: 10))
                                .foregroundStyle(prog.inlineStatusColor)
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())

        return HStack(spacing: 10) {
            if isAudioOrVideo, let node, let markingCtx {
                labelContent
                    .modifier(FileTreeTrackLongPressModifier(
                        scope: markingCtx.scope,
                        providerID: markingCtx.providerID,
                        instanceID: markingCtx.instanceID,
                        twoLetterCode: markingCtx.twoLetterCode,
                        directoryPath: markingCtx.directoryPath,
                        rawWorkKey: markingCtx.rawWorkKey,
                        node: node,
                        selfHostedWorkID: markingCtx.selfHostedWorkID,
                        subtitleLine: meta,
                        artworkURLString: markingCtx.artworkURLString,
                        onPrimaryTap: { onOpenTrack(entry) }
                    ))
            } else {
                Button {
                    onOpenTrack(entry)
                } label: {
                    labelContent
                }
                .buttonStyle(.plain)
            }

            if isPlayingCurrent {
                NowPlayingWaveform(color: NeiroTheme.accentText, isPlaying: player.isPlaying)
            } else if showsAudioButton, let onPlayAudioOnly {
                Button {
                    onPlayAudioOnly(entry)
                } label: {
                    Image(systemName: "headphones")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("只听音频")
            }
        }
        .padding(.leading, 11)
        .padding(.trailing, showsAudioButton ? 4 : 11)
        .padding(.vertical, 6)
        .frame(minHeight: 42)
        .neiroCardSurface(cornerRadius: 9)
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.16 : 0.04), radius: 3.5, y: 1.5)
        .overlay {
            if isPlayingCurrent {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(NeiroTheme.accentCrimson, lineWidth: 1.5)
            }
        }
    }

    private func trackMetaText(for entry: SelfHostedDirectoryEntry, node: TrackNode?) -> String {
        var parts: [String] = []
        let ext = (node?.fileExtension ?? entry.formatHint ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if !ext.isEmpty { parts.append(ext) }
        if let size = entry.size, size > 0 {
            let bytes = Double(size)
            if bytes >= 1_000_000 {
                parts.append(String(format: "%.1f MB", bytes / 1_000_000))
            } else if bytes >= 1_000 {
                parts.append(String(format: "%.1f KB", bytes / 1_000))
            } else {
                parts.append("\(size) B")
            }
        }
        if let duration = entry.duration, duration > 0 {
            parts.append(formatDuration(duration))
        }
        return parts.joined(separator: " · ")
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }
}

/// 通用自建目录面包屑：按服务器返回的显示名与层级索引直接回跳，不绑定特定路径命名约定。
private struct SelfHostedDirectoryBreadcrumb: View {
    let rootTitle: String
    let crumbs: [SelfHostedDirectoryViewModel.DirectoryCrumb]
    let onSelectRoot: () -> Void
    let onSelectCrumb: (Int) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    let isRootCurrent = crumbs.isEmpty
                    Button {
                        guard !isRootCurrent else { return }
                        onSelectRoot()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "folder")
                                .font(.system(size: 11, weight: .semibold))
                            Text(rootTitle)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .modifier(NeiroBreadcrumbSegmentModifier(isHighlighted: isRootCurrent, isCurrent: isRootCurrent))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("来源根目录")
                    .accessibilityAddTraits(isRootCurrent ? [.isSelected] : [])
                    .id(0)

                    ForEach(Array(crumbs.enumerated()), id: \.offset) { index, crumb in
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(NeiroTheme.textTertiary.opacity(0.65))
                            .accessibilityHidden(true)
                        let isCurrent = index == crumbs.count - 1
                        Button {
                            guard !isCurrent else { return }
                            onSelectCrumb(index)
                        } label: {
                            HStack(spacing: 4) {
                                if isCurrent {
                                    Image(systemName: "folder.fill")
                                        .font(.system(size: 11, weight: .semibold))
                                }
                                Text(crumb.name)
                                    .lineLimit(1)
                                    .truncationMode(isCurrent ? .middle : .tail)
                                    .frame(maxWidth: isCurrent ? 148 : 96, alignment: .leading)
                            }
                            .modifier(NeiroBreadcrumbSegmentModifier(isHighlighted: isCurrent, isCurrent: isCurrent))
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(isCurrent ? "当前目录" : "上级目录")
                        .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
                        .id(index + 1)
                    }
                }
            }
            .modifier(NeiroBreadcrumbTrackModifier())
            .onAppear { proxy.scrollTo(crumbs.count, anchor: .trailing) }
            .onChange(of: crumbs.count) { _, count in
                proxy.scrollTo(count, anchor: .trailing)
            }
        }
    }
}
