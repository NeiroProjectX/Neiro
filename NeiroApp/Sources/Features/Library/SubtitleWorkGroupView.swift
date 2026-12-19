import SwiftUI

/// 原生半屏关联弹窗：顶栏与音效调节/睡眠定时一致，多个匹配结果以独立圆角卡片分隔且去除冗余右箭头。
struct SubtitleWorkGroupView: View {
    let groupIDs: Set<String>
    var initialQuery: String? = nil
    @Environment(SubtitleLibraryStore.self) private var library
    @Environment(\.asmrAPI) private var api
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var matches: [Work] = []
    @State private var isSearching = false
    @State private var errorMessage: String?
    @State private var statusMessage: String?
    @State private var searchGeneration: UInt64 = 0
    private let player = AudioPlayerService.shared

    private var groups: [SubtitleWorkGroup] { library.snapshot.groups.filter { groupIDs.contains($0.id) } }
    private var currentWork: SubtitleWorkReference? { groups.compactMap(\.resolvedWork).first }
    private var playingWork: SubtitleWorkReference? {
        guard let context = player.currentTrack?.subtitleContext else { return nil }
        return .init(catalogueID: context.catalogueID, workID: context.workID,
                     sourceID: context.sourceID,
                     title: player.currentTrack?.album ?? NeiroLocalization.string("当前播放作品"))
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                searchField

                if let errorMessage {
                    Text(errorMessage.neiroLocalized)
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.dangerText)
                        .padding(.horizontal, 4)
                }

                if let playingWork, playingWork.identityKey != currentWork?.identityKey, matchesFilter(playingWork) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("正在播放")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .padding(.horizontal, 2)
                        Button { associate(playingWork) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "play.circle")
                                    .font(.system(size: 18))
                                    .foregroundStyle(NeiroTheme.accentText)
                                workLabel(playingWork)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .neiroCardSurface(cornerRadius: 14)
                        }
                        .buttonStyle(.plain)
                    }
                }

                NeiroSkeletonCrossfade(isLoading: isSearching) {
                    DirectoryRowsSkeleton(count: 3, horizontalPadding: 0)
                } content: {
                    let filtered = matches.filter { SubtitleWorkLookup.reference(for: $0).identityKey != currentWork?.identityKey }
                    if !filtered.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("匹配结果")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(NeiroTheme.textSecondary)
                                .padding(.horizontal, 2)
                            ForEach(filtered) { work in
                                let ref = SubtitleWorkLookup.reference(for: work)
                                Button { associate(ref) } label: {
                                    HStack(spacing: 12) {
                                        SubtitleListIcon(role: .work)
                                        workLabel(ref)
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 11)
                                    .neiroCardSurface(cornerRadius: 14)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } else if let statusMessage {
                        InlineEmptyState(title: LocalizedStringKey(statusMessage), systemImage: "magnifyingglass")
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .foregroundStyle(NeiroTheme.textPrimary)
        .background(NeiroTheme.background)
        .neiroSheetHeader(title: NeiroLocalization.string("关联作品")) {
            Button("完成") { dismiss() }
                .buttonStyle(NeiroTextActionStyle())
                .accessibilityLabel("完成关联作品")
        }
        .onAppear {
            if query.isEmpty {
                query = initialQuery ?? groups.compactMap(\.detectedSourceID).first ?? titleHint ?? ""
            }
        }
        .task(id: query) {
            await performDebouncedSearch(for: query)
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14))
                .foregroundStyle(NeiroTheme.textTertiary)
            TextField(NeiroLocalization.string("搜索 RJ 或作品名称"), text: $query)
                .font(.subheadline)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit {
                    Task { await executeSearch(query) }
                }
            if !query.isEmpty {
                Button {
                    query = ""
                    matches = []
                    statusMessage = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(NeiroTheme.controlFill,
                    in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
        }
    }

    private func matchesFilter(_ work: SubtitleWorkReference) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return work.title.localizedCaseInsensitiveContains(trimmed)
            || (work.sourceID?.localizedCaseInsensitiveContains(trimmed) == true)
    }

    /// 无 RJ 组的检索提示：取条目路径里最深的非包装、非格式目录名作为作品名候选。
    private var titleHint: String? {
        let groupSet = groupIDs
        guard let entry = library.snapshot.entries.first(where: { groupSet.contains($0.groupID) }) else { return nil }
        var components = entry.originalPath.split(separator: "/").dropLast().map(String.init)
        let generic = Set(["lrc", "srt", "vtt", "txt", "字幕", "歌词", "lyrics", "subs", "subtitles"])
        while let last = components.last,
              generic.contains(last.lowercased()) || SubtitleRJ.isPureWrapper(last) {
            components.removeLast()
        }
        guard let hint = components.last?.trimmingCharacters(in: .whitespacesAndNewlines), hint.count >= 2 else { return nil }
        return hint
    }

    private func workLabel(_ work: SubtitleWorkReference) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(work.title)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
            Text(work.sourceID ?? "API \(work.workID)")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(NeiroTheme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func associate(_ work: SubtitleWorkReference) {
        statusMessage = nil
        do {
            try library.associateGroups(ids: groupIDs, with: work)
            dismiss()
        } catch {
            errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
        }
    }

    private func performDebouncedSearch(for text: String) async {
        let expression = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expression.isEmpty else {
            matches = []
            statusMessage = nil
            return
        }
        if expression != initialQuery {
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled else { return }
        }
        await executeSearch(expression)
    }

    private func executeSearch(_ raw: String) async {
        guard let api else { return }
        let expression = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expression.isEmpty else { return }
        searchGeneration &+= 1
        let generation = searchGeneration
        isSearching = true
        errorMessage = nil
        statusMessage = nil
        defer { if generation == searchGeneration { isSearching = false } }
        do {
            let result = try await api.search(expression: SubtitleWorkLookup.searchExpression(for: expression), pageSize: 50)
            guard !Task.isCancelled, generation == searchGeneration else { return }
            matches = result.works
            if matches.isEmpty { statusMessage = "无匹配作品" }
            else if matches.allSatisfy({ SubtitleWorkLookup.reference(for: $0).identityKey == currentWork?.identityKey }) {
                statusMessage = "已关联此作品"
            }
        } catch is CancellationError { }
        catch {
            guard !Task.isCancelled, generation == searchGeneration else { return }
            errorMessage = NetworkErrorText.message(for: error, fallback: "操作失败，请稍后重试")
        }
    }
}

/// 字幕正文阅读视图：从作品列表以半屏模态弹出时使用对齐主站的顶栏，同时保留导航推入的兼容性。
struct SubtitleAssetView: View {
    let assetID: String
    let title: String
    var showsSheetHeader: Bool = false

    @Environment(SubtitleLibraryStore.self) private var library
    @Environment(LyricsStore.self) private var lyrics
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var source: SubtitleSource?
    @State private var errorMessage: String?
    @State private var showRaw = false
    @State private var isEncodingExpanded = false
    @State private var changingEncoding = false
    @State private var selectedTargetTrackID: String?
    @State private var isTrackPickerExpanded = false
    private let player = AudioPlayerService.shared

    private var bindableTracks: [AudioTrack] {
        player.queue.filter { $0.subtitleContext != nil }
    }

    private var targetTrack: AudioTrack? {
        if let selectedTargetTrackID,
           let matched = bindableTracks.first(where: { $0.id == selectedTargetTrackID }) {
            return matched
        }
        if let current = player.currentTrack, current.subtitleContext != nil {
            return current
        }
        return bindableTracks.first
    }

    var body: some View {
        Group {
            if showsSheetHeader {
                VStack(spacing: 0) {
                    sheetTopBar
                    Divider().opacity(0.3)
                    readingScrollBody
                }
            } else {
                readingScrollBody
                    .transparentHeader(.secondary, NeiroLocalization.string("字幕文件")) { dismiss() }
            }
        }
        .foregroundStyle(NeiroTheme.textPrimary)
        .background(NeiroTheme.background)
        .task(id: "\(assetID)|\(library.revision)") {
            errorMessage = nil
            do {
                let resolved = try library.assetSource(id: assetID)
                source = resolved
                key = LyricsStore.makeKey(trackId: "asset:\(assetID)", source: resolved)
                await lyrics.ensureLoaded(key: key, source: resolved)
            } catch {
                source = nil
                key = ""
                errorMessage = NetworkErrorText.message(for: error, fallback: "本地文件操作失败，请重试")
            }
        }
    }

    private var sheetTopBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "captions.bubble")
                .font(.system(size: 18))
                .foregroundStyle(NeiroTheme.warningText)
                .frame(width: 26)
                .accessibilityHidden(true)

            Text(title)
                .font(.system(size: 16.5, weight: .semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("subtitles.file.title")

            NeiroPanelCloseButton(action: { dismiss() })
        }
        .padding(.leading, 16)
        .padding(.trailing, 20)
        .padding(.top, 20)
        .padding(.bottom, 12)
    }

    private var readingScrollBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !showsSheetHeader {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("subtitles.file.title")
                }

                if let errorMessage {
                    Text(errorMessage.neiroLocalized)
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.dangerText)
                }

                if let target = targetTrack, let targetContext = target.subtitleContext {
                    trackBindingCard(target: target, targetContext: targetContext)
                }

                // 单张一体化阅读卡片：控制条、展开后的 3+2 编码选项与正文同卡呈现，避免多层框套框。
                VStack(alignment: .leading, spacing: 12) {
                    SubtitleInlineModeEncodingBar(
                        showRaw: $showRaw,
                        encoding: source?.encoding ?? .automatic,
                        isEncodingExpanded: $isEncodingExpanded,
                        isEncodingDisabled: changingEncoding || source == nil
                    )

                    if isEncodingExpanded {
                        Divider()
                        SubtitleEncodingMatrix(encoding: source?.encoding ?? .automatic) { selected in
                            changeEncoding(selected)
                            withAnimation(.easeInOut(duration: 0.16)) {
                                isEncodingExpanded = false
                            }
                        }
                    }

                    Divider()

                    let lyricsState = source == nil ? LyricsStore.State.idle : lyrics.state(for: key)
                    let isLyricsSkeleton: Bool = {
                        guard source != nil else { return false }
                        switch lyricsState {
                        case .idle, .loading: return true
                        case .failed, .loaded: return false
                        }
                    }()
                    NeiroSkeletonCrossfade(isLoading: isLyricsSkeleton) {
                        FilePreviewSkeleton(kind: .text, showsModeBar: false, showsEncodingBar: false)
                    } content: {
                        switch lyricsState {
                        case .idle, .loading:
                            EmptyView()
                        case .failed(let message):
                            Text(message.neiroLocalized)
                                .font(.subheadline)
                                .foregroundStyle(NeiroTheme.dangerText)
                        case .loaded(let document):
                            SubtitleDiagnosticsView(diagnostics: document.diagnostics)
                            Text(showRaw || !document.isSynchronized
                                 ? document.rawText : document.entries.map(\.text).joined(separator: "\n\n"))
                                .font(showRaw ? .system(size: 13.5).monospacedDigit() : .system(size: 14.5))
                                .lineSpacing(4)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
                .neiroCardSurface(cornerRadius: 12)
            }
            .padding(.horizontal, showsSheetHeader ? 16 : 20)
            .padding(.top, showsSheetHeader ? 12 : TransparentHeaderStyle.secondary.slotHeight)
            .padding(.bottom, 24)
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
    }

    @ViewBuilder
    private func trackBindingCard(target: AudioTrack, targetContext: SubtitleTrackContext) -> some View {
        let isMultipleTracks = bindableTracks.count > 1
        let isCurrentPlaying = target.id == player.currentTrack?.id
        let isAlreadyBound = library.resolution(for: targetContext, remoteURL: target.lyricUrl).selection == .asset(assetID)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button {
                    guard isMultipleTracks else { return }
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isTrackPickerExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(String(format: NeiroLocalization.string("绑定：%@"),
                                    TrackTitleFormatter.displayTitle(from: target.title)))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if isCurrentPlaying {
                            Text("当前")
                                .font(.caption2)
                                .foregroundStyle(NeiroTheme.textTertiary)
                                .fixedSize()
                        }
                        if isMultipleTracks {
                            Image(systemName: isTrackPickerExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(NeiroTheme.textTertiary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!isMultipleTracks)

                if isAlreadyBound {
                    Text("已选中")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            NeiroTheme.accentCrimson,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                } else {
                    Button {
                        bindToTrack(targetContext)
                    } label: {
                        Text("绑定")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                NeiroTheme.accentCrimson,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .neiroCardSurface(cornerRadius: 12)

            if isTrackPickerExpanded && isMultipleTracks {
                VStack(spacing: 0) {
                    ForEach(Array(bindableTracks.enumerated()), id: \.element.id) { index, item in
                        let itemBound = item.subtitleContext.map {
                            library.resolution(for: $0, remoteURL: item.lyricUrl).selection == .asset(assetID)
                        } ?? false
                        let isTarget = item.id == target.id
                        Button {
                            selectedTargetTrackID = item.id
                            withAnimation(.easeInOut(duration: 0.16)) {
                                isTrackPickerExpanded = false
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Text(TrackTitleFormatter.displayTitle(from: item.title))
                                    .font(.caption.weight(isTarget ? .semibold : .regular))
                                    .foregroundStyle(isTarget ? NeiroTheme.textPrimary : NeiroTheme.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                if item.id == player.currentTrack?.id {
                                    Text("正在播放")
                                        .font(.caption2)
                                        .foregroundStyle(NeiroTheme.textTertiary)
                                }
                                if itemBound {
                                    Text("已选中")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2.5)
                                        .background(
                                            NeiroTheme.accentCrimson,
                                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        )
                                } else if isTarget {
                                    Text("目标")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(NeiroTheme.accentText)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if index + 1 < bindableTracks.count {
                            Divider().padding(.horizontal, 12)
                        }
                    }
                }
                .neiroCardSurface(cornerRadius: 12)
            }
        }
    }

    private func bindToTrack(_ context: SubtitleTrackContext) {
        do {
            try library.bindAsset(assetID, to: context)
            errorMessage = nil
        } catch {
            errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
        }
    }

    private func changeEncoding(_ encoding: SubtitleTextEncoding) {
        Task {
            changingEncoding = true
            defer { changingEncoding = false }
            do {
                try await library.setEncoding(encoding, assetID: assetID)
                errorMessage = nil
            } catch {
                errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
            }
        }
    }
}
